import ChatOSCore
import Foundation

/// A snapshot of the last published facts, separate from the person's messages
/// and from long-term Memory. A fresh inbox read can observe a later attempt.
struct DirectTaskInboxItem: Codable, Sendable {
    let taskRef: String
    let status: String
    let finished: Bool
    let updatedAtUnixMs: Int64
    let project: String?
    let title: String?
    let detail: String?

    enum CodingKeys: String, CodingKey {
        case taskRef = "task_ref"
        case status, finished, project, title, detail
        case updatedAtUnixMs = "updated_at_unix_ms"
    }

    init(_ notice: DirectTaskNotice) {
        taskRef = notice.graphID
        status = notice.kind.rawValue
        finished = notice.kind.isFinal
        updatedAtUnixMs = notice.createdAtUnixMs
        project = notice.project?.name
        title = VoicePrivacy.sensitive(notice.title) ? nil : String(notice.title.prefix(160))
        detail = notice.text.isEmpty || VoicePrivacy.sensitive(notice.text) ? nil : String(notice.text.prefix(750))
    }
}

extension PostgresAgentGroupChatStore {
    func directTaskInbox(_ context: LocalAgentChatRunContext) throws -> [DirectTaskInboxItem]? {
        guard let selected = context.selectedProjects, context.lane == .manager else { return nil }
        _ = try activeDirectProfile(owner: context.ownerUserID, room: context.roomID, agent: context.agentID)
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
              ORDER BY d.graph_id, m.insertion_order DESC
            )
            SELECT m.owner_user_id, m.id, m.room_id, m.sender_kind, m.sender_id, m.content, m.reply_to_message_id,
                   m.source_run_id, m.causation_id, m.root_message_id, m.hop_count, m.created_at_unix_ms,
                   m.project_selection_json
            FROM latest JOIN project_agent_messages m ON m.owner_user_id = ?1 AND m.id = latest.id
            ORDER BY m.created_at_unix_ms DESC, latest.insertion_order DESC LIMIT 3
            """, [.text(context.ownerUserID), .text(context.roomID), .text(context.agentID),
                  .text(try encodeStrings(selected.map(\.id)))], row: readMessageBase)
        let items = rows.compactMap(DirectTaskNotice.init).map(DirectTaskInboxItem.init)
        return items.isEmpty ? nil : items
    }
}
