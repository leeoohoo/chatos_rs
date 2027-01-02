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
    /// Only a matching, fully observed success can share the completing turn.
    /// Failed/blocked attempts keep their independent recovery authority.
    func completeObservedResults(_ turn: ProjectAgentDelivery, receipts: Set<String>, now: Int64) throws {
        try execute("""
            UPDATE project_agent_deliveries wake SET status = 'completed', completed_at_unix_ms = ?1
            FROM project_agent_messages m JOIN local_agent_direct_task_dispatches d
              ON d.owner_user_id = m.owner_user_id
             AND m.causation_id = d.graph_id || '-succeeded-v' || d.published_task_version
             AND d.finished = 1 AND d.published_status = 'succeeded'
             AND d.request_json::json #>> '{source,runID}' = m.source_run_id
             AND COALESCE(d.continuation_message_id, m.reply_to_message_id) = ?5
            WHERE wake.owner_user_id = ?2 AND wake.room_id = ?3 AND wake.target_agent_id = ?4
              AND wake.message_id = ?5 AND wake.trigger_kind = 'direct_task_result'
              AND wake.status = 'pending' AND wake.attempt = 0
              AND wake.deduplication_key = 'direct-task-result:' || d.graph_id || ':' || d.published_task_version
              AND m.id IN (SELECT json_array_elements_text(?6::json))
              AND m.owner_user_id = ?2 AND m.room_id = ?3 AND m.sender_id = ?4
              AND m.sender_kind = 'agent' AND m.reply_to_message_id = ?5 AND m.voice_call_id IS NULL
              AND NOT EXISTS (SELECT 1 FROM local_agent_group_chat_runs r
                              WHERE r.owner_user_id = wake.owner_user_id AND r.delivery_id = wake.id)
            """, [.integer(now), .text(turn.ownerUserID), .text(turn.roomID), .text(turn.targetAgentID),
                  .text(turn.messageID), .text(try encodeStrings(receipts.sorted()))])
    }

    /// Serialize the receipt itself with terminal publication. Protecting only
    /// the cursor allows an older graph read to append progress after a stop.
    func publishDirectProgress(
        _ request: LocalAgentDirectTaskRequest, version: UInt64, status: String, content: String
    ) throws -> Bool {
        let source = request.source
        return try transaction {
            let allowed = try scalarInt64("""
                SELECT 1 FROM local_agent_direct_task_dispatches
                WHERE owner_user_id = ? AND graph_id = ?
                  AND (published_task_version IS NULL OR published_task_version < ?
                       OR (published_task_version = ? AND finished = 0))
                FOR UPDATE
                """, [.text(source.ownerUserID), .text(request.graphID), .integer(Int64(clamping: version)),
                      .integer(Int64(clamping: version))])
            guard allowed == 1 else { return false }
            let result = try postMessageIdempotently(
                ownerUserID: source.ownerUserID, roomID: source.roomID,
                draft: request.receipt(status: status, content: content)
            )
            // Cursor replay must never move progress back to an earlier event.
            if !result.deduplicated, request.work != nil {
                try execute("""
                    UPDATE local_agent_direct_task_dispatches SET last_progress_id=?, last_progress_version=?
                    WHERE owner_user_id=? AND graph_id=? AND finished=0
                    """, [.text(result.message.id), .integer(Int64(clamping: version)),
                          .text(source.ownerUserID), .text(request.graphID)])
            }
            return !result.deduplicated
        }
    }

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

    /// Match the exact finished attempt, including after the execution Host
    /// has pruned the graph. An older final notice cannot stand in for a retry.
    func publishedDirectTaskNotice(
        _ request: LocalAgentDirectTaskRequest, version: UInt64? = nil
    ) throws -> DirectTaskNotice? {
        let source = request.source
        guard let message = try query("""
            SELECT m.owner_user_id, m.id, m.room_id, m.sender_kind, m.sender_id, m.content, m.reply_to_message_id,
                   m.source_run_id, m.causation_id, m.root_message_id, m.hop_count, m.created_at_unix_ms,
                   m.project_selection_json
            FROM local_agent_direct_task_dispatches d JOIN project_agent_messages m
              ON d.owner_user_id = m.owner_user_id
             AND m.causation_id = d.graph_id || '-' || d.published_status || '-v' || d.published_task_version
            WHERE d.owner_user_id = ? AND d.graph_id = ? AND d.finished = 1
              AND d.published_task_version = COALESCE(?::bigint, d.published_task_version)
              AND m.room_id = ? AND m.sender_kind = 'agent' AND m.sender_id = ? AND m.voice_call_id IS NULL
              AND m.source_run_id = ? AND m.reply_to_message_id = ?
            """, [.text(source.ownerUserID), .text(request.graphID), .optionalText(version.map(String.init)),
                  .text(source.roomID), .text(source.agentID), .text(source.runID), .text(source.triggerMessageID)],
            row: readMessageBase).first, let notice = DirectTaskNotice(message),
              notice.kind.isFinal, notice.project?.id == request.project?.id else { return nil }
        return notice
    }

    /// Never substitute another task from the recent list. A retry can supersede
    /// this delivery even after it was claimed, including during restart recovery.
    func currentTaskResult(_ context: LocalAgentChatRunContext)
        throws -> (request: LocalAgentDirectTaskRequest, version: UInt64, notice: DirectTaskNotice)? {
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
              let notice = try publishedDirectTaskNotice(request, version: version), notice.kind != .cancelled
        else { return nil }
        return (request, version, notice)
    }

    func directTaskResult(_ context: LocalAgentChatRunContext) throws -> DirectTaskInboxItem? {
        guard let (request, version, notice) = try currentTaskResult(context) else { return nil }
        var result = DirectTaskInboxItem(notice, detailLimit: 3200)
        result.taskVersion = version
        result.sameRequest = true
        // An explicit continuation can resume an older graph while dispatching
        // other parts of the same request. Group by that message for reporting
        // only. No task control or delivery ownership is transferred.
        let group = try query("""
            SELECT current.continuation_note, current.continuation_message_id,
              count(*) FILTER (WHERE sibling.finished = 0),
              count(*) FILTER (WHERE sibling.finished = 1 AND sibling.published_status IN ('blocked','failed')),
              to_json((array_agg(sibling.graph_id ORDER BY sibling.graph_id)
                  FILTER (WHERE sibling.finished = 1 AND sibling.published_status IN ('blocked','failed')))[1:12])::text
            FROM local_agent_direct_task_dispatches current
            LEFT JOIN local_agent_direct_task_dispatches sibling
              ON sibling.owner_user_id = current.owner_user_id AND sibling.graph_id <> current.graph_id
             AND sibling.request_json::json #>> '{source,roomID}' = ?3
             AND sibling.request_json::json #>> '{source,agentID}' = ?4
             AND CASE WHEN json_array_length(?5::json) = 0
                      THEN sibling.request_json::json #>> '{project,id}' IS NULL
                       AND sibling.request_json::jsonb #> '{source,selectedProjects}' = '[]'::jsonb
                      ELSE sibling.request_json::json #>> '{project,id}' IN (SELECT value FROM json_array_elements_text(?5::json))
                 END
             AND CASE WHEN current.work_ref IS NOT NULL AND sibling.work_ref IS NOT NULL
                      THEN sibling.work_ref = current.work_ref
                      ELSE COALESCE(sibling.continuation_message_id, sibling.request_json::json #>> '{source,triggerMessageID}') =
                           COALESCE(current.continuation_message_id, current.request_json::json #>> '{source,triggerMessageID}')
                 END
            WHERE current.owner_user_id = ?1 AND current.graph_id = ?2
            GROUP BY current.graph_id, current.continuation_note, current.continuation_message_id
            """, [.text(context.ownerUserID), .text(request.graphID), .text(context.roomID),
                  .text(context.agentID), .text(try encodeStrings((context.selectedProjects ?? []).map(\.id)))]) { row in
            (note: Self.optionalString(row, 0), message: Self.optionalString(row, 1),
             pending: Int(row.integer(2)), unresolved: Int(row.integer(3)),
             refs: try Self.optionalString(row, 4).map { try JSONDecoder().decode([String].self, from: Data($0.utf8)) })
        }.first
        result.reportingMessageID = group?.message
        let reportID = group?.message ?? context.triggerMessageID
        result.previousAgentReport = try previousRequestReports(context, messageIDs: [reportID])[reportID]
        // Keep the actual follow-up distinct from an executor's paraphrase,
        // even after it has fallen outside the recent dialogue window.
        if let id = group?.message,
           let followUp = try agentHistory(context: context, roomID: context.roomID,
               onlyMessageID: id, excludingTaskReceipts: true, limit: 1).first?.message,
           followUp.causationID?.hasPrefix("voice-task-") != true,
           // agentHistory already excludes projects outside this wake. The
           // follow-up must still include the actual task target.
           let selected = followUp.selectedProjects,
           request.project.map({ project in selected.contains { $0.id == project.id } }) ?? selected.isEmpty,
           followUp.senderKind == .human || (context.isGroupChat && followUp.senderKind == .agent),
           !VoicePrivacy.sensitive(followUp.content) {
            result.continuationRequest = DirectTaskInboxItem.preview(followUp.content, limit: 800)
        }
        result.otherPending = group?.pending
        result.otherUnresolved = group?.unresolved
        result.unresolvedTaskRefs = group?.refs
        result.bind(request, change: group?.note)
        if let work = request.work {
            result.workContext = try workContext(work, context: context, project: request.project,
                remote: request.remoteTarget, excluding: request.resultKey(version: version))
        }
        return result
    }
}
