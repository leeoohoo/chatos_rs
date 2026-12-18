import ChatOSCodeReadWorkerProtocol
import CryptoKit
import Darwin
import Foundation

public enum CodeReadWorkerCoreError: LocalizedError, Sendable {
    case invalidRequest(String)
    case pathOutsideProject
    case notFound
    case notDirectory
    case notFile
    case fileTooLarge(Int)
    case binaryFile
    case deadlineExceeded
    case searchFailed(String)
    case unsupportedTool(String)
    case rootMutation
    case symbolicLink
    case alreadyExists
    case directoryNotEmpty
    case filesystemFailure(String)
    case attachmentInvalid
    case attachmentReferenceInvalid
    case attachmentIntegrityMismatch
    case attachmentWriteFailed
    case attachmentWorkspaceUnavailable
    case attachmentWorkspaceConflict
    case artifactInvalid
    case artifactWriteFailed

    public var errorDescription: String? {
        switch self {
        case let .invalidRequest(message): message
        case .pathOutsideProject: "路径超出当前项目范围"
        case .notFound: "目标不存在"
        case .notDirectory: "目标不是目录"
        case .notFile: "目标不是普通文件"
        case let .fileTooLarge(size): "文件超过读取限制：\(size) bytes"
        case .binaryFile: "二进制文件不支持按文本读取"
        case .deadlineExceeded: "项目代码读取超时，独立处理进程已终止"
        case let .searchFailed(message): message
        case let .unsupportedTool(name): "暂不支持 MCP 工具：\(name)"
        case .rootMutation: "不能修改授权工作区根目录"
        case .symbolicLink: "操作不能穿过符号链接"
        case .alreadyExists: "目标已经存在"
        case .directoryNotEmpty: "目录不为空，请使用递归删除"
        case let .filesystemFailure(message): message
        case .attachmentInvalid: "The local attachment is unavailable or exceeds its safety limit."
        case .attachmentReferenceInvalid: "The local attachment reference is invalid."
        case .attachmentIntegrityMismatch: "The local attachment failed its integrity check."
        case .attachmentWriteFailed: "The local attachment could not be stored safely."
        case .attachmentWorkspaceUnavailable:
            "The authorized attachment could not be imported into the task workspace."
        case .attachmentWorkspaceConflict:
            "The workspace attachment copy has changed or is unsafe; it was not overwritten."
        case .artifactInvalid: "The artifact file failed its integrity check."
        case .artifactWriteFailed: "The artifact file could not be stored safely."
        }
    }

    public var payload: CodeReadWorkerErrorPayload {
        let code: String
        switch self {
        case .invalidRequest: code = "invalid_request"
        case .pathOutsideProject: code = "path_outside_project"
        case .notFound: code = "not_found"
        case .notDirectory: code = "not_directory"
        case .notFile: code = "not_file"
        case .fileTooLarge: code = "file_too_large"
        case .binaryFile: code = "binary_file"
        case .deadlineExceeded: code = "deadline_exceeded"
        case .searchFailed: code = "search_failed"
        case .unsupportedTool: code = "unsupported_tool"
        case .rootMutation: code = "root_mutation"
        case .symbolicLink: code = "symbolic_link"
        case .alreadyExists: code = "already_exists"
        case .directoryNotEmpty: code = "directory_not_empty"
        case .filesystemFailure: code = "filesystem_failure"
        case .attachmentInvalid: code = "attachment_invalid"
        case .attachmentReferenceInvalid: code = "attachment_reference_invalid"
        case .attachmentIntegrityMismatch: code = "attachment_integrity_mismatch"
        case .attachmentWriteFailed: code = "attachment_write_failed"
        case .attachmentWorkspaceUnavailable: code = "attachment_workspace_unavailable"
        case .attachmentWorkspaceConflict: code = "attachment_workspace_conflict"
        case .artifactInvalid: code = "artifact_invalid"
        case .artifactWriteFailed: code = "artifact_write_failed"
        }
        return .init(code: code, message: errorDescription ?? code)
    }
}

public enum ChatOSCodeReadWorkerEngine {
    static let maximumReadBytes = 2 * 1_024 * 1_024
    static let maximumProjectDirectoryEntries = 5_000
    static let maximumSearchVisits = 20_000
    static let ignoredGlobs = [
        "!.git/**", "!.build/**", "!.cache/**", "!.next/**", "!.idea/**",
        "!.vscode/**", "!node_modules/**", "!DerivedData/**", "!Pods/**",
        "!target/**", "!dist/**", "!build/**", "!vendor/**",
    ]

    public static func execute(_ request: CodeReadWorkerRequest) throws -> CodeReadWorkerJSONValue {
        guard request.type == "request",
              request.protocolVersion == ChatOSCodeReadWorkerProtocol.maximumVersion,
              ChatOSCodeReadWorkerProtocol.operations.contains(request.operation),
              request.binaryPayloadByteCount == 0,
              request.deadlineUnixMilliseconds > nowMilliseconds() else {
            throw CodeReadWorkerCoreError.invalidRequest("代码读取请求无效或已经过期")
        }
        let root = try validatedRoot(
            path: request.projectRootPath,
            identity: request.projectRootIdentity
        )
        let context = CodeReadWorkerContext(
            root: root,
            deadlineUnixMilliseconds: request.deadlineUnixMilliseconds,
            requestCWD: request.requestCWD,
            defaultToolRoot: request.defaultToolRoot,
            ripgrepURL: try validatedRipgrep(request)
        )
        switch request.operation {
        case "read_file_raw":
            return try context.readFile(request.arguments)
        case "task_read_file_versioned_v1":
            return try context.readVersionedFile(request.arguments)
        case "read_file_range":
            return try context.readRange(request.arguments)
        case "list_dir":
            return try context.listDirectory(request.arguments)
        case "search_text":
            return try context.searchText(request.arguments)
        case "read_file":
            if request.arguments.numberValue("start_line") != nil
                || request.arguments.numberValue("end_line") != nil {
                guard request.arguments.numberValue("start_line") != nil,
                      request.arguments.numberValue("end_line") != nil else {
                    throw CodeReadWorkerCoreError.invalidRequest(
                        "start_line 与 end_line 必须同时提供"
                    )
                }
                return try context.readRange(request.arguments)
            }
            return try context.readFile(request.arguments)
        case "search_files":
            var mapped = request.arguments
            if mapped["pattern"] == nil, let query = request.arguments.stringValue("query") {
                mapped["pattern"] = .string(query)
            }
            return try context.searchText(mapped)
        case "open_file_in_pet":
            return try context.resolvePetFile(request.arguments)
        case "verify_file_identity_v1":
            return try context.verifyFileIdentity(request.arguments)
        case "artifact_stage_v1", "artifact_restore_v1", "artifact_stage_v2", "artifact_restore_v2":
            return try ArtifactWorkerOperations(
                root: root,
                rootIdentity: request.projectRootIdentity,
                deadlineUnixMilliseconds: request.deadlineUnixMilliseconds
            ).execute(operation: request.operation, arguments: request.arguments)
        case "cleanup_stale_temporary_files_v1":
            return try TemporaryFileCleanupWorkerOperations(
                root: root,
                rootIdentity: request.projectRootIdentity,
                deadlineUnixMilliseconds: request.deadlineUnixMilliseconds
            ).execute(arguments: request.arguments)
        case "project_list_v1":
            return try context.projectList(request.arguments)
        case "project_search_entries_v1":
            return try context.projectSearchEntries(request.arguments)
        case "project_run_analyze_v1":
            return try ProjectRunWorkerAnalyzer(
                root: root,
                deadlineUnixMilliseconds: request.deadlineUnixMilliseconds
            ).analyze(request.arguments)
        case "project_write_file_v1", "project_create_directory_v1", "project_delete_entry_v1":
            return try ProjectFilesystemWorkerMutator(
                root: root,
                rootIdentity: request.projectRootIdentity,
                deadlineUnixMilliseconds: request.deadlineUnixMilliseconds
            ).execute(operation: request.operation, arguments: request.arguments)
        case "attachment_resolve_v1", "attachment_verify_file_v1", "attachment_materialize_v1":
            return try AttachmentWorkerOperations(
                root: root,
                rootIdentity: request.projectRootIdentity,
                deadlineUnixMilliseconds: request.deadlineUnixMilliseconds
            ).execute(operation: request.operation, arguments: request.arguments)
        default:
            throw CodeReadWorkerCoreError.unsupportedTool(request.operation)
        }
    }

    public static func executeStreaming(
        _ request: CodeReadWorkerRequest,
        readBinaryChunk: (Int) throws -> Data
    ) throws -> CodeReadWorkerJSONValue {
        guard request.type == "request",
              request.protocolVersion == ChatOSCodeReadWorkerProtocol.maximumVersion,
              request.operation == "attachment_authorize_v1",
              request.binaryPayloadByteCount > 0,
              request.binaryPayloadByteCount
                <= UInt64(ChatOSCodeReadWorkerProtocol.maximumBinaryPayloadBytes),
              request.deadlineUnixMilliseconds > nowMilliseconds() else {
            throw CodeReadWorkerCoreError.invalidRequest("附件授权请求无效或已经过期")
        }
        let root = try validatedRoot(
            path: request.projectRootPath,
            identity: request.projectRootIdentity
        )
        return try AttachmentWorkerOperations(
            root: root,
            rootIdentity: request.projectRootIdentity,
            deadlineUnixMilliseconds: request.deadlineUnixMilliseconds
        ).authorize(
            arguments: request.arguments,
            binaryPayloadByteCount: request.binaryPayloadByteCount,
            readBinaryChunk: readBinaryChunk
        )
    }

    private static func validatedRoot(
        path: String,
        identity: CodeReadWorkerFileIdentity
    ) throws -> URL {
        let raw = URL(fileURLWithPath: path, isDirectory: true).standardizedFileURL
        let resolved = raw.resolvingSymlinksInPath().standardizedFileURL
        guard raw.path == resolved.path else { throw CodeReadWorkerCoreError.pathOutsideProject }
        var status = stat()
        let descriptor = resolved.path.withCString {
            Darwin.open($0, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        }
        guard descriptor >= 0 else { throw CodeReadWorkerCoreError.notDirectory }
        defer { _ = Darwin.close(descriptor) }
        guard fstat(descriptor, &status) == 0,
              (status.st_mode & S_IFMT) == S_IFDIR,
              UInt64(status.st_dev) == identity.device,
              UInt64(status.st_ino) == identity.inode else {
            throw CodeReadWorkerCoreError.invalidRequest("项目根目录身份已经变化")
        }
        return resolved
    }

    private static func validatedRipgrep(_ request: CodeReadWorkerRequest) throws -> URL? {
        guard let path = request.ripgrepPath,
              let identity = request.ripgrepIdentity else { return nil }
        let url = URL(fileURLWithPath: path).standardizedFileURL
        var status = stat()
        let descriptor = url.path.withCString {
            Darwin.open($0, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        }
        guard descriptor >= 0 else { return nil }
        defer { _ = Darwin.close(descriptor) }
        guard fstat(descriptor, &status) == 0,
              (status.st_mode & S_IFMT) == S_IFREG,
              (status.st_mode & S_IXUSR) != 0,
              UInt64(status.st_dev) == identity.device,
              UInt64(status.st_ino) == identity.inode else { return nil }
        return url
    }

    private static func nowMilliseconds() -> Int64 {
        Int64(Date().timeIntervalSince1970 * 1_000)
    }
}

extension Dictionary where Key == String, Value == CodeReadWorkerJSONValue {
    func stringValue(_ key: String) -> String? {
        guard case let .string(value)? = self[key] else { return nil }
        return value
    }

    func numberValue(_ key: String) -> Double? {
        guard case let .number(value)? = self[key] else { return nil }
        return value
    }

    func boolValue(_ key: String) -> Bool? {
        guard case let .bool(value)? = self[key] else { return nil }
        return value
    }
}
