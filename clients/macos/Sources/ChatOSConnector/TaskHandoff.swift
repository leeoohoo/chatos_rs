import ChatOSCore
import Foundation

extension LocalAgentDirectTaskRequest {
    var terminalDirectory: String? {
        guard case let .string(path)? = input?["terminal_directory"] else { return nil }
        return path
    }
}

/// A one-hop snapshot, not the previous graph's input, command or permissions.
struct TaskHandoff: Sendable {
    let directory: String?
    let originPin: String?
    let value: LocalAgentJSONValue

    static func validDirectory(_ path: String, root: URL) -> Bool {
        guard (1...1024).contains(path.count), !path.hasPrefix("/"), !path.hasPrefix("~"),
              !path.split(separator: "/").contains(".."), !VoicePrivacy.sensitive(path),
              !path.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else { return false }
        return (try? NativeLocalAgentExecutionDirectoryResolver.resolve(path, projectRoot: root)) != nil
    }
}

extension PostgresAgentGroupChatStore {
    func taskHandoff(_ context: LocalAgentChatRunContext, project: ProjectAgentMessageProject?,
                     remote: DirectTaskRemoteTarget?) throws -> TaskHandoff? {
        guard context.messageTools.contains(.tasks),
              let (parent, version, notice) = try currentTaskResult(context),
              parent.project?.id == project?.id, parent.remoteTarget == remote,
              notice.kind == .succeeded, let delivery = try readDelivery(
                ownerUserID: context.ownerUserID, deliveryID: context.deliveryID
              ), let id = try reportMessageID(delivery) else { return nil }
        let item = DirectTaskInboxItem(notice, detailLimit: 1800)
        var fields: [String: LocalAgentJSONValue] = [
            "origin": .string("agent"), "status_scope": .string("task_execution"),
            "status": .string(item.status), "version": .number(Double(version)),
            "updated_at_unix_ms": .number(Double(item.updatedAtUnixMs))
        ]
        if let title = item.title { fields["title"] = .string(title) }
        if let detail = item.detail {
            fields["result"] = .string(detail)
            fields["result_truncated"] = .bool(item.detailTruncated == true)
        }
        if let report = try previousRequestReports(context, messageIDs: [id])[id] {
            fields["previous_agent_report"] = try JSONDecoder().decode(
                LocalAgentJSONValue.self, from: JSONEncoder().encode(report))
        }
        var originPin: String?
        if case let .string(pin)? = parent.input?["project_git_origin_sha256"] { originPin = pin }
        return .init(directory: parent.terminalDirectory, originPin: originPin, value: .object(fields))
    }
}
