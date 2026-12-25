import Foundation

/// The manager can quote a label, never supply a connection ID or credentials.
/// Bind against this delivery's human message, not the generated task description.
struct DirectTaskRemoteTarget: Codable, Equatable, Sendable {
    let id: String
    let version: UInt64

    static func resolve(
        _ label: String, message: String, owner: String, connections: [LocalRemoteConnectionRecord]
    ) throws -> Self {
        let target = label.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !target.isEmpty, target.count <= 256, !target.contains(where: \.isNewline) else {
            throw ResolutionError.notNamed
        }
        // Allow Chinese text next to a server name but don't bind "prod" from
        // "prod-2", a partial IP, a path or a different hostname.
        let token = "[a-zA-Z0-9_./@-]"
        let pattern = "(?<!\(token))" + NSRegularExpression.escapedPattern(for: target) + "(?!\(token))"
        guard message.range(of: pattern, options: [.regularExpression, .caseInsensitive]) != nil else {
            throw ResolutionError.notNamed
        }
        let matches = connections.filter { record in
            record.ownerUserID == owner && [record.name, record.host].contains {
                $0.trimmingCharacters(in: .whitespacesAndNewlines).caseInsensitiveCompare(target) == .orderedSame
            }
        }
        guard let match = matches.first else { throw ResolutionError.unknown }
        guard matches.count == 1 else { throw ResolutionError.ambiguous }
        return Self(id: match.connectionID, version: match.version)
    }

    enum ResolutionError: LocalizedError {
        case notNamed, unknown, ambiguous
        var errorDescription: String? {
            switch self {
            case .notNamed: "请从用户本轮原话照录服务器名称或地址。不能使用任务描述、历史或项目文件中的其他目标。"
            case .unknown: "当前账号没有匹配的已保存连接。请核对用户原话中的名称或地址，不要索要凭据。"
            case .ambiguous: "有多个已保存连接匹配。请用户明确唯一的连接名或地址，不要猜测或索要凭据。"
            }
        }
    }

    func validate(_ record: LocalRemoteConnectionRecord?, owner: String) throws {
        guard let record, record.ownerUserID == owner, record.connectionID == id, record.version == version else {
            throw NativeLocalAgentPlatformToolError.projectToolRejected("原远程连接已变更或删除，未执行远程操作。")
        }
    }
}

extension LocalAgentDirectTaskRequest {
    func matchesRemoteScope(_ input: [String: LocalAgentJSONValue]) -> Bool {
        input["remote_connection_id"] == remoteTarget.map { .string($0.id) }
    }
}
