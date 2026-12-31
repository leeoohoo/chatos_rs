import ChatOSAgentRuntime
import ChatOSCore
import Darwin
import Foundation

enum ChatAttachmentDocument: String {
    case doc, docx, xlsx, pptx, pdf

    struct Extraction: Sendable {
        let text: String
        let truncated: Bool
        let reader: String
    }

    enum Failure: Error { case unavailable, unreadable, empty }

    init?(attachment: ProjectAgentMessageAttachment) {
        guard attachment.kind == .file else { return nil }
        if let format = Self(rawValue: (attachment.name as NSString).pathExtension.lowercased()) {
            self = format
            return
        }
        switch attachment.mimeType.lowercased().split(separator: ";").first {
        case "application/msword": self = .doc
        case "application/vnd.openxmlformats-officedocument.wordprocessingml.document": self = .docx
        case "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet": self = .xlsx
        case "application/vnd.openxmlformats-officedocument.presentationml.presentation": self = .pptx
        case "application/pdf": self = .pdf
        default: return nil
        }
    }

    typealias Plugin = @Sendable (_ workspace: URL, _ inputPath: String) async throws -> AgentToolOutcome

    // Only use the official component from the direct-chat broker's already filtered catalog.
    // A separate read-only workspace prevents plugins from seeing sibling attachments or projects.
    static func authorizedPlugin(
        service: NativeLocalConnectorService, context: LocalAgentChatRunContext,
        options: [NativeAgentCapabilityToolProvider.CapabilityOption], store: PostgresAgentGroupChatStore? = nil
    ) -> Plugin? {
        for option in options {
            guard case let .plugin(plugin) = option.kind,
                  plugin.pluginKey == NativeDocumentPluginIdentity.marketplaceKey,
                  plugin.componentKey == NativeDocumentPluginIdentity.componentKey else { continue }
            return { workspace, inputPath in
                if let scope = try await store?.messageToolScope(context), !scope.permits(plugin.pluginID) {
                    throw AgentGroupChatError.permissionDenied
                }
                let providers = try await service.makeAgentPluginSkillToolProviders(
                    ownerUserID: context.ownerUserID, runContext: context, plugins: [plugin],
                    projectContext: .device, fallbackWorkspaceID: workspace.lastPathComponent,
                    fallbackWorkspaceRootURL: workspace, readOnlyProject: true
                )
                guard let provider = providers.first else { throw Failure.unavailable }
                _ = try await provider.pluginSkillSession.activate(named: "document")
                return try await provider.execute(.init(
                    id: UUID().uuidString, name: "document_extract_text",
                    arguments: NativeJSONValue.object(["inputPath": .string(inputPath)]).canonicalJSONString
                ))
            }
        }
        return nil
    }

    func extract(data: Data, digest: String, plugin: Plugin?) async throws -> Extraction {
        try Task.checkCancellation()
        let word = self == .doc || self == .docx
        guard word || plugin != nil else { throw Failure.unavailable }

        let workspace = FileManager.default.temporaryDirectory
            .appendingPathComponent("chatos-document-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(
            at: workspace, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700]
        )
        defer { try? FileManager.default.removeItem(at: workspace) }
        let source = workspace.appendingPathComponent("source." + rawValue)
        try data.write(to: source, options: .withoutOverwriting)

        var partial: Extraction?
        if self != .doc, let plugin {
            do {
                let outcome = try await plugin(workspace, source.lastPathComponent)
                try Task.checkCancellation()
                let result = try pluginText(outcome, digest: digest)
                if !result.truncated || !word { return result }
                // Document MCP limits extraction to 30,000 characters. Try the full Word
                // stream before paginating so offsets never switch parsers mid-document.
                partial = result
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                guard word else { throw error }
            }
        }
        do {
            return try await wordText(source)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            if let partial { return partial }
            throw error
        }
    }

    private func pluginText(_ outcome: AgentToolOutcome, digest: String) throws -> Extraction {
        struct Response: Decodable {
            struct Content: Decodable {
                struct Source: Decodable { let sha256: String }
                struct Section: Decodable {
                    let kind: String
                    let index: Int
                    let name: String?
                    let text: String
                }
                let source: Source
                let sections: [Section]
                let truncated: Bool
            }
            let structuredContent: Content
        }
        guard !outcome.isError else { throw Failure.unreadable }
        let content = try JSONDecoder().decode(Response.self, from: Data(outcome.content.utf8)).structuredContent
        guard content.source.sha256 == digest else { throw Failure.unreadable }
        let text = content.sections.map { section in
            if section.kind == "document" { return section.text }
            let title = section.name ?? "\(section.kind) \(section.index)"
            return "[\(title)]\n\(section.text)"
        }.joined(separator: "\n\n")
        guard !text.isEmpty else { throw Failure.empty }
        return .init(text: text, truncated: content.truncated, reader: "document_extract_text")
    }

    // Feed only the bounded snapshot to the system converter. Neither the display name nor
    // the attachment store path is a command argument. Drain stdout even after hitting the cap.
    private func wordText(_ source: URL) async throws -> Extraction {
        try Task.checkCancellation()
        let input = try FileHandle(forReadingFrom: source)
        defer { try? input.close() }
        let output = NativeBoundedProcessOutput(maximumBytes: 4 * 1_024 * 1_024)
        let pipe = try NativeProcessOutputPipe(onData: output.append)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/textutil")
        process.arguments = ["-format", rawValue, "-convert", "txt", "-encoding", "UTF-8",
                             "-noload", "-nostore", "-stdin", "-stdout"]
        process.environment = [:]
        process.currentDirectoryURL = source.deletingLastPathComponent()
        process.standardInput = input
        process.standardOutput = pipe.pipe
        process.standardError = FileHandle.nullDevice
        let exit = NativeProcessExitSignal.install(on: process)
        try process.run()
        let status = await withTaskCancellationHandler {
            await exit.waitAsync(timeout: 15)
        } onCancel: {
            if process.isRunning { process.terminate() }
        }
        if status == nil, process.isRunning { _ = kill(process.processIdentifier, SIGKILL) }
        pipe.finish()
        try Task.checkCancellation()
        guard status == 0 else { throw Failure.unreadable }
        let snapshot = output.snapshot
        let text = String(decoding: snapshot.data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { throw Failure.empty }
        return .init(text: text, truncated: snapshot.discarded, reader: "textutil")
    }
}
