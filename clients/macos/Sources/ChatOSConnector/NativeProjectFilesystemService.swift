import AppKit
import ChatOSCodeReadWorkerClient
import ChatOSCore
import Foundation

public struct NativeProjectFilesystemService: ProjectFilesystemServicing, Sendable {
    private static let maximumImagePreviewBytes: Int64 = 25 * 1_024 * 1_024
    private static let sourceBackedImageExtensions: Set<String> = [
        "avif", "bmp", "gif", "heic", "heif", "ico", "jpeg", "jpg",
        "png", "tif", "tiff", "webp",
    ]

    private let connector: NativeLocalConnectorService
    private let codeReadWorker: any CodeReadWorkerExecuting

    public init(
        connector: NativeLocalConnectorService,
        codeReadWorker: any CodeReadWorkerExecuting = CodeReadWorkerProcessClient.shared
    ) {
        self.connector = connector
        self.codeReadWorker = codeReadWorker
    }

    public func listEntries(path: String, forceRefresh: Bool) async throws -> ProjectDirectoryListing {
        let resolved = try await connector.resolveProjectPath(path)
        let value = try await executeWorker(
            operation: "project_list_v1",
            arguments: [
                "path": .string(resolved.relativePath),
                "max_entries": .number(5_000),
            ],
            resolved: resolved
        )
        let object = try value.objectValue()
        let entries = try object.array("entries").map { item -> ProjectFileEntry in
            let entry = try item.objectValue()
            let relative = try entry.string("path")
            return ProjectFileEntry(
                name: try entry.string("name"),
                path: resolved.logicalPath(for: relative),
                displayPath: "/" + (relative == "." ? "" : relative),
                isDirectory: try entry.bool("is_dir"),
                isWritable: true,
                size: entry.int64("size"),
                modifiedAt: entry.millisecondsDate("modified_at")
            )
        }
        let relativePath = try object.string("path")
        let parentRelative = object.optionalString("parent")
        return .init(
            path: resolved.logicalPath(for: relativePath),
            parentPath: parentRelative.map(resolved.logicalPath),
            isWritable: true,
            entries: entries,
            isTruncated: try object.bool("truncated")
        )
    }

    public func searchEntries(path: String, query: String, limit: Int) async throws -> [ProjectFileEntry] {
        let resolved = try await connector.resolveProjectPath(path)
        let value = try await executeWorker(
            operation: "project_search_entries_v1",
            arguments: [
                "path": .string(resolved.relativePath),
                "query": .string(query),
                "max_results": .number(Double(limit)),
                "timeout_ms": .number(3_000),
            ],
            resolved: resolved
        )
        return try value.objectValue().array("matches").map { item in
            let entry = try item.objectValue()
            let relative = try entry.string("path")
            return ProjectFileEntry(
                name: try entry.string("name"),
                path: resolved.logicalPath(for: relative),
                displayPath: "/" + relative,
                isDirectory: try entry.bool("is_dir"),
                isWritable: true,
                size: entry.int64("size"),
                modifiedAt: entry.millisecondsDate("modified_at")
            )
        }
    }

    public func searchContent(path: String, query: String, limit: Int) async throws -> [ProjectFileContentMatch] {
        let resolved = try await connector.resolveProjectPath(path)
        let value = try await executeWorker(
            operation: "search_text",
            arguments: [
                "path": .string(resolved.relativePath),
                "pattern": .string(query),
                "max_results": .number(Double(limit)),
                "case_insensitive": .bool(true),
                "timeout_ms": .number(3_000),
                "partial_on_timeout": .bool(true),
                "max_line_characters": .number(2_000),
            ],
            resolved: resolved
        )
        return try value.objectValue().array("results").map { item in
            let match = try item.objectValue()
            let relative = try match.string("path")
            return ProjectFileContentMatch(
                path: resolved.logicalPath(for: relative),
                displayPath: "/" + relative,
                line: Int(match.int64("line") ?? 1),
                column: Int(match.int64("column") ?? 1),
                text: try match.string("text")
            )
        }
    }

    public func readLinkedFile(
        _ link: URL, from document: String, within projectRoot: String
    ) async throws -> ProjectFileContent {
        let path = link.path(percentEncoded: false)
        guard link.scheme == nil, link.host == nil, link.query == nil,
              !path.isEmpty, !path.hasPrefix("/"), !path.contains("\0"), !path.contains("\\") else {
            throw NativeWorkspaceFilesystemError.unsafePath
        }
        let root = try await connector.resolveProjectPath(projectRoot)
        let source = try await connector.resolveProjectPath(document)
        let base = root.absoluteURL.standardizedFileURL.path
        let prefix = base.hasSuffix("/") ? base : base + "/"
        let target = source.absoluteURL.deletingLastPathComponent().appendingPathComponent(path)
            .standardizedFileURL.resolvingSymlinksInPath()
        // A single workspace grant may contain several independent projects.
        guard source.absoluteURL.path.hasPrefix(prefix), target.path.hasPrefix(prefix) else {
            throw NativeWorkspaceFilesystemError.unsafePath
        }
        let relative = String(target.path.dropFirst(prefix.count))
        let projectPath = root.relativePath == "." ? relative : root.relativePath + "/" + relative
        var logical = root.logicalPath(for: projectPath)
        if let connectorPrefix = root.logicalPrefix, var components = URLComponents(string: connectorPrefix) {
            components.path += "/" + projectPath
            guard let encoded = components.string else { throw NativeWorkspaceFilesystemError.unsafePath }
            logical = encoded
        }
        return try await readFile(path: logical)
    }

    public func readFile(path: String) async throws -> ProjectFileContent {
        let resolved = try await connector.resolveProjectPath(path)
        let values = try resolved.absoluteURL.resourceValues(forKeys: [
            .isRegularFileKey,
            .fileSizeKey,
            .contentModificationDateKey,
        ])
        guard values.isRegularFile == true else {
            throw NativeWorkspaceFilesystemError.notFile
        }
        let size = Int64(values.fileSize ?? 0)
        let isSourceBackedImage = Self.sourceBackedImageExtensions.contains(
            resolved.absoluteURL.pathExtension.lowercased()
        )
        if isSourceBackedImage {
            guard size <= Self.maximumImagePreviewBytes else {
                throw NativeWorkspaceFilesystemError.fileTooLarge(size)
            }
            return .init(
                path: path,
                displayPath: resolved.relativePath == "."
                    ? resolved.absoluteURL.lastPathComponent
                    : resolved.relativePath,
                name: resolved.absoluteURL.lastPathComponent,
                contentType: nil,
                isBinary: true,
                isWritable: FileManager.default.isWritableFile(atPath: resolved.absoluteURL.path),
                size: size,
                modifiedAt: values.contentModificationDate,
                content: "",
                sourceFileURL: resolved.absoluteURL
            )
        }

        do {
            let value = try await executeWorker(
                operation: "read_file_raw",
                arguments: [
                    "path": .string(resolved.relativePath),
                    "with_line_numbers": .bool(false),
                ],
                resolved: resolved
            )
            let object = try value.objectValue()
            return .init(
                path: path,
                displayPath: resolved.relativePath == "."
                    ? resolved.absoluteURL.lastPathComponent
                    : resolved.relativePath,
                name: resolved.absoluteURL.lastPathComponent,
                contentType: nil,
                isBinary: false,
                isWritable: FileManager.default.isWritableFile(atPath: resolved.absoluteURL.path),
                size: object.int64("size_bytes") ?? size,
                modifiedAt: values.contentModificationDate,
                content: try object.string("content")
            )
        } catch let error as CodeReadWorkerProcessClientError {
            guard case let .requestRejected(code, _) = error, code == "binary_file" else {
                throw error
            }
            return .init(
                path: path,
                displayPath: resolved.relativePath == "."
                    ? resolved.absoluteURL.lastPathComponent
                    : resolved.relativePath,
                name: resolved.absoluteURL.lastPathComponent,
                contentType: nil,
                isBinary: true,
                isWritable: FileManager.default.isWritableFile(atPath: resolved.absoluteURL.path),
                size: size,
                modifiedAt: values.contentModificationDate,
                content: ""
            )
        }
    }

    public func writeFile(path: String, content: String) async throws {
        let resolved = try await connector.resolveProjectPath(path)
        _ = try await executeFilesystemMutation(
            operation: "project_write_file_v1",
            arguments: [
                "path": .string(resolved.relativePath),
                "content": .string(content),
                "create_only": .bool(false),
            ],
            resolved: resolved
        )
    }

    public func createFile(parentPath: String, name: String) async throws {
        let resolved = try await connector.resolveProjectPath(parentPath)
        let target = childPath(parent: resolved.relativePath, name: name)
        _ = try await executeFilesystemMutation(
            operation: "project_write_file_v1",
            arguments: [
                "path": .string(target),
                "content": .string(""),
                "create_only": .bool(true),
            ],
            resolved: resolved
        )
    }

    public func createDirectory(parentPath: String, name: String) async throws {
        let resolved = try await connector.resolveProjectPath(parentPath)
        let target = childPath(parent: resolved.relativePath, name: name)
        _ = try await executeFilesystemMutation(
            operation: "project_create_directory_v1",
            arguments: ["path": .string(target)],
            resolved: resolved
        )
    }

    public func deleteEntry(path: String, recursive: Bool) async throws {
        let resolved = try await connector.resolveProjectPath(path)
        _ = try await executeFilesystemMutation(
            operation: "project_delete_entry_v1",
            arguments: [
                "path": .string(resolved.relativePath),
                "recursive": .bool(recursive),
            ],
            resolved: resolved
        )
    }

    public func copyEntryToPasteboard(path: String) async throws {
        let resolved = try await connector.resolveProjectPath(path)
        try await MainActor.run {
            let pasteboard = NSPasteboard.general
            pasteboard.clearContents()
            guard pasteboard.writeObjects([resolved.absoluteURL as NSURL]) else {
                throw NativeProjectFilesystemError.copyFailed
            }
        }
    }

    public func openExternally(path: String, mode: ProjectFileExternalOpenMode) async throws {
        let resolved = try await connector.resolveProjectPath(path)
        try await MainActor.run {
            switch mode {
            case .reveal:
                NSWorkspace.shared.activateFileViewerSelecting([resolved.absoluteURL])
            case .default:
                guard NSWorkspace.shared.open(resolved.absoluteURL) else {
                    throw NativeProjectFilesystemError.openFailed
                }
            case .code:
                let configuration = NSWorkspace.OpenConfiguration()
                NSWorkspace.shared.open(
                    [resolved.absoluteURL],
                    withApplicationAt: URL(fileURLWithPath: "/Applications/Visual Studio Code.app"),
                    configuration: configuration
                )
            }
        }
    }

    private func childPath(parent: String, name: String) -> String {
        parent == "." ? name : parent + "/" + name
    }

    private func executeWorker(
        operation: String,
        arguments: [String: NativeJSONValue],
        resolved: NativeResolvedProjectPath
    ) async throws -> NativeJSONValue {
        try await NativeCodeReadWorkerBridge.execute(
            name: operation,
            arguments: arguments,
            projectRoot: URL(
                fileURLWithPath: resolved.workspace.absoluteRoot,
                isDirectory: true
            ),
            requestCWD: nil,
            defaultToolRoot: nil,
            client: codeReadWorker
        )
    }

    private func executeFilesystemMutation(
        operation: String,
        arguments: [String: NativeJSONValue],
        resolved: NativeResolvedProjectPath
    ) async throws -> NativeJSONValue {
        do {
            return try await executeWorker(
                operation: operation,
                arguments: arguments,
                resolved: resolved
            )
        } catch let error as CodeReadWorkerProcessClientError {
            guard case let .requestRejected(code, _) = error else { throw error }
            switch code {
            case "path_outside_project": throw NativeWorkspaceFilesystemError.unsafePath
            case "root_mutation": throw NativeWorkspaceFilesystemError.rootMutation
            case "not_found": throw NativeWorkspaceFilesystemError.notFound
            case "not_directory": throw NativeWorkspaceFilesystemError.notDirectory
            case "not_file": throw NativeWorkspaceFilesystemError.notFile
            case "symbolic_link": throw NativeWorkspaceFilesystemError.symbolicLink
            case "already_exists": throw NativeWorkspaceFilesystemError.alreadyExists
            case "directory_not_empty": throw NativeWorkspaceFilesystemError.directoryNotEmpty
            default: throw error
            }
        }
    }
}

private enum NativeProjectFilesystemError: LocalizedError {
    case invalidPayload(String)
    case copyFailed
    case openFailed

    var errorDescription: String? {
        switch self {
        case let .invalidPayload(field): "本机文件系统返回的数据缺少字段：\(field)"
        case .copyFailed: "无法将项目文件复制到剪贴板"
        case .openFailed: "无法使用默认应用打开文件"
        }
    }
}

private extension NativeJSONValue {
    func objectValue() throws -> [String: NativeJSONValue] {
        guard case let .object(value) = self else {
            throw NativeProjectFilesystemError.invalidPayload("object")
        }
        return value
    }
}

private extension Dictionary where Key == String, Value == NativeJSONValue {
    func string(_ key: String) throws -> String {
        guard case let .string(value)? = self[key] else {
            throw NativeProjectFilesystemError.invalidPayload(key)
        }
        return value
    }

    func optionalString(_ key: String) -> String? {
        guard case let .string(value)? = self[key] else { return nil }
        return value
    }

    func bool(_ key: String) throws -> Bool {
        guard case let .bool(value)? = self[key] else {
            throw NativeProjectFilesystemError.invalidPayload(key)
        }
        return value
    }

    func array(_ key: String) throws -> [NativeJSONValue] {
        guard case let .array(value)? = self[key] else {
            throw NativeProjectFilesystemError.invalidPayload(key)
        }
        return value
    }

    func int64(_ key: String) -> Int64? {
        guard case let .number(value)? = self[key] else { return nil }
        return Int64(value)
    }

    func millisecondsDate(_ key: String) -> Date? {
        int64(key).map { Date(timeIntervalSince1970: Double($0) / 1_000) }
    }
}
