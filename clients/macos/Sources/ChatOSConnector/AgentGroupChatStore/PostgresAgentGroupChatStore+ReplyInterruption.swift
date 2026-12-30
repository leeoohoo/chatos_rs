import ChatOSAgentRuntime
import ChatOSCore
import Foundation

extension PostgresAgentGroupChatStore {
    // Lock the source delivery, even when a tool targets another room. Task
    // publications have independent causation IDs and retain their own authority.
    func checkReplyAuthority(owner: String, delivery: String, requiresRunning: Bool = false) throws {
        let status = try query("""
            SELECT status FROM project_agent_deliveries WHERE owner_user_id = ? AND id = ? FOR UPDATE
            """, [.text(owner), .text(delivery)]) { Self.string($0, 0) }.first
        // A task dispatch may be recorded independently of a live reply (including voice).
        if status == "superseded" || status == "cancelled" || status == "failed"
            || (requiresRunning && status != "running") { throw AgentGroupChatError.conflict }
    }

    func registerDirectReply(_ delivery: ProjectAgentDelivery) throws -> AgentReplyControl? {
        defer { finishClaimRegistration(delivery.id) }
        guard [.mention, .defaultAgent, .directTaskResult].contains(delivery.triggerKind),
              let status = try query("""
                SELECT d.status FROM project_agent_deliveries d
                JOIN project_agent_messages m ON m.owner_user_id=d.owner_user_id AND m.id=d.message_id
                WHERE d.owner_user_id=? AND d.id=? AND m.sender_kind='human'
                  AND m.project_selection_json IS NOT NULL AND m.voice_call_id IS NULL
                  AND m.voice_task_reference IS NULL AND COALESCE(m.causation_id,'') NOT LIKE 'voice-task-%'
                """, [.text(delivery.ownerUserID), .text(delivery.id)], row: { Self.string($0, 0) }).first
        else { return nil }
        let control = AgentReplyControl()
        if status == "superseded" { control.interrupt() }
        else {
            guard status == "running", activeReplies[delivery.id] == nil else { throw AgentGroupChatError.conflict }
            activeReplies[delivery.id] = control
        }
        return control
    }

    func unregisterDirectReply(_ delivery: ProjectAgentDelivery, control: AgentReplyControl) {
        guard activeReplies[delivery.id] === control else { return }
        activeReplies.removeValue(forKey: delivery.id)
        completedReplyTools.removeValue(forKey: delivery.id)
        guard control.isInterrupted,
              (try? scalarInt64("""
                SELECT count(*) FROM project_agent_deliveries
                WHERE owner_user_id=? AND id=? AND superseded_by IS NOT NULL
                """, [.text(delivery.ownerUserID), .text(delivery.id)])) == 1 else {
            replySnapshots.removeValue(forKey: delivery.id)
            return
        }
        let id = delivery.id
        if replySnapshots[id] != nil {
            replySnapshots[id]?.expires = Date().addingTimeInterval(1800)
            replySnapshots[id]?.draft = control.draft
            Task { [weak self] in
                try? await Task.sleep(for: .seconds(1800))
                await self?.expireReplySnapshot(id)
            }
        }
    }

    private func expireReplySnapshot(_ id: String) {
        replySnapshots.removeValue(forKey: id)
    }

    // The human post already holds the room lock. Take the delivery lock in the
    // same transaction as the new message, attachments and routing decision.
    func supersedeDirectReplies(with next: ProjectAgentDelivery, projects: [ProjectAgentMessageProject]) throws {
        let owner = next.ownerUserID
        let rows = try query("""
            SELECT d.id, d.status, m.project_selection_json, d.trigger_kind
            FROM project_agent_deliveries d
            JOIN project_agent_messages m ON m.owner_user_id=d.owner_user_id AND m.id=d.message_id
            WHERE d.owner_user_id=? AND d.room_id=? AND d.target_agent_id=? AND d.id<>?
              AND d.status IN ('running','pending') AND d.trigger_kind IN ('default_agent','mention','direct_task_result')
              AND m.sender_kind='human' AND m.project_selection_json IS NOT NULL
              AND m.voice_call_id IS NULL AND m.voice_task_reference IS NULL
              AND COALESCE(m.causation_id,'') NOT LIKE 'voice-task-%'
            ORDER BY d.insertion_order FOR UPDATE OF d
            """, [.text(owner), .text(next.roomID), .text(next.targetAgentID), .text(next.id)]) {
                (Self.string($0, 0), Self.string($0, 1), Self.string($0, 2), Self.string($0, 3))
            }
        for (id, status, selection, kind) in rows {
            let previous = try JSONDecoder().decode([ProjectAgentMessageProject].self, from: Data(selection.utf8))
            let sameScope = Set(previous.map(\.id)) == Set(projects.map(\.id))
            if status == "pending" && (!sameScope || kind == "direct_task_result") { continue }
            if var run = try readRun(ownerUserID: owner, deliveryID: id) {
                guard run.checkpoint.status == .running ||
                    (run.checkpoint.status == .ready && activeReplies[id] != nil) else { continue }
                if let (call, result) = completedReplyTools[id] { run.mergeReplyReceipt(call, result) }
                run.checkpoint.status = .superseded
                run.checkpoint.stopReason = nil
                run.contextRetryAtUnixMs = nil
                run.updatedAtUnixMs = max(run.updatedAtUnixMs, next.createdAtUnixMs)
                run.events.append(.init(kind: "superseded", detail: "已由新消息接替", modelCalls: run.checkpoint.modelCalls))
                try saveRunInTransaction(run)
            } else if status == "running", activeReplies[id] == nil, claimsBeingRegistered[id] == nil {
                // A standalone consumer may have claimed a delivery without
                // starting a model loop. It still owns its completion receipt.
                continue
            }
            try execute("""
                UPDATE project_agent_deliveries SET status='superseded', superseded_by=?, completed_at_unix_ms=?
                WHERE owner_user_id=? AND id=? AND status=?
                """, [.optionalText(sameScope ? next.id : nil), .integer(next.createdAtUnixMs),
                      .text(owner), .text(id), .text(status)])
            guard database.changes == 1 else { throw AgentGroupChatError.conflict }
            if sameScope {
                // Flatten the batch, so rapid A -> B -> C never nests summaries.
                try execute("""
                    UPDATE project_agent_deliveries SET superseded_by=? WHERE owner_user_id=? AND superseded_by=?
                    """, [.text(next.id), .text(owner), .text(id)])
            }
            pendingInterrupts.append(id)
        }
    }
}

extension PostgresAgentGroupChatStore {
    /// Release the model lane promptly even if an admitted tool cannot be cancelled.
    /// The task owns its receipt independently of the Worker RPC waiting for it.
    func performReplyTool(
        _ call: AgentToolCall, context: LocalAgentChatRunContext, control: AgentReplyControl,
        timeout: Double, perform: @escaping @Sendable () async throws -> AgentToolOutcome
    ) async throws -> AgentToolOutcome {
        guard activeReplies[context.deliveryID] === control, !control.isInterrupted,
              try readDelivery(ownerUserID: context.ownerUserID, deliveryID: context.deliveryID)?.status == .running
        else { throw CancellationError() }
        // Recheck only writes whose outcome was unknown at handoff. A read,
        // a distinct request or a different scope is never blocked by this gate.
        if let saved = replySnapshots[context.deliveryID], !saved.unresolved.isEmpty,
           let tool = saved.catalog.first(where: { $0.name == call.name }),
           tool.effect == .write || tool.effect == .billable {
            for id in saved.unresolved {
                guard let old = try readRun(ownerUserID: context.ownerUserID, deliveryID: id),
                      let active = old.checkpoint.inFlightCallID,
                      let original = old.checkpoint.pendingCalls.first(where: { $0.id == active }),
                      original.name == call.name,
                      let prior = try? JSONSerialization.jsonObject(with: Data(original.arguments.utf8)) as? NSDictionary,
                      let current = try? JSONSerialization.jsonObject(with: Data(call.arguments.utf8)) as? NSDictionary,
                      prior == current else { continue }
                return .failure("同一操作的执行结果尚未确认，本次未重复提交。")
            }
        }
        let task = Task {
            guard !control.isInterrupted else { throw CancellationError() }
            let result = try await perform()
            if !control.isInterrupted {
                if activeReplies[context.deliveryID] === control {
                    completedReplyTools[context.deliveryID] = (call, result)
                }
            } else {
                try transaction {
                    guard var old = try readRun(ownerUserID: context.ownerUserID, deliveryID: context.deliveryID),
                          old.checkpoint.status == .superseded, old.context == context else { return }
                    old.mergeReplyReceipt(call, result)
                    try saveRunInTransaction(old)
                }
            }
            return result
        }
        do {
            return try await withAgentTimeout(seconds: timeout, interrupt: control) { try await task.value }
        } catch {
            if !control.isInterrupted { task.cancel() }
            throw error
        }
    }
}

private extension LocalAgentGroupChatRun {
    mutating func mergeReplyReceipt(_ call: AgentToolCall, _ outcome: AgentToolOutcome) {
        guard checkpoint.inFlightCallID == call.id, checkpoint.pendingCalls.first == call,
              checkpoint.receipts[call.id] == nil else { return }
        checkpoint.receipts[call.id] = outcome
        checkpoint.inFlightCallID = nil
        checkpoint.pendingCalls.removeFirst()
        events.append(.init(kind: outcome.isError ? "tool_rejected" : "tool_completed",
                            detail: call.name, modelCalls: checkpoint.modelCalls))
    }
}
