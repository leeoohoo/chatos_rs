import ChatOSCore
import Foundation

extension LocalAgentChatRunContext {
    /// Order defines project_slot in a single message, but does not change the
    /// set of projects whose receipts can be reported together across messages.
    func hasSameReportingScope(as other: [ProjectAgentMessageProject]?) -> Bool {
        guard let selectedProjects, let other else { return false }
        return selectedProjects.map(\.id).sorted() == other.map(\.id).sorted()
    }
}

/// A message is never reconstructed from an agent's objective, retry or tool arguments.
struct TaskMessageSource: Codable, Sendable, Equatable {
    let senderKind: ProjectAgentMessageSenderKind
    let content: String

    enum CodingKeys: String, CodingKey {
        case senderKind = "sender_kind"
        case content
    }

    init?(_ message: ProjectAgentMessage, context: LocalAgentChatRunContext) {
        guard message.ownerUserID == context.ownerUserID, message.roomID == context.roomID,
              message.id == context.triggerMessageID, message.selectedProjects == context.selectedProjects,
              message.causationID?.hasPrefix("voice-task-") != true, DirectTaskNotice(message) == nil,
              message.content.utf8.count <= 8000 else { return nil }
        self.init(sender: message.senderKind, id: message.senderID, text: message.content, context: context)
    }

    fileprivate init?(sender: ProjectAgentMessageSenderKind, id: String, text: String,
                      context: LocalAgentChatRunContext, previewLimit: Int? = nil) {
        guard (sender == .human && id == context.ownerUserID) || (sender == .agent && context.isGroupChat),
              !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !text.contains("\0"), !VoicePrivacy.sensitive(text) else { return nil }
        senderKind = sender
        content = previewLimit.map { DirectTaskInboxItem.preview(text, limit: $0) } ?? text
    }
}

/// A snapshot of the last published facts, separate from the person's messages
/// and from long-term Memory. A fresh inbox read can observe a later attempt.
struct DirectTaskInboxItem: Codable, Sendable {
    let taskRef: String
    let status: String
    let blockerHandling: String?
    let finished: Bool
    // Internal join keys only, deliberately absent from CodingKeys.
    var reportingMessageID: String?
    var receiptID: String?
    var completeSuccessReceipt: Bool = false
    var sameRequest: Bool?
    var otherPending: Int?
    var otherUnresolved: Int?
    var unresolvedTaskRefs: [String]?
    var previousAgentReport: AgentRequestReport?
    var workRef: String?
    var workContext: LocalAgentJSONValue?
    var terminalDirectory: String?
    var suggestedMethod: String?
    var assignmentOrigin: String?
    var sourceMessage: TaskMessageSource?
    var sourceMessageTruncated: Bool?
    var statusScope: String?
    var taskVersion: UInt64?
    var detailTruncated: Bool?
    var objective: String?
    var latestInstruction: String?
    var continuationRequest: String?
    var acceptanceCriteria: [String]?
    var environment: String?
    var remoteTarget: String?
    let updatedAtUnixMs: Int64
    let project: String?
    let title: String?
    let detail: String?

    enum CodingKeys: String, CodingKey {
        case taskRef = "task_ref"
        case blockerHandling = "blocker_handling"
        case sameRequest = "same_request"
        case otherPending = "other_pending"
        case otherUnresolved = "other_unresolved"
        case unresolvedTaskRefs = "unresolved_task_refs"
        case previousAgentReport = "previous_agent_report"
        case workRef = "work_ref"
        case workContext = "agent_work"
        case terminalDirectory = "terminal_directory"
        case suggestedMethod = "suggested_method"
        case assignmentOrigin = "assignment_origin"
        case sourceMessage = "source_message"
        case sourceMessageTruncated = "source_message_truncated"
        case statusScope = "status_scope"
        case taskVersion = "version"
        case detailTruncated = "detail_truncated"
        case objective, environment
        case latestInstruction = "latest_instruction"
        case continuationRequest = "continuation_request"
        case acceptanceCriteria = "acceptance_criteria"
        case remoteTarget = "remote_target"
        case status, finished, project, title, detail
        case updatedAtUnixMs = "updated_at_unix_ms"
    }

    init(_ notice: DirectTaskNotice, publishedStatus: String? = nil, detailLimit: Int = 750) {
        taskRef = notice.graphID
        statusScope = "task_execution"
        receiptID = notice.id
        // The Host can accept a retry before the next progress message exists.
        // Never present a superseded blocker or question as current in that gap.
        let current = publishedStatus == "retry_scheduled" ? "ready" : publishedStatus
        let resumed = notice.kind.isFinal && AgentTaskState.active(current)
        status = resumed ? (current ?? "ready") : (notice.stateHint == .retrying ? "ready" : notice.kind.rawValue)
        // Guidance for delivery only. The current Host report owns the evidence and question.
        blockerHandling = switch (notice.kind, notice.stateHint) {
        case _ where resumed: nil
        case (.blocked, .userInput): "verify_user_action"
        case (.blocked, .review): "needs_review"
        case (.blocked, _): "check_recovery"
        default: nil
        }
        finished = notice.kind.isFinal && !resumed
        updatedAtUnixMs = notice.createdAtUnixMs
        project = notice.project?.name
        title = VoicePrivacy.sensitive(notice.title) ? nil : String(notice.title.prefix(160))
        detail = resumed || notice.text.isEmpty || VoicePrivacy.sensitive(notice.text) ? nil : Self.preview(notice.text, limit: detailLimit)
        if detail != nil { detailTruncated = detail != notice.text }
        completeSuccessReceipt = finished && notice.kind == .succeeded && title == notice.title
            && detail == notice.text && !notice.text.isEmpty
    }

    mutating func bind(_ request: LocalAgentDirectTaskRequest, change: String?) {
        func excerpt(_ value: String?, limit: Int) -> String? {
            guard let value, !VoicePrivacy.sensitive(value) else { return nil }
            return Self.preview(value, limit: limit)
        }
        assignmentOrigin = "agent"
        workRef = request.work?.ref
        terminalDirectory = request.terminalDirectory
        if case let .string(method)? = request.input?["agent_suggested_method"] {
            suggestedMethod = excerpt(method, limit: 600)
        }
        if case let .string(goal)? = request.input?["objective"] { objective = excerpt(goal, limit: 480) }
        latestInstruction = excerpt(change, limit: 600)
        environment = excerpt(request.environment, limit: 240)
        if request.remoteTarget != nil { remoteTarget = excerpt(request.remoteLabel, limit: 256) }
        if case let .array(values)? = request.input?["acceptance_criteria"] {
            acceptanceCriteria = values.prefix(12).compactMap {
                if case let .string(text) = $0 { return excerpt(text, limit: 160) }
                return nil
            }
        }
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
    func latestTaskReceiptOrder(_ context: LocalAgentChatRunContext) throws -> Int64 {
        try scalarInt64("""
            SELECT COALESCE(MAX(insertion_order), 0) FROM project_agent_messages
            WHERE owner_user_id = ? AND room_id = ? AND sender_id = ? AND sender_kind = 'agent'
              AND voice_call_id IS NULL AND causation_id LIKE 'agent-direct-graph-%'
            """, [.text(context.ownerUserID), .text(context.roomID), .text(context.agentID)])
    }

    func directTaskInbox(_ context: LocalAgentChatRunContext, result: DirectTaskInboxItem? = nil,
                         afterOrder: Int64? = nil) throws -> [DirectTaskInboxItem]? {
        guard let selected = context.selectedProjects, context.lane == .manager else { return nil }
        _ = try taskAgentProfile(context)
        // A graph can publish many updates, including retries after a blocked
        // result. Match the app-owned dispatch, then pick only its newest receipt.
        // A result wake has its own task_result. Do not spend a recent_tasks
        // slot on that exact receipt, or hide other work behind finished tasks.
        // An accepted retry can reuse the same receipt until its first update.
        let rows = try query("""
            WITH latest AS (
              SELECT DISTINCT ON (d.graph_id) m.id, m.insertion_order, d.graph_id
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
                AND m.insertion_order > ?6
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
                   m.project_selection_json, CASE WHEN ?6 < 0 THEN d.request_json END, d.continuation_message_id,
                   CASE WHEN ?6 < 0 THEN d.continuation_note END, d.published_status,
                   original.sender_kind, original.sender_id, original.content, d.work_ref, d.published_task_version
            FROM latest JOIN project_agent_messages m ON m.owner_user_id = ?1 AND m.id = latest.id
            JOIN local_agent_direct_task_dispatches d ON d.owner_user_id = ?1 AND d.graph_id = latest.graph_id
            LEFT JOIN project_agent_messages original ON ?6 < 0 AND original.owner_user_id = ?1
              AND original.room_id = ?2 AND original.id = m.reply_to_message_id
              AND original.voice_call_id IS NULL AND original.voice_task_reference IS NULL
              AND COALESCE(original.causation_id, '') NOT LIKE 'voice-task-%'
              AND COALESCE(original.causation_id, '') NOT LIKE 'agent-direct-graph-%'
              AND original.project_selection_json::jsonb = d.request_json::jsonb #> '{source,selectedProjects}'
            WHERE d.finished = 0 OR m.id IS DISTINCT FROM ?5::text
            ORDER BY CASE WHEN ?6 >= 0 AND d.finished = 1 THEN 0
                          WHEN ?5::text IS NOT NULL AND d.finished = 0 THEN 0 ELSE 1 END,
                     CASE WHEN ?6 >= 0 THEN latest.insertion_order ELSE m.created_at_unix_ms END DESC,
                     latest.insertion_order DESC LIMIT ?7
            """, [.text(context.ownerUserID), .text(context.roomID), .text(context.agentID),
                  .text(try encodeStrings(selected.map(\.id))), .optionalText(result?.receiptID),
                  .integer(afterOrder ?? -1), .integer(afterOrder == nil ? 3 : 8)]) { row -> DirectTaskInboxItem? in
            guard let notice = DirectTaskNotice(try readMessageBase(row)) else { return nil }
            var item = DirectTaskInboxItem(notice, publishedStatus: Self.optionalString(row, 16))
            item.sameRequest = (Self.optionalString(row, 14) ?? notice.sourceID)
                == (result?.reportingMessageID ?? context.triggerMessageID)
            item.workRef = Self.optionalString(row, 20)
            item.taskVersion = row.text(21).flatMap(UInt64.init)
            if let current = result?.workRef, let work = item.workRef { item.sameRequest = work == current }
            // A live update only carries the receipt. The inbox already owns
            // the objective, instructions and project context.
            if afterOrder == nil,
               let request = try? JSONDecoder().decode(LocalAgentDirectTaskRequest.self, from: Data(Self.string(row, 13).utf8)),
               request.graphID == notice.graphID, request.source.hasSameReportingScope(as: selected) {
                item.bind(request, change: Self.optionalString(row, 15))
                if request.source.triggerMessageID != context.triggerMessageID,
                   let sender = Self.optionalString(row, 17).flatMap(ProjectAgentMessageSenderKind.init(rawValue:)),
                   let text = Self.optionalString(row, 19),
                   let original = TaskMessageSource(sender: sender, id: Self.string(row, 18), text: text,
                                                    context: context, previewLimit: 800) {
                    item.sourceMessage = original
                    item.sourceMessageTruncated = original.content != text
                }
                item.reportingMessageID = Self.optionalString(row, 14) ?? notice.sourceID
            }
            return item
        }
        var items = rows.compactMap { $0 }
        // At most three distinct requests. Never read a report for a live progress poll.
        var reportIDs = Set(items.compactMap(\.reportingMessageID))
        // The primary task_result already carries this assessment once for
        // the request. Do not repeat it on every sibling in recent_tasks.
        if let result { reportIDs.remove(result.reportingMessageID ?? context.triggerMessageID) }
        let reports = try previousRequestReports(context, messageIDs: reportIDs)
        for i in items.indices {
            if let id = items[i].reportingMessageID, reportIDs.remove(id) != nil {
                items[i].previousAgentReport = reports[id]
            }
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
    func taskReportingID(owner: String, graph: String,
                         resolving resume: (LocalAgentDirectTaskRequest, LocalAgentTaskRecord)? = nil) throws -> String? {
        let row = try query("""
            SELECT COALESCE(continuation_message_id, request_json::json #>> '{source,triggerMessageID}'),
                   pending_resume IS NOT NULL
            FROM local_agent_direct_task_dispatches WHERE owner_user_id = ? AND graph_id = ?
            """, [.text(owner), .text(graph)]) { (message: Self.string($0, 0), pending: $0.integer(1) != 0) }.first
        // Ordinary progress lookups remain read-only. Lock the dispatch only
        // when the Host may hold an acknowledgement the chat store missed.
        if row?.pending == true, let (request, task) = resume {
            try reconcileResume(request, task: task)
            return try taskReportingID(owner: owner, graph: graph)
        }
        return row?.message
    }

    func directTaskPage(_ context: LocalAgentChatRunContext, before: String?,
                        limit: Int = 12) throws -> [String: LocalAgentJSONValue] {
        guard let selected = context.selectedProjects, context.lane == .manager, (1...50).contains(limit)
        else { throw AgentGroupChatError.permissionDenied }
        _ = try taskAgentProfile(context)
        // Result wakes and voice calls never confer control over earlier text tasks.
        let control = try isDirectControlTurn(context) && canManageAgentTasks(context)
        let wake = try control ? nil : directTaskResult(context)
        let reportingID = wake?.reportingMessageID ?? context.triggerMessageID
        let rows: [[String: LocalAgentJSONValue]] = try query("""
            WITH candidates AS (
              SELECT d.graph_id, d.published_status, d.finished, m.insertion_order, m.created_at_unix_ms,
                     COALESCE(d.continuation_message_id, m.id) AS reporting_id, d.work_ref, d.published_task_version,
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
            SELECT graph_id, published_status, finished, created_at_unix_ms, reporting_id, title, project,
                   remote_bound, remote_label, selected, work_ref, published_task_version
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
                "same_request": .bool(Self.string(row, 4) == reportingID),
            ]
            let inSelection = row.integer(9) != 0
            if inSelection {
                item["remote_bound"] = .bool(row.integer(7) != 0)
                if let work = Self.optionalString(row, 10) {
                    item["work_ref"] = .string(work)
                    if let current = wake?.workRef { item["same_request"] = .bool(current == work) }
                }
                if let version = row.text(11).flatMap(UInt64.init) { item["version"] = .number(Double(version)) }
            }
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
