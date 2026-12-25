import ChatOSCore
import Foundation

extension LocalAgentDirectTaskRequest {
    func resultKey(version: UInt64) -> String {
        "direct-task-result:\(graphID):\(version)"
    }

    func receipt(status: String, content: String) -> ProjectAgentMessageDraft {
        .init(
            senderKind: .agent, senderID: source.agentID,
            content: String(content.prefix(64_000)).trimmingCharacters(in: .whitespacesAndNewlines),
            replyToMessageID: source.triggerMessageID, sourceRunID: source.runID,
            causationID: "\(graphID)-\(status)", rootMessageID: source.rootMessageID,
            selectedProjects: project.map { [$0] } ?? []
        )
    }
}

extension PostgresAgentGroupChatStore {
    /// Commit the result, manager wake and publication cursor together. The original
    /// Human message remains the authority. The receipt is data, never a new request.
    func publishDirectTaskResult(
        _ request: LocalAgentDirectTaskRequest, status: String, version: UInt64, content: String
    ) throws -> Bool {
        let source = request.source
        let owner = source.ownerUserID
        return try transaction {
            let locked = try query("""
                SELECT published_task_version, finished FROM local_agent_direct_task_dispatches
                WHERE owner_user_id = ? AND graph_id = ? FOR UPDATE
                """, [.text(owner), .text(request.graphID)]) { row in
                    (row.text(0).flatMap(UInt64.init), row.integer(1) != 0)
                }.first
            guard let (previous, finished) = locked,
                  try directTaskRequest(ownerUserID: owner, graphID: request.graphID) == request else {
                throw AgentGroupChatError.conflict
            }
            if let previous, previous > version || (previous == version && finished) { return false }

            let result = try postMessageIdempotently(
                ownerUserID: owner, roomID: source.roomID,
                draft: request.receipt(status: "\(status)-v\(version)", content: content)
            )
            if status != "cancelled", try activeDirectTaskProfile(request) != nil {
                // Bind a pre-existing receipt by its envelope, independent of
                // the UI's localized Markdown formatting.
                let message = result.message
                guard message.senderKind == .agent, message.senderID == source.agentID,
                      message.replyToMessageID == source.triggerMessageID, message.sourceRunID == source.runID,
                      message.rootMessageID == source.rootMessageID,
                      message.selectedProjects == (request.project.map { [$0] } ?? []) else {
                    throw AgentGroupChatError.conflict
                }
                let delivery = ProjectAgentDelivery(
                    id: UUID().uuidString.lowercased(), ownerUserID: owner, roomID: source.roomID,
                    messageID: source.triggerMessageID, rootMessageID: source.rootMessageID,
                    targetAgentID: source.agentID, triggerKind: .directTaskResult,
                    status: .pending, attempt: 0, hopCount: source.hopCount,
                    deduplicationKey: request.resultKey(version: version),
                    createdAtUnixMs: result.message.createdAtUnixMs
                )
                try AgentDeliveryRepository.insert(database, deliveries: [delivery], preparedStatement: recordPreparedStatement)
            }
            try recordDirectTaskPublication(
                ownerUserID: owner, graphID: request.graphID, status: status, version: version, finished: true
            )
            return true
        }
    }

    /// An interrupt can be discovered long after the actual cancel. Preserve the
    /// receipt identity and its place in the original conversation, even on replay.
    func publishDirectCancellation(
        _ request: LocalAgentDirectTaskRequest, task: LocalAgentTaskRecord
    ) throws -> Bool {
        let source = request.source
        let owner = source.ownerUserID
        let key = "\(request.graphID)-cancelled-v\(task.version)"
        let origin: String? = switch task.cancelReason {
        case "用户从全局宠物面板取消任务": "已从宠物面板取消"
        case "user_cancelled_voice_task": "已在语音通话中取消"
        default: nil
        }
        let title = "**\(task.title) · 已取消**"
        let content = origin.map { title + "\n\n" + $0 } ?? title
        return try transaction {
            let published = try publishDirectTaskResult(
                request, status: "cancelled", version: task.version, content: content
            )
            // Only the exact app-generated receipt can be normalized. Never touch
            // a user's messages, ordinary replies or an earlier attempt's history.
            guard let message = try AgentMessageRepository.findByCausationID(
                database, ownerUserID: owner, roomID: source.roomID, causationID: key,
                preparedStatement: recordPreparedStatement, row: readMessage
            ), let notice = DirectTaskNotice(message), notice.kind == .cancelled,
               notice.senderID == source.agentID, notice.sourceID == source.triggerMessageID,
               notice.sourceRunID == source.runID, message.rootMessageID == source.rootMessageID,
               message.content == title || message.content == content else { return published }
            // Preserve ordering when clocks differ or adjacent progress events
            // share a millisecond. Never use the time of an unrelated newer chat.
            let prior = try scalarInt64("""
                SELECT COALESCE(MAX(created_at_unix_ms), 0)
                FROM project_agent_messages
                WHERE owner_user_id = ? AND room_id = ? AND (
                    id = ? OR (sender_kind = 'agent' AND sender_id = ? AND source_run_id = ?
                      AND reply_to_message_id = ? AND starts_with(causation_id, ?) AND id <> ?))
                """, [.text(owner), .text(source.roomID), .text(source.triggerMessageID), .text(source.agentID),
                      .text(source.runID), .text(source.triggerMessageID), .text(request.graphID + "-"), .text(message.id)])
            let stamp = min(message.createdAtUnixMs, max(task.updatedAtUnixMs, prior == .max ? prior : prior + 1))
            if message.createdAtUnixMs == stamp && message.content == content { return published }
            try execute("""
                UPDATE project_agent_messages SET created_at_unix_ms = ?, content = ?
                WHERE owner_user_id = ? AND room_id = ? AND id = ? AND causation_id = ?
                """, [.integer(stamp), .text(content), .text(owner), .text(source.roomID),
                      .text(message.id), .text(key)])
            return true
        }
    }

    /// Never substitute another task from the recent list. A retry can supersede
    /// this delivery even after it was claimed, including during restart recovery.
    func directTaskResult(_ context: LocalAgentChatRunContext) throws -> DirectTaskInboxItem? {
        guard context.selectedProjects != nil, context.lane == .manager,
              let wake = try readDelivery(ownerUserID: context.ownerUserID, deliveryID: context.deliveryID),
              wake.triggerKind == .directTaskResult, wake.status == .running,
              wake.roomID == context.roomID, wake.targetAgentID == context.agentID,
              wake.messageID == context.triggerMessageID, wake.rootMessageID == context.rootMessageID else { return nil }
        let key = wake.deduplicationKey.split(separator: ":")
        guard key.count == 3, let version = UInt64(key[2]),
              let request = try directTaskRequest(ownerUserID: context.ownerUserID, graphID: String(key[1])),
              request.resultKey(version: version) == wake.deduplicationKey,
              request.source.ownerUserID == context.ownerUserID, request.source.agentID == context.agentID,
              request.source.roomID == context.roomID, request.source.triggerMessageID == context.triggerMessageID,
              request.source.selectedProjects == context.selectedProjects, try activeDirectTaskProfile(request) != nil,
              let status = try query("""
                SELECT published_status FROM local_agent_direct_task_dispatches
                WHERE owner_user_id = ? AND graph_id = ? AND finished = 1 AND published_task_version = ?
                """, [.text(context.ownerUserID), .text(request.graphID), .integer(Int64(clamping: version))],
                row: { Self.string($0, 0) }).first,
              let receipt = try AgentMessageRepository.findByCausationID(
                database, ownerUserID: context.ownerUserID, roomID: context.roomID,
                causationID: "\(request.graphID)-\(status)-v\(version)",
                preparedStatement: recordPreparedStatement, row: readMessage
              ), let notice = DirectTaskNotice(receipt) else { return nil }
        var result = DirectTaskInboxItem(notice)
        result.sameRequest = true
        result.otherPending = try query("""
            SELECT count(*) FROM local_agent_direct_task_dispatches
            WHERE owner_user_id = ? AND finished = 0 AND graph_id <> ?
              AND request_json::json #>> '{source,roomID}' = ?
              AND request_json::json #>> '{source,agentID}' = ?
              AND request_json::json #>> '{source,triggerMessageID}' = ?
            """, [.text(context.ownerUserID), .text(request.graphID), .text(context.roomID),
                  .text(context.agentID), .text(context.triggerMessageID)]) { Int($0.integer(0)) }.first
        return result
    }
}
