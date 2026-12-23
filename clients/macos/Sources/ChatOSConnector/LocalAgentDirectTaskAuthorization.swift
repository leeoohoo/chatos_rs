import ChatOSCore
import Foundation

extension LocalAgentConversationResourceBinding {
    static let directRoomPrefix = "agent-direct-"

    static func directRoom(_ roomID: String) -> Self {
        .init(kind: .contact, resourceID: directRoomPrefix + roomID)
    }

    var isDirectRoom: Bool { kind == .contact && resourceID.hasPrefix(Self.directRoomPrefix) }
}

extension LocalAgentDirectTaskRequest {
    var matchesSelection: Bool {
        guard let selected = source.selectedProjects else { return false }
        if let project { return selected.contains(project) }
        return selected.isEmpty
    }

    var displayName: String { project?.name ?? "本机" }
    var taskID: String { "agent-direct-task-" + graphID.dropFirst("agent-direct-graph-".count) }

    var input: [String: LocalAgentJSONValue]? {
        guard case let .object(command) = command,
              case let .array(tasks)? = command["tasks"], tasks.count == 1,
              case let .object(task) = tasks[0], task["task_id"] == .string(taskID),
              case let .object(input)? = task["input"] else { return nil }
        return input
    }
}

enum DirectTaskFileScope: Sendable { case workspace, computer }

extension PostgresAgentGroupChatStore {
    // A background task can outlive the manager delivery. Validate its durable
    // receipt, originating human message and current room membership.
    func activeDirectTaskProfile(_ request: LocalAgentDirectTaskRequest) throws -> LocalAgentProfile? {
        let source = request.source
        guard request.matchesSelection, source.lane == .manager else { return nil }
        do {
            let profile = try activeDirectProfile(owner: source.ownerUserID, room: source.roomID, agent: source.agentID)
            guard let trigger = try message(ownerUserID: source.ownerUserID, roomID: source.roomID,
                                            messageID: source.triggerMessageID),
                  trigger.senderKind == .human, trigger.senderID == source.ownerUserID,
                  trigger.selectedProjects == source.selectedProjects, request.input?["source_user_message"] == .string(trigger.content)
            else { return nil }
            return profile
        } catch AgentGroupChatError.permissionDenied, AgentGroupChatError.notFound {
            return nil
        }
    }

    func directTaskFileScope(_ run: LocalAgentRunRecord, binding: LocalAgentConversationResourceBinding) throws -> DirectTaskFileScope? {
        let prefix = "agent-direct-task-"
        guard run.ownerEntityType == "task", run.profileKey == "task_execution", run.ownerEntityID.hasPrefix(prefix),
              case let .object(input) = run.input, input["project_id"] == nil,
              let request = try directTaskRequest(
                ownerUserID: run.ownerUserID, graphID: "agent-direct-graph-" + run.ownerEntityID.dropFirst(prefix.count)
              ), request.project == nil, request.source.ownerUserID == run.ownerUserID, request.taskID == run.ownerEntityID,
              binding == .directRoom(request.source.roomID),
              input["agent_direct_room_id"] == .string(request.source.roomID),
              input["agent_direct_message_id"] == .string(request.source.triggerMessageID),
              input["agent_id"] == .string(request.source.agentID),
              let submitted = request.input,
              // Host may add task_graph_context but must preserve the submitted fields.
              submitted.allSatisfy({ input[$0.key] == $0.value }),
              input["remote_connection_id"] == nil, let profile = try activeDirectTaskProfile(request) else { return nil }
        // Recheck on every invocation. A later grant cannot widen an older task.
        return request.computerFileReadWrite == true &&
            profile.draft.permissionIDs.contains(LocalAgentPermission.computerFileReadWrite) ? .computer : .workspace
    }
}
