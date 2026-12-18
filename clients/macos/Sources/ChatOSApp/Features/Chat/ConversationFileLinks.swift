import Darwin
import Foundation
import SwiftUI

enum ConversationFileLinkError: LocalizedError {
    case invalidPath, unavailable, tooLarge, missingProject, ambiguousProject

    var errorDescription: String? {
        switch self {
        case .invalidPath: "文件链接不在当前会话工作目录内。"
        case .unavailable: "文件不存在或无法读取，请检查任务输出路径。"
        case .tooLarge: "文件超过可导出的大小限制（128 MB）。"
        case .missingProject: "这条消息没有可用的项目目录，无法打开相对文件链接。"
        case .ambiguousProject: "多个关联项目都有这个文件，请使用带项目路径的链接。"
        }
    }
}

enum ConversationFileLinkReader {
    static func relativePath(_ url: URL, root: URL) throws -> String {
        guard url.scheme == nil || url.isFileURL,
              url.host == nil || url.host == "" || url.host == "localhost",
              url.query == nil else { throw ConversationFileLinkError.invalidPath }
        // URL.path is already percent-decoded: decoding again corrupts literal '%' names.
        let path = url.path
        guard !path.isEmpty, !path.contains("\0"), !path.contains("\\") else {
            throw ConversationFileLinkError.invalidPath
        }
        let relative: String
        if path.hasPrefix("/") {
            let rootPath = root.standardizedFileURL.path
            let prefix = rootPath.hasSuffix("/") ? rootPath : rootPath + "/"
            guard path.hasPrefix(prefix) else { throw ConversationFileLinkError.invalidPath }
            relative = String(path.dropFirst(prefix.count))
        } else {
            relative = path
        }
        let components = relative.split(separator: "/").map(String.init)
        guard !components.contains("..") else { throw ConversationFileLinkError.invalidPath }
        let cleaned = components.filter { $0 != "." }
        guard !cleaned.isEmpty else { throw ConversationFileLinkError.invalidPath }
        return cleaned.joined(separator: "/")
    }

    static func read(_ url: URL, root: URL) throws -> (name: String, data: Data) {
        let relative = try relativePath(url, root: root)
        let (name, descriptor, size) = try openFile(relativePath: relative, root: root)
        defer { close(descriptor) }
        let maximum = 128 * 1_024 * 1_024
        guard size <= maximum else { throw ConversationFileLinkError.tooLarge }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 64 * 1_024)
        while true {
            let count = Darwin.read(descriptor, &buffer, buffer.count)
            if count < 0 {
                if errno == EINTR { continue }
                throw ConversationFileLinkError.unavailable
            }
            if count == 0 { break }
            guard data.count + count <= maximum else { throw ConversationFileLinkError.tooLarge }
            data.append(contentsOf: buffer.prefix(count))
        }
        return (name, data)
    }

    struct ProjectRoot: Sendable {
        let id: String
        let logicalPath: String
        let url: URL
    }

    static func projectFile(
        _ url: URL, roots: [ProjectRoot], relativeTo directory: URL? = nil
    ) throws -> (projectID: String, url: URL) {
        guard !roots.isEmpty else { throw ConversationFileLinkError.missingProject }
        var matches: [URL: String] = [:]
        for root in roots {
            let relative: String
            do {
                if url.scheme?.lowercased() == "local" {
                    guard let logical = URL(string: root.logicalPath), logical.scheme?.lowercased() == "local",
                          logical.host == url.host, url.user == nil, url.password == nil, url.port == nil,
                          url.query == nil, url.path.hasPrefix(logical.path + "/") else { continue }
                    let suffix = String(url.path.dropFirst(logical.path.count + 1))
                    relative = try relativePath(root.url.appendingPathComponent(suffix), root: root.url)
                } else if url.scheme == nil, !url.path.hasPrefix("/"), let directory {
                    let target = try relativePath(url, root: root.url)
                    relative = try relativePath(directory.appendingPathComponent(target), root: root.url)
                } else {
                    relative = try relativePath(url, root: root.url)
                }
            } catch ConversationFileLinkError.invalidPath {
                continue
            }
            do {
                let (_, descriptor, _) = try openFile(relativePath: relative, root: root.url)
                close(descriptor)
                let target = root.url.appendingPathComponent(relative).standardizedFileURL
                matches[target] = matches[target] ?? root.id
            } catch ConversationFileLinkError.unavailable {
                continue
            }
        }
        guard let match = matches.first else { throw ConversationFileLinkError.unavailable }
        guard matches.count == 1 else { throw ConversationFileLinkError.ambiguousProject }
        return (match.value, match.key)
    }

    private static func openFile(relativePath relative: String, root: URL) throws -> (String, Int32, Int64) {
        let components = relative.split(separator: "/").map(String.init)
        guard let fileName = components.last else { throw ConversationFileLinkError.invalidPath }
        // Walk descriptor-relative paths; no symlink or directory replacement can escape root.
        var directory = open(root.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard directory >= 0 else { throw ConversationFileLinkError.unavailable }
        defer { close(directory) }
        for component in components.dropLast() {
            let next = openat(directory, component, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard next >= 0 else { throw ConversationFileLinkError.unavailable }
            close(directory)
            directory = next
        }
        let descriptor = openat(directory, fileName, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else { throw ConversationFileLinkError.unavailable }
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG else {
            close(descriptor)
            throw ConversationFileLinkError.unavailable
        }
        return (fileName, descriptor, info.st_size)
    }
}

private struct ConversationFileLinks: ViewModifier {
    @EnvironmentObject private var model: AppModel
    enum Scope {
        case conversation(String?, rootPath: String?)
        case projects([String], relativeTo: URL?)
    }

    let scope: Scope
    @State private var errorMessage: String?

    func body(content: Content) -> some View {
        content.environment(\.openURL, OpenURLAction { url in
            if ["http", "https", "mailto"].contains(url.scheme?.lowercased() ?? "") {
                return .systemAction
            }
            switch scope {
            case let .conversation(conversationID, rootPath):
                guard let conversationID else { return .discarded }
                Task { await previewConversationFile(url, conversationID: conversationID, projectRootPath: rootPath) }
            case let .projects(ids, directory):
                Task { await previewProjectFile(url, projectIDs: ids, relativeTo: directory) }
            }
            return .handled
        })
        .alert("无法预览文件", isPresented: Binding(
            get: { errorMessage != nil }, set: { if !$0 { errorMessage = nil } }
        )) {
            Button("好") { errorMessage = nil }
        } message: {
            Text(errorMessage ?? "")
        }
    }

    private func previewProjectFile(_ url: URL, projectIDs: [String], relativeTo directory: URL?) async {
        guard let owner = model.authenticatedUserID else { return }
        do {
            var roots: [ConversationFileLinkReader.ProjectRoot] = []
            for id in projectIDs {
                guard let context = try? await model.localProjectsService.pluginContext(ownerUserID: owner, projectID: id),
                      let path = context.projectRoot,
                      let root = try? await model.localConnectorService.projectFileRoot(
                        ownerUserID: owner, projectRootPath: path
                      ) else { continue }
                roots.append(.init(id: id, logicalPath: path, url: root))
            }
            let candidates = roots
            let match = try await AppCancellableDetachedWork.run {
                try ConversationFileLinkReader.projectFile(url, roots: candidates, relativeTo: directory)
            }
            guard model.authenticatedUserID == owner else { return }
            if ["html", "htm"].contains(match.url.pathExtension.lowercased()) {
                try await NativePetLocalFileService().openExternally(path: match.url.path, mode: .default)
            } else {
                model.openPetFile(path: match.url.path, access: .projectLink(match.projectID))
            }
        } catch {
            guard model.authenticatedUserID == owner else { return }
            errorMessage = error.localizedDescription
        }
    }

    private func previewConversationFile(_ url: URL, conversationID: String, projectRootPath: String?) async {
        guard let owner = model.authenticatedUserID else { return }
        let projectID = model.projects.first { $0.conversationID == conversationID }?.id
        let logicalRoot = projectRootPath ?? projectID.flatMap { model.workspaceProject(id: $0)?.rootPath }
        do {
            let root = try await model.localConnectorService.conversationFileRoot(
                ownerUserID: owner, conversationID: conversationID, projectRootPath: logicalRoot
            )
            var fileURL = url
            if url.scheme == "local", let logicalRoot,
               let resolved = PetFileLinkResolver.resolve(url, projectRootPath: logicalRoot),
               resolved.path.hasPrefix(logicalRoot + "/") {
                let relative = String(resolved.path.dropFirst(logicalRoot.count + 1))
                fileURL = root.appendingPathComponent(relative)
            }
            let scopedURL = fileURL
            let relative = try await AppCancellableDetachedWork.run {
                let relative = try ConversationFileLinkReader.relativePath(scopedURL, root: root)
                _ = try ConversationFileLinkReader.read(scopedURL, root: root)
                return relative
            }
            guard model.authenticatedUserID == owner else { return }
            if model.openPetFileLink(url, projectRootPath: logicalRoot) {
                return
            }
            model.openPetFile(
                path: root.appendingPathComponent(relative).standardizedFileURL.path,
                access: .conversationLocal
            )
        } catch {
            guard model.authenticatedUserID == owner else { return }
            errorMessage = error.localizedDescription
        }
    }
}

extension View {
    func conversationFileLinks(conversationID: String?, projectRootPath: String? = nil) -> some View {
        modifier(ConversationFileLinks(scope: .conversation(conversationID, rootPath: projectRootPath)))
    }

    func projectFileLinks(projectIDs: [String], relativeTo directory: URL? = nil) -> some View {
        modifier(ConversationFileLinks(scope: .projects(projectIDs, relativeTo: directory)))
    }
}
