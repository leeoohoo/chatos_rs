import ChatOSAgentRuntime
import ChatOSCore
import Foundation

struct AgentTaskCallIdentity: Sendable {
    let key: String
    let signature: String
    let previousSignature: String
    let titleIndependentSignature: String
    private let legacySignature: String

    func matches(_ value: String) -> Bool {
        value == signature || value == titleIndependentSignature || value == previousSignature || value == legacySignature
    }

    init(context: LocalAgentChatRunContext, project: ProjectAgentMessageProject?, call: AgentToolCall,
         arguments: [String: Any]) throws {
        key = Self.key(runID: context.runID, callID: call.id)
        let prefix = (project?.id ?? "") + "\n"
        legacySignature = NativePluginManifestLoader.sha256(prefix + call.arguments)
        var fields = arguments
        // The resolved project already identifies the slot. Array order has no effect on these decisions.
        if project != nil { fields.removeValue(forKey: "project_slot") }
        for key in ["capabilities", "keep_task_refs"] {
            if let values = fields[key] as? [String] { fields[key] = values.sorted() }
        }
        if let slots = fields["compose_read_slots"] as? [Int] { fields["compose_read_slots"] = slots.sorted() }
        if let pairs = fields["replaces"] as? [[String: Any]] {
            fields["replaces"] = pairs.sorted { ($0["task_ref"] as? String ?? "") < ($1["task_ref"] as? String ?? "") }
        }
        func digest(_ values: [String: Any]) throws -> String {
            let bytes = try JSONSerialization.data(withJSONObject: values, options: [.sortedKeys, .withoutEscapingSlashes])
            return NativePluginManifestLoader.sha256(prefix + String(decoding: bytes, as: UTF8.self))
        }
        previousSignature = try digest(fields)
        // The title labels an existing objective. Keep every execution, grant,
        // acceptance and replacement field in the identity of the work.
        fields.removeValue(forKey: "title")
        if let objective = fields["objective"] as? String {
            fields["objective"] = objective.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        titleIndependentSignature = try digest(fields)
        // Only collapse defaults that the executor actually grants. Keep project
        // writes, computer access, targets and acceptance requirements distinct.
        var capabilities = Set(fields["capabilities"] as? [String] ?? [])
        if project != nil {
            capabilities.insert("project_read")
            if fields["file_scope"] as? String == "project" { fields.removeValue(forKey: "file_scope") }
        }
        if context.messageTools.contains(.terminal) { capabilities.insert("terminal") }
        fields["capabilities"] = capabilities.sorted()
        if fields["reuse_remote_target"] as? Bool == false { fields.removeValue(forKey: "reuse_remote_target") }
        if fields["independent"] as? Bool == false { fields.removeValue(forKey: "independent") }
        for name in ["suggested_method", "environment", "remote_target"] {
            if let text = fields[name] as? String { fields[name] = text.trimmingCharacters(in: .whitespacesAndNewlines) }
        }
        if fields["suggested_method"] as? String == "" { fields.removeValue(forKey: "suggested_method") }
        if let criteria = fields["acceptance_criteria"] as? [String] {
            fields["acceptance_criteria"] = criteria.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        }
        if let peers = try LocalAgentTaskTools.composeProjects(arguments, context: context, project: project) {
            fields["compose_read_slots"] = peers.map(\.id).sorted()
        }
        signature = try digest(fields)
    }

    static func key(runID: String, callID: String) -> String {
        "agent-direct-graph-" + NativePluginManifestLoader.sha256(runID + "\n" + callID)
    }
}

extension PostgresAgentGroupChatStore {
    static let expiredTaskResult = DirectTaskDecisionError("原任务回执已失效，请结束本轮。")

    func taskCallRequest(owner: String, key: String) throws -> LocalAgentDirectTaskRequest? {
        let graphID = try query("""
            SELECT graph_id FROM local_agent_task_calls WHERE owner_user_id = ? AND call_key = ?
            """, [.text(owner), .text(key)]) { Self.string($0, 0) }.first
        // Existing dispatches predate the call index and used the call key as their graph ID.
        return try directTaskRequest(ownerUserID: owner, graphID: graphID ?? key)
    }

    /// Look up before planning a replacement, then recheck under the same delivery lock
    /// at insertion. The second check also covers two providers racing across IPC awaits.
    func resolveTaskCall(
        _ identity: AgentTaskCallIdentity, context: LocalAgentChatRunContext, project: ProjectAgentMessageProject?,
        inserting request: LocalAgentDirectTaskRequest? = nil
    ) throws -> LocalAgentDirectTaskRequest? {
        let owner = context.ownerUserID
        return try transaction {
            try checkReplyAuthority(owner: owner, delivery: context.deliveryID, requiresRunning: true)
            if let saved = try taskCallRequest(owner: owner, key: identity.key) {
                guard saved.source == context, saved.project == project,
                      identity.matches(saved.signature) else {
                    throw DirectTaskDecisionError("同一次工具调用不能更换任务或项目。")
                }
                return saved
            }
            let resultWake = try readDelivery(ownerUserID: owner, deliveryID: context.deliveryID)?.triggerKind == .directTaskResult
            let reportingID: String
            var parentWork: String?
            if resultWake {
                guard let parent = try currentTaskResult(context)?.request,
                      let messageID = try taskReportingID(owner: owner, graph: parent.graphID)
                else { throw Self.expiredTaskResult }
                reportingID = messageID
                parentWork = parent.work?.ref
            } else {
                reportingID = context.triggerMessageID
            }
            // Sibling results have different deliveries. Serialize admission on
            // their common instruction, including the recheck just before INSERT.
            if request != nil {
                guard try scalarInt64("""
                    SELECT 1 FROM project_agent_messages WHERE owner_user_id = ? AND room_id = ? AND id = ? FOR UPDATE
                    """, [.text(owner), .text(context.roomID), .text(reportingID)]) == 1 else {
                    throw AgentGroupChatError.conflict
                }
            }
            let graphID = try query("""
                SELECT c.graph_id FROM local_agent_task_calls c
                JOIN local_agent_direct_task_dispatches d ON d.owner_user_id = c.owner_user_id AND d.graph_id = c.graph_id
                WHERE c.owner_user_id = ?1 AND c.signature IN (?2, ?3, ?4)
                  AND d.request_json::json #>> '{source,roomID}' = ?5
                  AND d.request_json::json #>> '{source,agentID}' = ?6
                  AND (?9::text IS NULL OR d.work_ref IS NULL OR d.work_ref = ?9)
                  AND (c.delivery_id = ?7 OR COALESCE(d.continuation_message_id,
                       d.request_json::json #>> '{source,triggerMessageID}') = ?8)
                ORDER BY (c.delivery_id = ?7) DESC, c.graph_id LIMIT 1
                """, [.text(owner), .text(identity.signature), .text(identity.titleIndependentSignature),
                      .text(identity.previousSignature), .text(context.roomID), .text(context.agentID),
                      .text(context.deliveryID), .text(reportingID), .optionalText(parentWork)]) { Self.string($0, 0) }.first
            let saved: LocalAgentDirectTaskRequest
            if let graphID {
                guard let prior = try directTaskRequest(ownerUserID: owner, graphID: graphID),
                      prior.source.ownerUserID == owner, prior.source.agentID == context.agentID,
                      prior.source.roomID == context.roomID, prior.project?.id == project?.id,
                      identity.matches(prior.signature) else { throw AgentGroupChatError.conflict }
                // An earlier delivery owns its own dispatch and permissions.
                // Another delivery can only learn its reference, never resubmit it.
                if prior.source != context { return prior }
                saved = prior
            } else if let request {
                guard request.graphID == identity.key, request.source == context, request.project == project,
                      request.signature == identity.signature else { throw AgentGroupChatError.conflict }
                if resultWake {
                    guard let parent = try currentTaskResult(context)?.request else { throw Self.expiredTaskResult }
                    try saveDirectTaskRequest(request)
                    // A successful resumed step can dispatch the next part. Inherit
                    // only the reporting group, never its permissions or instructions.
                    try execute("""
                        UPDATE local_agent_direct_task_dispatches child
                           SET continuation_message_id = parent.continuation_message_id
                          FROM local_agent_direct_task_dispatches parent
                         WHERE child.owner_user_id = ? AND child.graph_id = ?
                           AND parent.owner_user_id = child.owner_user_id AND parent.graph_id = ?
                           AND parent.continuation_message_id IS NOT NULL
                           AND child.continuation_message_id IS NULL
                        """, [.text(owner), .text(request.graphID), .text(parent.graphID)])
                } else {
                    try saveDirectTaskRequest(request)
                }
                saved = request
            } else { return nil }
            try execute("""
                INSERT INTO local_agent_task_calls(owner_user_id, call_key, delivery_id, signature, graph_id)
                VALUES (?, ?, ?, ?, ?)
                """, [.text(owner), .text(identity.key), .text(context.deliveryID), .text(identity.signature), .text(saved.graphID)])
            return saved
        }
    }
}

extension NativeLocalAgentDirectProjectTasks {
    /// The Host may have advanced before the cancellation reaches the chat store.
    /// Check both records even when replaying an unpublished intent after restart.
    func verifyTaskResult(
        _ source: LocalAgentChatRunContext, store: PostgresAgentGroupChatStore, forDispatch: Bool = false
    ) async throws {
        let expired = PostgresAgentGroupChatStore.expiredTaskResult
        guard let (parent, version, notice) = try await store.currentTaskResult(source) else { throw expired }
        do {
            let task = try await ensureGraph(parent, createIfMissing: false).tasks[0]
            guard task.version == version, task.status == notice.kind.rawValue, task.activeRunID == nil,
                  task.replacementTaskIDs?.isEmpty != false, try await store.currentTaskResult(source) != nil else { throw expired }
        } catch NativeLocalAgentHostError.hostError("not_found", _, _) {
            throw expired
        }
        // Also check a saved dispatch intent when it is resumed after a restart.
        // A blocked result must not create a new graph in place of a retry.
        if forDispatch && notice.kind != .succeeded {
            throw DirectTaskDecisionError("请用 agent_project_get_task 核实原任务。只有 retryable 和 requires_replan 同为 true 且有新方案时才能在原任务续办。不要另建副本。")
        }
    }
}
