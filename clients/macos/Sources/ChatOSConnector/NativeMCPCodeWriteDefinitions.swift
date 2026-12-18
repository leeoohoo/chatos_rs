import Foundation

struct NativeMCPCodeWriteScope: Hashable, Sendable {
    let workspaceID: String
    let sessionID: String
    let runID: String
}

struct NativeMCPCodeWriteApprovalEvidence: Sendable, Equatable {
    let evaluationSummary: String
    let purpose: String?
    let isComplete: Bool
}

struct NativeMCPCodeWriteAuthoritativePlan: Sendable, Equatable {
    let planID: String
    let revision: Int
    let markdown: String
    let sha256: String
}

protocol NativeMCPCodeWriteApprovalEvidenceProviding: Sendable {
    func approvalEvidence(
        arguments: [String: NativeJSONValue],
        scope: NativeMCPCodeWriteScope,
        projectRoot: URL,
        ownedPaths: [String]
    ) async throws -> NativeMCPCodeWriteApprovalEvidence
}

enum NativeMCPCodeWriteOwnership {
    static func validate(_ paths: [String]) throws -> [String] {
        guard paths.count <= 200, Set(paths).count == paths.count else {
            throw NativeMCPCodeWriteError.invalidArguments("owned_paths 范围无效")
        }
        for path in paths {
            let components = path.split(separator: "/", omittingEmptySubsequences: false)
            let first = components.first.map(String.init) ?? ""
            let drive = Array(first.utf8)
            guard !path.isEmpty, path.utf8.count <= 4096,
                  path == path.trimmingCharacters(in: .whitespacesAndNewlines),
                  !path.hasPrefix("~"), !path.contains("\\"), !path.contains("\u{0}"),
                  components.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }),
                  !(drive.count >= 2 && drive[1] == 58 && (
                      (65...90).contains(drive[0]) || (97...122).contains(drive[0])
                  )) else {
                throw NativeMCPCodeWriteError.invalidArguments("owned_paths 必须是规范化的相对路径")
            }
        }
        return paths.sorted()
    }
}

extension NativeMCPCodeWriteStore {
    static var toolNames: Set<String> {
        ["open_edit_session", "stage_edit_batch", "commit_edit_session", "abort_edit_session"]
    }

    static var toolDefinitions: [NativeJSONValue] {
        [
            definition(
                name: "open_edit_session",
                description: "打开文件编辑会话。修改会先保存在内存中，提交前不会写入项目。",
                properties: [
                    "purpose": .object(["type": .string("string")]),
                    "fresh": .object(["type": .string("boolean")]),
                ],
                required: []
            ),
            definition(
                name: "stage_edit_batch",
                description: "向编辑会话暂存一组有序的文件修改。每个路径首次修改时，现有文件须传读取所得 SHA-256，新文件须传 null；同一路径后续操作无需重复基线。",
                properties: [
                    "session_id": .object(["type": .string("string"), "minLength": .number(1)]),
                    "operations": .object([
                        "type": .string("array"),
                        "minItems": .number(1),
                        "items": .object([
                            "type": .string("object"),
                            "properties": .object([
                                "kind": .object([
                                    "type": .string("string"),
                                    "enum": .array(["write", "write_requirement_plan", "replace_text", "append", "delete"].map(NativeJSONValue.string)),
                                ]),
                                "path": .object(["type": .string("string")]),
                                "content": .object(["type": .string("string")]),
                                "old_text": .object(["type": .string("string")]),
                                "new_text": .object(["type": .string("string")]),
                                "start_line": .object(["type": .string("integer"), "minimum": .number(1)]),
                                "end_line": .object(["type": .string("integer"), "minimum": .number(1)]),
                                "before_context": .object(["type": .string("string")]),
                                "after_context": .object(["type": .string("string")]),
                                "expected_matches": .object(["type": .string("integer"), "minimum": .number(1)]),
                                "expected_sha256": .object([
                                    "type": .array([.string("string"), .string("null")]),
                                    "pattern": .string("^[0-9a-f]{64}$"),
                                    "description": .string("该路径首次操作的读取基线：现有文件传 SHA-256，新文件传 null。同一路径后续操作可省略；为兼容批量调用，后续 null 等同省略。"),
                                ]),
                            ]),
                            "required": .array(["kind", "path"].map(NativeJSONValue.string)),
                            "additionalProperties": .bool(false),
                        ]),
                    ]),
                ],
                required: ["session_id", "operations"]
            ),
            definition(
                name: "commit_edit_session",
                description: "校验所有文件仍与读取时一致，然后提交整批暂存修改。",
                properties: ["session_id": .object(["type": .string("string"), "minLength": .number(1)])],
                required: ["session_id"]
            ),
            definition(
                name: "abort_edit_session",
                description: "放弃编辑会话中的全部暂存修改。",
                properties: ["session_id": .object(["type": .string("string"), "minLength": .number(1)])],
                required: ["session_id"]
            ),
        ]
    }

    private static func definition(
        name: String,
        description: String,
        properties: [String: NativeJSONValue],
        required: [String]
    ) -> NativeJSONValue {
        .object([
            "name": .string(name),
            "description": .string(description),
            "inputSchema": .object([
                "type": .string("object"),
                "properties": .object(properties),
                "required": .array(required.map(NativeJSONValue.string)),
                "additionalProperties": .bool(false),
            ]),
        ])
    }
}

enum NativeMCPCodeWriteError: LocalizedError {
    case unsupportedTool(String)
    case invalidArguments(String)
    case sessionUnavailable
    case pathOutsideProject
    case symbolicLink
    case targetMissing
    case targetIsDirectory
    case targetIsNotFile
    case fileTooLarge
    case binaryFile
    case staleContext(String)
    case expectedMatches(expected: Int, actual: Int)
    case commitConflict([String])
    case commitFailed(String)

    var errorDescription: String? {
        switch self {
        case let .unsupportedTool(name): "不支持的代码修改工具：\(name)"
        case let .invalidArguments(message): message
        case .sessionUnavailable: "编辑会话不存在、已结束或不属于当前任务"
        case .pathOutsideProject: "路径超出当前项目范围"
        case .symbolicLink: "不允许通过符号链接修改项目外文件"
        case .targetMissing: "目标不存在"
        case .targetIsDirectory: "目标是目录，不能写入文本"
        case .targetIsNotFile: "目标不是可编辑文本文件"
        case .fileTooLarge: "文件超过本机代码修改工具的大小限制"
        case .binaryFile: "二进制文件不能使用文本修改工具编辑"
        case let .staleContext(path): "文件已发生变化，请重新读取后再修改：\(path)"
        case let .expectedMatches(expected, actual): "文本匹配数量不符合预期：期望 \(expected)，实际 \(actual)"
        case let .commitConflict(paths): "提交前发现文件已变化：\(paths.joined(separator: ", "))"
        case let .commitFailed(message): "提交文件修改失败：\(message)"
        }
    }
}
