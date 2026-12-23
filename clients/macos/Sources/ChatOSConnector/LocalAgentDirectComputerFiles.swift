import ChatOSAgentRuntime
import ChatOSCodeReadWorkerClient
import ChatOSCore
import Foundation

/// Only the human's unlinked direct message can receive this provider. The project
/// reader is separate, so an invalid selection cannot fall back to a computer read.
struct LocalAgentDirectComputerFiles: AgentToolProvider {
    private static let provider = ProductToolProviderID.computerFiles
    private static let binding = ProductToolSkillBindingID.computerFiles
    let context: LocalAgentChatRunContext
    let store: PostgresAgentGroupChatStore
    let connector: NativeLocalConnectorService
    let productSkills: ProductToolSkillSession

    private enum Operation: String, CaseIterable {
        case list = "local_list_dir"
        case find = "local_find_files"
        case search = "local_search_text"
        case read = "local_read_file_range"

        // Never accept a worker operation or a tool root from the model.
        var workerOperation: String {
            switch self {
            case .list: "list_dir"
            case .find: "project_search_entries_v1"
            case .search: "search_text"
            case .read: "read_file_range"
            }
        }

        var description: String {
            switch self {
            case .list: "List files and folders on this Mac. Use /Volumes to discover mounted drives."
            case .find: "Find files and directories recursively by part of a name or path."
            case .search: "Search a directory or file for literal text. Prefer a specific directory."
            case .read: "Read lines from a local UTF-8 text file up to 2 MiB. Lines start at 1."
            }
        }

        func schema() throws -> Data {
            var properties: [String: Any] = [
                "path": ["type": "string", "minLength": 1, "maxLength": 4096,
                         "description": "Absolute macOS path or ~/… . Use ~ for the home folder."]
            ]
            var required = ["path"]
            switch self {
            case .list:
                properties["max_entries"] = ["type": "integer", "minimum": 1, "maximum": 500]
            case .find, .search:
                let key = self == .find ? "query" : "pattern"
                properties[key] = ["type": "string", "minLength": 1, "maxLength": 1024]
                required.append(key)
                properties["max_results"] = ["type": "integer", "minimum": 1, "maximum": 200]
            case .read:
                for key in ["start_line", "end_line"] {
                    properties[key] = ["type": "integer", "minimum": 1, "maximum": 10_000_000]
                }
            }
            return try JSONSerialization.data(withJSONObject: [
                "type": "object", "properties": properties, "required": required, "additionalProperties": false
            ], options: .sortedKeys)
        }
    }

    private func allowed() async throws -> Bool {
        guard context.selectedProjects?.isEmpty == true,
              await connector.state.user?.id == context.ownerUserID,
              let grants = try await store.directMessageGrants(context) else { return false }
        return grants.contains(LocalAgentPermission.computerFileReadWrite)
    }

    func definitions() async throws -> [AgentToolDefinition] {
        guard try await allowed() else { return [] }
        try await productSkills.register(providerID: Self.provider, skillBindingID: Self.binding)
        return try Operation.allCases.map { op in
            var definition = AgentToolDefinition(
                name: op.rawValue, description: op.description, schema: try op.schema(), effect: .readOnly,
                providerID: Self.provider, skillBindingID: Self.binding
            )
            definition.discoveryKeywords = ["电脑", "本机", "硬盘", "磁盘", "文件", "文件夹", "目录", "桌面", "下载", "files", "disk"]
            return definition
        }
    }

    func execute(_ call: AgentToolCall) async throws -> AgentToolOutcome {
        let denied = AgentToolOutcome.failure("当前私聊没有整机文件读取权限，或这条消息已关联项目。")
        guard let op = Operation(rawValue: call.name), try await allowed() else { return denied }
        guard try await productSkills.missingSkills(providerID: Self.provider, skillBindingID: Self.binding).isEmpty
        else { return .failure("请先激活 chatos-computer-files。") }
        do {
            let arguments = try workerArguments(call, operation: op)
            let result = try await NativeCodeReadWorkerBridge.execute(
                name: op.workerOperation, arguments: arguments, projectRoot: URL(fileURLWithPath: "/", isDirectory: true),
                requestCWD: nil, defaultToolRoot: nil
            )
            // A search may outlive an account change, cancellation or revocation.
            try Task.checkCancellation()
            guard try await allowed() else { return denied }
            let bytes = try JSONEncoder().encode(Self.absolutePaths(result))
            guard bytes.count <= 128 * 1024 else {
                return .failure("结果过长，请缩小目录、返回条数或行号范围。")
            }
            return .init(String(decoding: bytes, as: UTF8.self))
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as CodeReadWorkerProcessClientError {
            switch error {
            case .requestRejected(let code, _) where ["not_file", "not_found", "not_directory"].contains(code):
                return .failure("路径不存在、类型不符或 macOS 未允许访问。请核对磁盘和路径。")
            default: return .failure(error.localizedDescription)
            }
        } catch {
            return .failure("无法读取，请核对本机绝对路径、查询条件和访问权限。")
        }
    }

    private func workerArguments(_ call: AgentToolCall, operation: Operation) throws -> [String: NativeJSONValue] {
        typealias Codec = LocalAgentChatToolProvider
        let args = try Codec.arguments(call)
        let path = try Codec.requiredString(args, key: "path")
        guard path.hasPrefix("/") || path == "~" || path.hasPrefix("~/"),
              !path.contains("\0"), !path.contains("\\"), path.utf8.count <= 4096 else {
            throw AgentGroupChatError.invalidField("path")
        }
        var result: [String: NativeJSONValue] = ["path": .string((path as NSString).expandingTildeInPath)]
        func number(_ key: String, default fallback: Int64, maximum: Int64) throws -> Int64 {
            let value = try Codec.optionalInteger(args, key: key) ?? fallback
            guard (1...maximum).contains(value) else { throw AgentGroupChatError.invalidField(key) }
            return value
        }
        switch operation {
        case .list:
            result["max_entries"] = .number(Double(try number("max_entries", default: 100, maximum: 500)))
        case .find, .search:
            let key = operation == .find ? "query" : "pattern"
            let query = try Codec.requiredString(args, key: key)
            guard !query.isEmpty, query.count <= 1024, !query.contains("\0") else {
                throw AgentGroupChatError.invalidField(key)
            }
            result[key] = .string(query)
            result["max_results"] = .number(Double(try number("max_results", default: 50, maximum: 200)))
            result["timeout_ms"] = .number(8_000)
            result["partial_on_timeout"] = .bool(true)
        case .read:
            let start = try number("start_line", default: 1, maximum: 10_000_000)
            let end = try number("end_line", default: start + 199, maximum: 10_000_000)
            guard end >= start else { throw AgentGroupChatError.invalidField("end_line") }
            result["start_line"] = .number(Double(start))
            result["end_line"] = .number(Double(end))
        }
        return result
    }

    // The worker returns paths relative to its bound root. Return paths that can
    // be used directly in the next call, leaving file contents untouched.
    private static func absolutePaths(_ value: NativeJSONValue) -> NativeJSONValue {
        guard case var .object(payload) = value else { return value }
        if case let .string(path)? = payload["path"], !path.hasPrefix("/") {
            payload["path"] = .string("/" + path)
        }
        for key in ["entries", "matches", "results"] {
            if case let .array(items)? = payload[key] { payload[key] = .array(items.map(absolutePaths)) }
        }
        return .object(payload)
    }
}
