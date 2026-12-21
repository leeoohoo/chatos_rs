import ChatOSCore
import Foundation

/// Delivery completion only means the manager finished its cycle. A delegated
/// job may still be running, so never translate this to "the task succeeded".
public enum VoiceTaskStatus: String, Sendable {
    case pending, running, completed, failed, needsReview, cancelled
}

extension SQLiteAgentGroupChatStore {
    func voiceReference(context: LocalAgentChatRunContext, trigger: ProjectAgentMessage) throws -> String? {
        guard trigger.causationID?.hasPrefix("voice-task-") == true,
              context.triggerMessageID == trigger.id, context.rootMessageID == trigger.id,
              trigger.ownerUserID == context.ownerUserID, trigger.senderKind == .human,
              trigger.senderID == context.ownerUserID, trigger.roomID == context.roomID,
              trigger.selectedProjects == context.selectedProjects else { return nil }
        if let route = voiceTaskRoutes[trigger.id] {
            guard route.owner == context.ownerUserID, route.agent == context.agentID,
                  route.room == context.roomID, route.projects == context.selectedProjects else { return nil }
            return route.reference ?? route.liveContext ?? ""
        }
        // A queued task can be claimed after hang-up or process restart. Read
        // only its own reference, never reopen the audio or reply route.
        return try query("""
            SELECT m.voice_task_reference FROM project_agent_messages m
            JOIN project_agent_deliveries d ON d.owner_user_id = m.owner_user_id
                AND d.room_id = m.room_id AND d.message_id = m.id
            WHERE m.owner_user_id = ? AND m.room_id = ? AND m.id = ?
              AND d.id = ? AND d.target_agent_id = ? AND d.root_message_id = m.id
              AND m.voice_call_id IS NOT NULL AND m.voice_task_reference IS NOT NULL
            """, [.text(context.ownerUserID), .text(context.roomID), .text(trigger.id),
                  .text(context.deliveryID), .text(context.agentID)]) { Self.string($0, 0) }.first
    }

    func activeVoiceProjects(_ delivery: ProjectAgentDelivery, route: VoiceTaskRoute) throws -> [LocalAgentDirectTaskRequest] {
        guard voiceTaskRoutes[delivery.messageID]?.id == route.id else { throw AgentGroupChatError.permissionDenied }
        let requests = try query("""
            SELECT request_json FROM local_agent_direct_task_dispatches
            WHERE owner_user_id = ? AND finished = 0
              AND json_extract(request_json, '$.source.triggerMessageID') = ?
              AND json_extract(request_json, '$.source.deliveryID') = ?
            """, [.text(route.owner), .text(delivery.messageID), .text(delivery.id)]) { statement in
            try JSONDecoder().decode(LocalAgentDirectTaskRequest.self, from: Data(Self.string(statement, 0).utf8))
        }
        guard requests.allSatisfy({ request in
            request.source.ownerUserID == route.owner && request.source.roomID == route.room &&
            request.source.agentID == route.agent && request.source.rootMessageID == delivery.messageID &&
            request.source.selectedProjects == route.projects && route.projects.contains(request.project)
        }) else { throw AgentGroupChatError.permissionDenied }
        return requests
    }

    func voiceTaskStatus(_ task: ProjectAgentDelivery, route: VoiceTaskRoute,
                         modelID: String, cancelPending: Bool) throws -> VoiceTaskStatus {
        guard voiceTaskRoutes[task.messageID]?.id == route.id,
              task.ownerUserID == route.owner, task.roomID == route.room, task.targetAgentID == route.agent,
              task.messageID == task.rootMessageID else { throw AgentGroupChatError.permissionDenied }
        if cancelPending {
            try Task.checkCancellation()
            guard try activeDirectProfile(owner: route.owner, room: route.room, agent: route.agent)
                .draft.modelConfigID == modelID else { throw AgentGroupChatError.conflict }
            // Conditional update races safely with claimNextDelivery, even
            // when another connection claims this delivery during the call.
            try execute(
                """
                UPDATE project_agent_deliveries
                SET status = 'cancelled', completed_at_unix_ms = ?
                WHERE owner_user_id = ? AND room_id = ? AND target_agent_id = ?
                  AND id = ? AND message_id = ? AND root_message_id = message_id
                  AND status = 'pending' AND attempt = 0
                """,
                [.integer(Self.now()), .text(route.owner), .text(route.room), .text(route.agent),
                 .text(task.id), .text(task.messageID)]
            )
        }
        guard let current = try delivery(ownerUserID: route.owner, deliveryID: task.id),
              current.roomID == route.room, current.targetAgentID == route.agent,
              current.messageID == task.messageID, current.rootMessageID == task.messageID else {
            throw AgentGroupChatError.permissionDenied
        }
        if current.status == .failed || current.status == .running {
            if try scalarInt64("""
                SELECT COUNT(*) FROM local_agent_group_chat_runs
                WHERE owner_user_id = ? AND delivery_id = ? AND status = 'needsReview'
                """, [.text(route.owner), .text(task.id)]) > 0 { return .needsReview }
        }
        switch current.status {
        case .pending: return .pending
        case .running: return .running
        case .completed: return .completed
        case .failed: return .failed
        case .cancelled: return .cancelled
        }
    }
}
