import ChatOSCore
import Foundation

/// A snapshot of the last published facts, separate from the person's messages
/// and from long-term Memory. A fresh inbox read can observe a later attempt.
struct DirectTaskInboxItem: Codable, Sendable {
    let taskRef: String
    let status: String
    let blockerHandling: String?
    let finished: Bool
    var sameRequest: Bool?
    var otherPending: Int?
    let updatedAtUnixMs: Int64
    let project: String?
    let title: String?
    let detail: String?

    enum CodingKeys: String, CodingKey {
        case taskRef = "task_ref"
        case blockerHandling = "blocker_handling"
        case sameRequest = "same_request"
        case otherPending = "other_pending"
        case status, finished, project, title, detail
        case updatedAtUnixMs = "updated_at_unix_ms"
    }

    init(_ notice: DirectTaskNotice) {
        taskRef = notice.graphID
        status = notice.kind.rawValue
        // Guidance for delivery only. The current Host report owns the evidence and question.
        blockerHandling = switch (notice.kind, notice.stateHint) {
        case (.blocked, .userInput): "verify_user_action"
        case (.blocked, .review): "needs_review"
        case (.blocked, _): "report_only"
        default: nil
        }
        finished = notice.kind.isFinal
        updatedAtUnixMs = notice.createdAtUnixMs
        project = notice.project?.name
        title = VoicePrivacy.sensitive(notice.title) ? nil : String(notice.title.prefix(160))
        detail = notice.text.isEmpty || VoicePrivacy.sensitive(notice.text) ? nil : Self.preview(notice.text, limit: 750)
    }

    /// Keep the conclusion or question at the end of a long report or earlier reply.
    /// Callers screen the full text for sensitive data before taking an excerpt.
    static func preview(_ text: String, limit: Int) -> String {
        guard text.count > limit else { return text }
        let gap = "\n[…]\n"
        guard limit > gap.count else { return String(text.prefix(max(0, limit))) }
        let remaining = limit - gap.count
        let head = remaining / 2
        return String(text.prefix(head)) + gap + String(text.suffix(remaining - head))
    }
}

extension PostgresAgentGroupChatStore {
    func directTaskInbox(_ context: LocalAgentChatRunContext) throws -> [DirectTaskInboxItem]? {
        guard let selected = context.selectedProjects, context.lane == .manager else { return nil }
        _ = try taskAgentProfile(context)
        // A graph can publish many updates, including retries after a blocked
        // result. Match the app-owned dispatch, then pick only its newest receipt.
        let rows = try query("""
            WITH latest AS (
              SELECT DISTINCT ON (d.graph_id) m.id, m.insertion_order
              FROM project_agent_messages m
              JOIN local_agent_direct_task_dispatches d
                ON d.owner_user_id = m.owner_user_id
               AND d.graph_id = substring(m.causation_id from '^(agent-direct-graph-[0-9a-f]{64})-')
               AND d.request_json::json #>> '{source,roomID}' = m.room_id
               AND d.request_json::json #>> '{source,agentID}' = m.sender_id
               AND d.request_json::json #>> '{source,runID}' = m.source_run_id
               AND d.request_json::json #>> '{source,triggerMessageID}' = m.reply_to_message_id
              WHERE m.owner_user_id = ?1 AND m.room_id = ?2 AND m.sender_kind = 'agent' AND m.sender_id = ?3
                AND m.voice_call_id IS NULL AND m.causation_id LIKE 'agent-direct-graph-%'
                AND CASE WHEN json_array_length(?4::json) = 0
                    THEN d.request_json::json #>> '{project,id}' IS NULL AND m.project_selection_json::jsonb = '[]'::jsonb
                    ELSE json_array_length(m.project_selection_json::json) = 1
                     AND m.project_selection_json::json #>> '{0,id}' = d.request_json::json #>> '{project,id}'
                     AND d.request_json::json #>> '{project,id}' IN (SELECT value FROM json_array_elements_text(?4::json))
                    END
              ORDER BY d.graph_id,
                CASE WHEN d.finished = 1 AND m.causation_id = d.graph_id || '-' || d.published_status
                       || '-v' || d.published_task_version THEN 0 ELSE 1 END,
                m.insertion_order DESC
            )
            SELECT m.owner_user_id, m.id, m.room_id, m.sender_kind, m.sender_id, m.content, m.reply_to_message_id,
                   m.source_run_id, m.causation_id, m.root_message_id, m.hop_count, m.created_at_unix_ms,
                   m.project_selection_json
            FROM latest JOIN project_agent_messages m ON m.owner_user_id = ?1 AND m.id = latest.id
            ORDER BY m.created_at_unix_ms DESC, latest.insertion_order DESC LIMIT 3
            """, [.text(context.ownerUserID), .text(context.roomID), .text(context.agentID),
                  .text(try encodeStrings(selected.map(\.id)))], row: readMessageBase)
        let items = rows.compactMap(DirectTaskNotice.init).map { notice in
            var item = DirectTaskInboxItem(notice)
            item.sameRequest = notice.sourceID == context.triggerMessageID
            return item
        }
        return items.isEmpty ? nil : items
    }
}

extension PostgresAgentGroupChatStore {
    /// Archive rows do not depend on a live execution host or its retention window.
    private static let archiveScope = """
        FROM local_agent_direct_task_dispatches d
        JOIN project_agent_messages m ON m.owner_user_id = d.owner_user_id
          AND m.id = d.request_json::json #>> '{source,triggerMessageID}'
          AND m.room_id = d.request_json::json #>> '{source,roomID}'
        WHERE d.owner_user_id = ? AND d.request_json::json #>> '{source,agentID}' = ? AND d.finished = 1
        """

    public func directTaskArchivePage(ownerUserID: String, agentID: String, offset: Int, limit: Int)
        throws -> (items: [LocalAgentDirectTaskActivity], total: Int) {
        guard offset >= 0, (0...100).contains(limit) else { throw AgentGroupChatError.invalidField("page") }
        return try transaction {
            let total = try scalarInt64("SELECT count(*) " + Self.archiveScope, [.text(ownerUserID), .text(agentID)])
            let rows = try directTaskArchive(ownerUserID: ownerUserID, agentID: agentID, offset: offset, limit: limit)
            return (rows, Int(total))
        }
    }

    public func directTaskArchive(ownerUserID: String, agentID: String, offset: Int = 0, limit: Int = Int.max)
        throws -> [LocalAgentDirectTaskActivity] {
        try query("""
            SELECT d.graph_id, m.room_id, m.id, d.request_json::json #>> '{project,name}',
                   d.request_json::json #>> '{command,tasks,0,title}', d.published_status
            \(Self.archiveScope)
            ORDER BY m.created_at_unix_ms DESC, d.graph_id DESC LIMIT ? OFFSET ?
            """, [.text(ownerUserID), .text(agentID), .integer(Int64(limit)), .integer(Int64(offset))]) { row in
            .init(id: Self.string(row, 0), roomID: Self.string(row, 1), sourceMessageID: Self.string(row, 2),
                  projectName: Self.optionalString(row, 3) ?? "本机", title: Self.optionalString(row, 4) ?? "后台任务",
                  taskStatus: Self.string(row, 5), runStatus: nil, activity: nil)
        }
    }

    public func directTaskReport(ownerUserID: String, agentID: String, roomID: String,
                                 graphID: String) throws -> [DirectTaskNotice] {
        guard let request = try directTaskRequest(ownerUserID: ownerUserID, graphID: graphID),
              request.graphID == graphID, request.source.roomID == roomID,
              request.source.ownerUserID == ownerUserID, request.source.agentID == agentID else {
            throw AgentGroupChatError.notFound
        }
        let rows = try query("""
            SELECT owner_user_id, id, room_id, sender_kind, sender_id, content, reply_to_message_id,
                   source_run_id, causation_id, root_message_id, hop_count, created_at_unix_ms, project_selection_json
            FROM project_agent_messages
            WHERE owner_user_id = ? AND room_id = ? AND sender_id = ? AND sender_kind = 'agent'
              AND source_run_id = ? AND reply_to_message_id = ? AND causation_id LIKE ? AND voice_call_id IS NULL
            ORDER BY insertion_order
            """, [.text(ownerUserID), .text(roomID), .text(agentID), .text(request.source.runID),
                  .text(request.source.triggerMessageID), .text(graphID + "-%")], row: readMessageBase)
        return rows.compactMap(DirectTaskNotice.init).filter { $0.graphID == graphID && $0.project?.id == request.project?.id }
    }
}

/// The automatic wake keeps a compact preview. Explicit lookup pages the durable
/// dispatches, including a task that has not produced a progress message yet.
extension PostgresAgentGroupChatStore {
    func directTaskPage(_ context: LocalAgentChatRunContext, before: String?,
                        limit: Int = 12) throws -> [String: LocalAgentJSONValue] {
        guard let selected = context.selectedProjects, context.lane == .manager, (1...50).contains(limit)
        else { throw AgentGroupChatError.permissionDenied }
        _ = try taskAgentProfile(context)
        // Result wakes and voice calls never confer control over earlier text tasks.
        let control = try isDirectControlTurn(context) && canManageAgentTasks(context)
        let rows: [[String: LocalAgentJSONValue]] = try query("""
            WITH candidates AS (
              SELECT d.graph_id, d.published_status, d.finished, m.insertion_order, m.created_at_unix_ms, m.id,
                     d.request_json::json #>> '{command,tasks,0,title}' AS title,
                     d.request_json::json #>> '{project,name}' AS project,
                     d.request_json::json #>> '{remoteTarget,id}' IS NOT NULL AS remote_bound,
                     d.request_json::json->>'remoteLabel' AS remote_label,
                     CASE WHEN json_array_length(?4::json) = 0
                       THEN d.request_json::json #>> '{project,id}' IS NULL AND m.project_selection_json::jsonb = '[]'::jsonb
                       ELSE d.request_json::json #>> '{project,id}' IN (SELECT value FROM json_array_elements_text(?4::json))
                     END AS selected,
                     m.voice_task_reference IS NULL AND COALESCE(m.causation_id, '') NOT LIKE 'voice-task-%' AS text_turn
              FROM local_agent_direct_task_dispatches d
              JOIN project_agent_messages m ON m.owner_user_id = d.owner_user_id
               AND m.id = d.request_json::json #>> '{source,triggerMessageID}'
               AND m.room_id = d.request_json::json #>> '{source,roomID}'
              WHERE d.owner_user_id = ?1 AND m.room_id = ?2 AND d.request_json::json #>> '{source,roomID}' = ?2
                AND ((m.sender_kind = 'human' AND m.sender_id = ?1) OR m.sender_kind = 'agent')
                AND m.voice_call_id IS NULL AND d.request_json::json #>> '{source,agentID}' = ?3
            ), scoped AS (
              SELECT * FROM candidates WHERE selected OR (
                ?7 = 1 AND text_turn AND (finished = 0 OR published_status = 'blocked')
                AND insertion_order < (SELECT insertion_order FROM project_agent_messages
                                       WHERE owner_user_id = ?1 AND room_id = ?2 AND id = ?8)
              )
            )
            SELECT graph_id, published_status, finished, created_at_unix_ms, id, title, project, remote_bound, remote_label, selected
            FROM scoped WHERE ?5::text IS NULL OR (insertion_order, graph_id) <
              (SELECT insertion_order, graph_id FROM scoped WHERE graph_id = ?5)
            ORDER BY insertion_order DESC, graph_id DESC LIMIT ?6
            """, [.text(context.ownerUserID), .text(context.roomID), .text(context.agentID),
                  .text(try encodeStrings(selected.map(\.id))), .optionalText(before), .integer(Int64(limit + 1)),
                  .integer(control ? 1 : 0), .text(context.triggerMessageID)]) { row in
            var item: [String: LocalAgentJSONValue] = [
                "task_ref": .string(Self.string(row, 0)),
                "status": .string(Self.optionalString(row, 1) ?? "submitted"),
                "finished": .bool(row.integer(2) != 0),
                "requested_at_unix_ms": .number(Double(row.integer(3))),
                "same_request": .bool(Self.string(row, 4) == context.triggerMessageID),
            ]
            let inSelection = row.integer(9) != 0
            if inSelection { item["remote_bound"] = .bool(row.integer(7) != 0) }
            else { item["control_only"] = .bool(true) }
            for (key, column) in [("title", Int32(5)), ("project", 6), ("remote_target", 8)] {
                if !inSelection && key == "remote_target" { continue }
                if let text = Self.optionalString(row, column), !VoicePrivacy.sensitive(text) {
                    item[key] = .string(text)
                }
            }
            return item
        }
        var result: [String: LocalAgentJSONValue] = ["tasks": .array(rows.prefix(limit).map(LocalAgentJSONValue.object))]
        if rows.count > limit { result["next_before_task_ref"] = rows[limit - 1]["task_ref"] }
        return result
    }
}
