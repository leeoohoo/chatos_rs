import ChatOSCore
import Foundation

/// A work reference carries no authority. The immutable source stays in the chat store.
struct AgentWorkBinding: Codable, Equatable, Sendable {
    let ref: String
    let original: String

    init(_ context: LocalAgentChatRunContext, separate: String? = nil) {
        original = context.triggerMessageID
        let keys = [context.ownerUserID, context.roomID, context.agentID, original, separate ?? ""]
        ref = NativePluginManifestLoader.sha256(keys.map { "\($0.utf8.count):\($0)" }.joined())
    }
}

extension LocalAgentDirectTaskRequest {
    /// A message narrowed to the actual task project can reach that step.
    /// This never grants read access to the rest of the original selection.
    func acceptsWorkMessage(_ selected: [ProjectAgentMessageProject]?) -> Bool {
        if source.hasSameReportingScope(as: selected) { return true }
        guard let project, let selected, selected.count == 1 else { return false }
        return selected.first?.id == project.id
    }
}

extension PostgresAgentGroupChatStore {
    func linkWorkMessage(owner: String, graph: String, message: String) throws {
        try execute("""
            INSERT INTO local_agent_work_messages(owner_user_id,graph_id,message_id)
            SELECT owner_user_id,graph_id,? FROM local_agent_direct_task_dispatches
            WHERE owner_user_id=? AND graph_id=? AND work_ref IS NOT NULL
            ON CONFLICT DO NOTHING
            """, [.text(message), .text(owner), .text(graph)])
    }

    func resolveWork(_ context: LocalAgentChatRunContext, delivery: ProjectAgentDelivery,
                     trigger: ProjectAgentMessage, previous: String?, separate: String?,
                     predecessor: LocalAgentDirectTaskRequest?) throws -> AgentWorkBinding {
        let invalid = DirectTaskDecisionError("接续对象与当前会话、Agent 或项目范围不匹配。")
        let result = delivery.triggerKind == .directTaskResult
        let parent = result ? try currentTaskResult(context)?.request : predecessor
        if result && parent == nil { throw Self.expiredTaskResult }
        if separate != nil {
            guard previous == nil, parent == nil else { throw invalid }
            return AgentWorkBinding(context, separate: separate)
        }
        var ref = parent?.graphID
        if let previous {
            guard ref == nil || ref == previous else { throw invalid }
            ref = previous
        } else if ref == nil, let reply = trigger.replyToMessageID,
                  let quoted = try readMessage(ownerUserID: context.ownerUserID, messageID: reply),
                  quoted.roomID == context.roomID, quoted.senderID == context.agentID,
                  let notice = DirectTaskNotice(quoted) {
            ref = notice.graphID
        }
        if ref == nil {
            // The same turn can resume a build and start a related preflight.
            // Never guess between several work items or merge by time/title.
            let linked = try query("""
                SELECT min(d.graph_id) FROM local_agent_work_messages l
                JOIN local_agent_direct_task_dispatches d USING(owner_user_id,graph_id)
                WHERE l.owner_user_id=? AND l.message_id=? AND d.work_ref IS NOT NULL
                  AND d.request_json::json #>> '{source,roomID}'=? AND d.request_json::json #>> '{source,agentID}'=?
                GROUP BY d.work_ref LIMIT 2
                """, [.text(context.ownerUserID), .text(trigger.id), .text(context.roomID), .text(context.agentID)]) {
                Self.string($0, 0)
            }
            if linked.count == 1 { ref = linked.first }
        }
        guard let ref else { return AgentWorkBinding(context) }
        guard let earlier = try directTaskRequest(ownerUserID: context.ownerUserID, graphID: ref),
              earlier.source.ownerUserID == context.ownerUserID, earlier.source.roomID == context.roomID,
              earlier.source.agentID == context.agentID, earlier.graphID == ref,
              try directTaskWasPublished(owner: context.ownerUserID, graphID: ref),
              earlier.acceptsWorkMessage(context.selectedProjects),
              try activeDirectTaskProfile(earlier) != nil else {
            if previous != nil || result { throw invalid }
            return AgentWorkBinding(context)
        }
        return earlier.work ?? AgentWorkBinding(earlier.source)
    }

    /// Rebuild from current source records on both paths. No previous prompt, tool
    /// arguments, private notes, permissions or recursively nested snapshots.
    func workContext(_ work: AgentWorkBinding, context: LocalAgentChatRunContext,
                     project: ProjectAgentMessageProject?, remote: DirectTaskRemoteTarget?,
                     excluding resultKey: String? = nil, includeTrigger: Bool = true) throws -> LocalAgentJSONValue {
        let owner = context.ownerUserID
        guard context.lane == .manager, let selected = context.selectedProjects,
              project.map({ selected.contains($0) }) ?? selected.isEmpty else {
            throw AgentGroupChatError.permissionDenied
        }
        _ = try taskAgentProfile(context)
        let scope: [Value] = [.text(owner), .text(work.ref), .text(context.roomID), .text(context.agentID)]
        var snapshot: [String: LocalAgentJSONValue] = [
            "origin": .string("agent_work"), "work_ref": .string(work.ref)
        ]
        let sources = try query("""
            WITH graphs AS (
              SELECT graph_id, request_json::json #>> '{source,triggerMessageID}' AS trigger_id
              FROM local_agent_direct_task_dispatches
              WHERE owner_user_id=?1 AND work_ref=?2
                AND request_json::json #>> '{source,roomID}'=?3 AND request_json::json #>> '{source,agentID}'=?4
            ), ids AS (
              SELECT trigger_id AS id FROM graphs
              UNION SELECT message_id FROM local_agent_work_messages JOIN graphs USING(graph_id) WHERE owner_user_id=?1
              UNION SELECT ?5::text UNION SELECT ?6::text
            )
            SELECT m.id,m.sender_kind,m.sender_id,m.content,m.project_selection_json,m.insertion_order,
                   m.id IN (SELECT id FROM ids)
            FROM project_agent_messages m
            WHERE m.owner_user_id=?1 AND m.room_id=?3 AND m.voice_call_id IS NULL
              AND COALESCE(m.causation_id,'') NOT LIKE 'agent-direct-graph-%'
              AND COALESCE(m.causation_id,'') NOT LIKE 'voice-task-%'
              AND (m.id IN (SELECT id FROM ids) OR (m.sender_kind='agent' AND m.sender_id=?4
                   AND m.reply_to_message_id IN (SELECT id FROM ids)
                   AND NOT EXISTS (
                     SELECT 1 FROM local_agent_group_chat_runs r
                     JOIN project_agent_deliveries w ON w.owner_user_id=r.owner_user_id AND w.id=r.delivery_id
                     WHERE r.owner_user_id=m.owner_user_id AND r.id=m.source_run_id
                       AND w.trigger_kind='direct_task_result'
                       AND split_part(w.deduplication_key,':',2) NOT IN (SELECT graph_id FROM graphs)
                   )))
            ORDER BY m.insertion_order
            """, scope + [.text(work.original), .text(includeTrigger ? context.triggerMessageID : work.original)]) { row -> (String, Int64, Bool, LocalAgentJSONValue)? in
            guard let raw = row.text(4),
                  let projects = try? JSONDecoder().decode([ProjectAgentMessageProject].self, from: Data(raw.utf8)),
                  context.hasSameReportingScope(as: projects) ||
                    (projects.count == 1 && projects.first?.id == project?.id) else { return nil }
            let id = Self.string(row, 0), sender = Self.string(row, 1), actor = Self.string(row, 2)
            let source = row.integer(6) == 1
            guard (sender == "human" && actor == owner) || (sender == "agent" && (actor == context.agentID || context.isGroupChat)),
                  !VoicePrivacy.sensitive(Self.string(row, 3)) else { return nil }
            let item: LocalAgentJSONValue = .object([
                "order": .number(Double(row.integer(5))),
                "sender_kind": .string(sender), "own_reply": .bool(!source),
                "content": .string(DirectTaskInboxItem.preview(Self.string(row, 3), limit: id == work.original ? 1800 : 600))
            ])
            return (id, row.integer(5), source, item)
        }.compactMap { $0 }
        let changes = sources.filter { $0.2 }
        snapshot["revision"] = .number(Double(changes.last?.1 ?? 0))
        if work.original != context.triggerMessageID, let original = changes.first(where: { $0.0 == work.original }) {
            snapshot["original_message"] = original.3
        }
        let updates = changes.filter { $0.0 != work.original && $0.0 != context.triggerMessageID }
        if !updates.isEmpty {
            let relevant = updates.count > 12 ? Array(updates.prefix(2) + updates.suffix(10)) : updates
            snapshot["follow_ups"] = .array(relevant.map { $0.3 })
            if updates.count > 12 { snapshot["omitted_follow_ups"] = .number(Double(updates.count - 12)) }
        }
        let replies = sources.filter { !$0.2 }
        if !replies.isEmpty {
            let relevant = replies.count > 3 ? Array(replies.prefix(1) + replies.suffix(2)) : replies
            snapshot["my_replies"] = .array(relevant.map { $0.3 })
        }
        let target = scope + [.optionalText(project?.id), .optionalText(remote?.id),
                              .optionalText(remote.map { String($0.version) })]
        // Let the Agent coordinate across selected targets without promoting another
        // environment's result or exposing its command, server label or outputs.
        let related = try query("""
            SELECT d.graph_id, d.published_status, d.request_json::json #>> '{project,id}',
                   d.request_json::json #>> '{remoteTarget,id}' IS NOT NULL
            FROM local_agent_direct_task_dispatches d
            WHERE d.owner_user_id=?1 AND d.work_ref=?2
              AND d.request_json::json #>> '{source,roomID}'=?3 AND d.request_json::json #>> '{source,agentID}'=?4
              AND (CASE WHEN json_array_length(?8::json)=0 THEN d.request_json::json #>> '{project,id}' IS NULL
                    ELSE d.request_json::json #>> '{project,id}' IN (SELECT json_array_elements_text(?8::json)) END)
              AND ((d.request_json::json #>> '{project,id}') IS DISTINCT FROM ?5::text
                OR (d.request_json::json #>> '{remoteTarget,id}') IS DISTINCT FROM ?6::text
                OR (d.request_json::json #>> '{remoteTarget,version}') IS DISTINCT FROM ?7::text)
            ORDER BY d.finished,d.graph_id LIMIT 10
            """, target + [.text(try encodeStrings(selected.map(\.id)))]) { row -> LocalAgentJSONValue in
            var entry: [String: LocalAgentJSONValue] = [
                "task_ref": .string(Self.string(row, 0)), "remote_bound": .bool(row.integer(3) == 1),
                "status": .string(Self.optionalString(row, 1) ?? "submitted")
            ]
            if let id = row.text(2), let slot = context.projectSlot(id) { entry["project_slot"] = .number(Double(slot)) }
            return .object(entry)
        }
        if !related.isEmpty { snapshot["other_targets"] = .array(related) }
        // A fresh message resuming older work has no automatic task_handoff.
        // Read the Agent's own last assessment of this target, never another
        // branch's report merely because the original message was shared.
        if (resultKey == nil || !includeTrigger), work.original != context.triggerMessageID,
           let row = try query("""
            SELECT w.request_report_json,w.completed_at_unix_ms,m.project_selection_json,origin.project_selection_json
            FROM project_agent_deliveries w
            JOIN local_agent_direct_task_dispatches d ON d.owner_user_id=w.owner_user_id
              AND d.graph_id=split_part(w.deduplication_key,':',2) AND d.work_ref=?2
            JOIN project_agent_messages m ON m.owner_user_id=w.owner_user_id AND m.room_id=w.room_id
              AND m.id=w.request_report_message_id
            JOIN project_agent_messages origin ON origin.owner_user_id=w.owner_user_id AND origin.room_id=w.room_id
              AND origin.id=w.message_id
            WHERE w.owner_user_id=?1 AND w.room_id=?3 AND w.target_agent_id=?4
              AND w.status='completed' AND w.trigger_kind='direct_task_result' AND w.request_report_json IS NOT NULL
              AND (d.request_json::json #>> '{project,id}') IS NOT DISTINCT FROM ?5::text
              AND (d.request_json::json #>> '{remoteTarget,id}') IS NOT DISTINCT FROM ?6::text
              AND (d.request_json::json #>> '{remoteTarget,version}') IS NOT DISTINCT FROM ?7::text
            ORDER BY w.completed_at_unix_ms DESC,w.id DESC LIMIT 1
            """, target, row: { (Self.string($0, 0), $0.integer(1), Self.string($0, 2), Self.string($0, 3)) }).first,
           let selection = try? JSONDecoder().decode([ProjectAgentMessageProject].self, from: Data(row.2.utf8)),
           let origin = try? JSONDecoder().decode([ProjectAgentMessageProject].self, from: Data(row.3.utf8)),
           context.hasSameReportingScope(as: origin),
           context.hasSameReportingScope(as: selection),
           let report = try? JSONDecoder().decode(AgentRequestReport.self, from: Data(row.0.utf8)) {
            snapshot["last_assessment"] = .object([
                "at_unix_ms": .number(Double(row.1)),
                "report": try JSONDecoder().decode(LocalAgentJSONValue.self, from: JSONEncoder().encode(report))
            ])
        }
        // Progress belongs to one attempt. An accepted retry may have no new receipt yet.
        let active = try query("""
            SELECT d.graph_id,d.published_status,d.published_task_version,d.request_json::json #>> '{command,tasks,0,title}',
                   m.content,m.created_at_unix_ms,count(*) OVER ()
            FROM local_agent_direct_task_dispatches d
            LEFT JOIN project_agent_messages m ON m.owner_user_id=d.owner_user_id AND m.room_id=?3
              AND m.sender_kind='agent' AND m.sender_id=?4 AND m.voice_call_id IS NULL
              AND m.id=d.last_progress_id AND d.last_progress_version=d.published_task_version
              AND m.causation_id LIKE d.graph_id || '-progress-%'
              AND m.source_run_id=d.request_json::json #>> '{source,runID}'
              AND m.reply_to_message_id=d.request_json::json #>> '{source,triggerMessageID}'
            WHERE d.owner_user_id=?1 AND d.work_ref=?2 AND d.finished=0
              AND d.request_json::json #>> '{source,roomID}'=?3 AND d.request_json::json #>> '{source,agentID}'=?4
              AND (d.request_json::json #>> '{project,id}') IS NOT DISTINCT FROM ?5::text
              AND (d.request_json::json #>> '{remoteTarget,id}') IS NOT DISTINCT FROM ?6::text
              AND (d.request_json::json #>> '{remoteTarget,version}') IS NOT DISTINCT FROM ?7::text
              AND (?8::text IS NULL OR d.graph_id <> split_part(?8,':',2))
            ORDER BY m.insertion_order DESC NULLS LAST,d.graph_id LIMIT 10
            """, target + [.optionalText(resultKey)]) { row -> (Int64, LocalAgentJSONValue) in
            var fields: [String: LocalAgentJSONValue] = [
                "task_ref": .string(Self.string(row, 0)), "status": .string(Self.optionalString(row, 1) ?? "submitted")
            ]
            if let version = row.text(2).flatMap(UInt64.init) { fields["version"] = .number(Double(version)) }
            if let title = row.text(3), !VoicePrivacy.sensitive(title) { fields["title"] = .string(String(title.prefix(160))) }
            if let text = row.text(4), !VoicePrivacy.sensitive(text) {
                fields["progress"] = .string(DirectTaskInboxItem.preview(text, limit: 360))
                fields["at_unix_ms"] = .number(Double(row.integer(5)))
            }
            return (row.integer(6), .object(fields))
        }
        if let first = active.first {
            snapshot["active_steps"] = .array(active.map { $0.1 })
            if first.0 > active.count { snapshot["omitted_active_steps"] = .number(Double(first.0) - Double(active.count)) }
        }
        let prior = try query("""
            SELECT m.owner_user_id,m.id,m.room_id,m.sender_kind,m.sender_id,m.content,m.reply_to_message_id,
                   m.source_run_id,m.causation_id,m.root_message_id,m.hop_count,m.created_at_unix_ms,m.project_selection_json,
                   d.published_status,d.published_task_version,d.graph_id
            FROM local_agent_direct_task_dispatches d
            JOIN project_agent_messages m ON m.owner_user_id=d.owner_user_id AND m.room_id=?3
              AND m.sender_kind='agent' AND m.sender_id=?4 AND m.voice_call_id IS NULL
              AND m.causation_id=d.graph_id || '-' || d.published_status || '-v' || d.published_task_version
              AND m.source_run_id=d.request_json::json #>> '{source,runID}'
              AND m.reply_to_message_id=d.request_json::json #>> '{source,triggerMessageID}'
            WHERE d.owner_user_id=?1 AND d.work_ref=?2 AND d.finished=1
              AND d.request_json::json #>> '{source,roomID}'=?3 AND d.request_json::json #>> '{source,agentID}'=?4
              AND (d.request_json::json #>> '{project,id}') IS NOT DISTINCT FROM ?5::text
              AND (d.request_json::json #>> '{remoteTarget,id}') IS NOT DISTINCT FROM ?6::text
              AND (d.request_json::json #>> '{remoteTarget,version}') IS NOT DISTINCT FROM ?7::text
            ORDER BY m.insertion_order DESC
            """, target) {
            row -> LocalAgentJSONValue? in
            guard let notice = DirectTaskNotice(try readMessageBase(row)), notice.graphID == row.text(15),
                  notice.project?.id == project?.id, notice.kind.isFinal,
                  resultKey != "direct-task-result:\(notice.graphID):\(row.integer(14))" else { return nil }
            let item = DirectTaskInboxItem(notice, detailLimit: 480)
            var fields: [String: LocalAgentJSONValue] = [
                "task_ref": .string(item.taskRef), "status": .string(item.status),
                "version": .number(Double(row.integer(14))), "at_unix_ms": .number(Double(item.updatedAtUnixMs))
            ]
            if let title = item.title { fields["title"] = .string(title) }
            if let detail = item.detail { fields["result"] = .string(detail) }
            if item.detailTruncated == true { fields["truncated"] = .bool(true) }
            return .object(fields)
        }.compactMap { $0 }.reversed()
        if prior.count > 10 {
            snapshot["steps"] = .array(Array(prior.prefix(2)) + prior.suffix(8))
            snapshot["omitted_steps"] = .number(Double(prior.count - 10))
        } else if !prior.isEmpty { snapshot["steps"] = .array(Array(prior)) }
        return .object(snapshot)
    }
}
