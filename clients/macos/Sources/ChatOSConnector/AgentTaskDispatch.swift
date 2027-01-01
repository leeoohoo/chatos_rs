import ChatOSAgentRuntime
import ChatOSCore
import Foundation

struct AgentTaskCallIdentity: Sendable {
    let key: String
    let signature: String
    let legacySignature: String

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
        let bytes = try JSONSerialization.data(withJSONObject: fields, options: [.sortedKeys, .withoutEscapingSlashes])
        signature = NativePluginManifestLoader.sha256(prefix + String(decoding: bytes, as: UTF8.self))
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
                      saved.signature == identity.signature || saved.signature == identity.legacySignature else {
                    throw DirectTaskDecisionError("同一次工具调用不能更换任务或项目。")
                }
                return saved
            }
            let graphID = try query("""
                SELECT graph_id FROM local_agent_task_calls
                WHERE owner_user_id = ? AND delivery_id = ? AND signature = ? LIMIT 1
                """, [.text(owner), .text(context.deliveryID), .text(identity.signature)]) { Self.string($0, 0) }.first
            let saved: LocalAgentDirectTaskRequest
            if let graphID {
                guard let prior = try directTaskRequest(ownerUserID: owner, graphID: graphID),
                      prior.source == context, prior.project == project, prior.signature == identity.signature else {
                    throw AgentGroupChatError.conflict
                }
                saved = prior
            } else if let request {
                guard request.graphID == identity.key, request.source == context, request.project == project,
                      request.signature == identity.signature else { throw AgentGroupChatError.conflict }
                if try readDelivery(ownerUserID: owner, deliveryID: context.deliveryID)?.triggerKind == .directTaskResult,
                   try currentTaskResult(context) == nil { throw Self.expiredTaskResult }
                try saveDirectTaskRequest(request)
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
            throw DirectTaskDecisionError("任务受阻或失败的回执不能再次派发任务。请核实并交付结果，说明尚缺的条件。")
        }
    }
}
