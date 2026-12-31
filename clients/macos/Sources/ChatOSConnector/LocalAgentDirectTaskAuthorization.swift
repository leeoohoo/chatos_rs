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
        if let peers = composeReadProjects {
            guard let project, source.messageTools.contains(.terminal),
                  peers.allSatisfy({ $0.id != project.id && selected.contains($0) }) else { return false }
        }
        if let project { return selected.contains(project) }
        return selected.isEmpty
    }

    var displayName: String { project?.label(in: source.selectedProjects ?? []) ?? "本机" }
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
    func taskAgentProfile(_ context: LocalAgentChatRunContext) throws -> LocalAgentProfile {
        let owner = context.ownerUserID
        guard context.messageTools.contains(.tasks) else { throw AgentGroupChatError.permissionDenied }
        if !context.isGroupChat {
            return try activeDirectProfile(owner: owner, room: context.roomID, agent: context.agentID)
        }
        guard try canReadAgentHistory(context: context, roomID: context.roomID),
              let profile = try readAgent(ownerUserID: owner, agentID: context.agentID), profile.status == .active
        else { throw AgentGroupChatError.permissionDenied }
        return profile
    }

    func canManageAgentTasks(_ context: LocalAgentChatRunContext) throws -> Bool {
        guard context.messageTools.contains(.tasks) else { return false }
        if context.messageTools.contains(.personalTools) { return try directMessageGrants(context) != nil }
        return try hasMessageGrant(.tasks, context: context)
    }

    // A background task can outlive its source delivery. Recheck its durable
    // receipt, original message, current membership and grant ceiling.
    func activeDirectTaskProfile(_ request: LocalAgentDirectTaskRequest) throws -> LocalAgentProfile? {
        let source = request.source
        guard request.matchesSelection, source.lane == .manager else { return nil }
        do {
            let profile = try taskAgentProfile(source)
            if !source.messageTools.contains(.terminal) {
                guard request.project != nil, request.remoteTarget == nil, request.computerFileReadWrite != true,
                      case let .object(options)? = request.input?["tool_options"],
                      options["enabled_builtin_kinds"] == .array([.string("CodeMaintainerRead")])
                else { return nil }
            }
            guard let trigger = try message(ownerUserID: source.ownerUserID, roomID: source.roomID,
                                            messageID: source.triggerMessageID),
                  source.isGroupChat || (trigger.senderKind == .human && trigger.senderID == source.ownerUserID),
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
              request.matchesRemoteScope(input), let profile = try activeDirectTaskProfile(request) else { return nil }
        // Recheck on every invocation. A later grant cannot widen an older task.
        return request.computerFileReadWrite == true &&
            profile.draft.permissionIDs.contains(LocalAgentPermission.computerFileReadWrite) ? .computer : .workspace
    }
}
