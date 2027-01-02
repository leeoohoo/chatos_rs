import ChatOSAgentRuntime
import ChatOSCore
import Foundation

public struct AgentRoomActivity: Sendable, Equatable {
    public struct Reply: Sendable, Equatable, Identifiable {
        public let id: String
        public let agentID: String
        let claimedAtUnixMs: Int64?
    }
    public internal(set) var replies: [Reply] = []
    public internal(set) var queued = 0
    public internal(set) var executing = 0
    public internal(set) var paused = 0
    public internal(set) var awaitingRecovery = 0
    public internal(set) var hasTasks = false
    public var hasActivity: Bool { queued + executing + paused + awaitingRecovery > 0 }
    public init() {}
}

extension LocalAgentGroupChatScheduler {
    public func roomActivity(ownerUserID: String, roomID: String) async throws -> AgentRoomActivity {
        let store = try await service.store()
        let active = await activeDeliveryRegistry.activeIDs(in: .init(owner: ownerUserID, room: roomID))
        return try await store.roomActivity(ownerUserID: ownerUserID, roomID: roomID, active: active)
    }

    /// Only the displayed claim can be interrupted. A later message from the
    /// same Agent, queued teammates and dispatched execution tasks are independent.
    public func interruptReply(ownerUserID: String, roomID: String, reply: AgentRoomActivity.Reply) async throws {
        let key = DirectRoomKey(owner: ownerUserID, room: roomID)
        let store = try await service.store()
        guard await activeDeliveryRegistry.activeIDs(in: key).contains(reply.id) else {
            throw AgentGroupChatError.conflict
        }
        try await store.interruptReply(ownerUserID: ownerUserID, roomID: roomID, reply: reply, nowUnixMs: now())
        await activeDeliveryRegistry.cancel(deliveryIDs: [reply.id], in: key)
        await service.publishChange(.init(ownerUserID: ownerUserID, roomID: roomID, agentID: reply.agentID, kind: .roomUpdated))
    }

    @discardableResult
    public func stopProject(ownerUserID: String, projectID: String) async throws -> Int {
        let store = try await service.store()
        guard let room = try await store.activeRoom(ownerUserID: ownerUserID, projectID: projectID)
        else { throw AgentGroupChatError.notFound }
        return try await stopRoom(ownerUserID: ownerUserID, roomID: room.id)
    }

    /// Revoke send authority before signalling tasks, including work claimed by account recovery.
    @discardableResult
    public func stopRoom(ownerUserID: String, roomID: String) async throws -> Int {
        let store = try await service.store()
        let ids = try await store.stopDeliveryBatch(
            ownerUserID: ownerUserID, roomID: roomID, reason: "用户已停止本会话的执行。", nowUnixMs: now()
        )
        await activeDeliveryRegistry.cancel(deliveryIDs: ids, in: .init(owner: ownerUserID, room: roomID))
        await service.publishChange(.init(ownerUserID: ownerUserID, roomID: roomID, kind: .roomUpdated))
        return ids.count
    }

    /// Explicitly resumes one durable running delivery. This is intentionally not automatic:
    /// a checkpoint may contain an in-flight side-effecting Plugin call, and AgentRuntime must
    /// surface that as `needsReview` instead of replaying it after a crash.
    public func resumeDelivery(
        ownerUserID: String,
        projectID: String,
        deliveryID: String
    ) async throws -> DeliveryAttemptReceipt {
        // Manual recovery is an interactive execution lane. Capacity must be acquired before
        // in-process ownership or durable mutation so a queued resume cannot look active,
        // age a lease, or bypass the process-wide Agent limit.
        let store = try await service.store()
        guard let delivery = try await store.delivery(
            ownerUserID: ownerUserID, deliveryID: deliveryID
        ) else { throw AgentGroupChatError.notFound }
        let scoped = try await store.usesScopedInbox(delivery)
        let executionPermit = try await acquireExecutionPermit(priority: .interactive)
        switch await activeDeliveryRegistry.acquire(
            deliveryID: deliveryID, ownerUserID: ownerUserID,
            agentID: delivery.targetAgentID, lane: delivery.lane, roomID: delivery.roomID, scoped: scoped
        ) {
        case .acquired:
            break
        case .deliveryActive:
            await executionPermit.releaseAndWait()
            throw AgentGroupChatError.conflict
        case .managerActive:
            await executionPermit.releaseAndWait()
            return .init(
                deliveryID: deliveryID, agentID: delivery.targetAgentID,
                outcome: .suspended,
                detail: "该收件箱正在处理其他消息，当前回合结束后会继续处理。"
            )
        }
        do {
            let result = try await resumeRegisteredDelivery(
                ownerUserID: ownerUserID,
                projectID: projectID,
                deliveryID: deliveryID,
                resumeNativeRun: true
            )
            await activeDeliveryRegistry.unregister(deliveryID: deliveryID)
            await executionPermit.releaseAndWait()
            return result
        } catch {
            await activeDeliveryRegistry.unregister(deliveryID: deliveryID)
            await executionPermit.releaseAndWait()
            throw error
        }
    }

    /// Runs a delivery whose in-process ownership has already been acquired by the caller.
    /// Keeping registration outside this method lets Human retry hold ownership while it repairs
    /// the Todo and checkpoint, closing the recovery race across that whole state transition.
    func resumeRegisteredDelivery(
        ownerUserID: String,
        projectID: String,
        deliveryID: String,
        resumeNativeRun: Bool = false
    ) async throws -> DeliveryAttemptReceipt {
        let store = try await service.store()
        guard let delivery = try await store.delivery(
            ownerUserID: ownerUserID,
            deliveryID: deliveryID
        ), let room = try await store.room(
            ownerUserID: ownerUserID,
            roomID: delivery.roomID
        ), room.projectID == projectID, room.status == .active,
           delivery.status == .running,
           let member = try await store.listMembers(
            ownerUserID: ownerUserID,
            roomID: room.id
           ).first(where: { $0.agentID == delivery.targetAgentID }),
           let savedRun = try await store.run(
            ownerUserID: ownerUserID,
            deliveryID: deliveryID
           ) else {
            throw AgentGroupChatError.conflict
        }
        // A restored checkpoint skips the new-run path that normally announces the claim.
        // Refresh the visible room immediately so pause/stop is available during the retry.
        await service.publishChange(.init(
            ownerUserID: ownerUserID, roomID: room.id, agentID: delivery.targetAgentID,
            runID: savedRun.id, kind: .deliveryClaimed
        ))
        let receipt: DeliveryAttemptReceipt
        do {
            let task = Task {
                try await runClaimedDelivery(
                    store: store, ownerUserID: ownerUserID, projectID: projectID,
                    room: room, member: member, delivery: delivery,
                    savedRun: savedRun, resumeNativeRun: resumeNativeRun
                )
            }
            await activeDeliveryRegistry.installCancellation(deliveryID: deliveryID) { task.cancel() }
            receipt = try await withTaskCancellationHandler {
                try await task.value
            } onCancel: { task.cancel() }
        } catch {
            if try await store.run(ownerUserID: ownerUserID, deliveryID: deliveryID)?.wasStopped == true {
                return .init(deliveryID: deliveryID, agentID: delivery.targetAgentID, outcome: .completed, detail: nil)
            }
            var paused = savedRun
            paused.checkpoint.status = .paused
            paused.checkpoint.stopReason = "恢复失败：\(Self.failureDetail(error))"
            paused.events.append(.init(
                kind: "resume_failed",
                detail: paused.checkpoint.stopReason ?? "恢复失败",
                modelCalls: paused.checkpoint.modelCalls
            ))
            paused.updatedAtUnixMs = max(now(), paused.updatedAtUnixMs)
            try await store.saveRun(paused)
            await service.publishChange(.init(
                ownerUserID: ownerUserID,
                roomID: paused.context.roomID,
                agentID: paused.context.agentID,
                runID: paused.id,
                kind: .runUpdated
            ))
            receipt = .init(
                deliveryID: delivery.id,
                agentID: delivery.targetAgentID,
                outcome: .suspended,
                detail: paused.checkpoint.stopReason
            )
        }
        // Recovery can be owned by the process-wide coordinator while the corresponding chat is
        // visible. A final room invalidation makes the durable response/Todo state observable;
        // intermediate checkpoints remain lightweight `runUpdated` events.
        await service.publishChange(.init(
            ownerUserID: ownerUserID,
            roomID: room.id,
            agentID: delivery.targetAgentID,
            kind: .roomUpdated,
            deliveryIssue: receipt.outcome == .completed ? nil : receipt
        ))
        await publishTodoWakeupChange(store: store, delivery: delivery)
        return receipt
    }

    public func retryTodoWakeup(ownerUserID: String, teamRoomID: String, todoID: String) async throws {
        let store = try await service.store()
        try await store.requeueTodoWakeup(
            ownerUserID: ownerUserID, teamRoomID: teamRoomID, todoID: todoID, nowUnixMs: now()
        )
        await service.publishChange(.init(
            ownerUserID: ownerUserID, roomID: teamRoomID, kind: .roomUpdated
        ))
    }

    func publishTodoWakeupChange(store: PostgresAgentGroupChatStore, delivery: ProjectAgentDelivery) async {
        guard delivery.triggerKind == .todoStatus,
              let teamRoomID = try? await store.teamRoomForTodoWakeup(
                ownerUserID: delivery.ownerUserID, deliveryID: delivery.id
              ), teamRoomID != delivery.roomID else { return }
        await service.publishChange(.init(
            ownerUserID: delivery.ownerUserID, roomID: teamRoomID, kind: .roomUpdated
        ))
    }

    /// Explicit Human authorization to retry the single write/billable call whose outcome could
    /// not be durably recorded. Normal resume deliberately refuses to replay such a call; this
    /// entry point clears only the in-flight marker while preserving the pending call and its
    /// stable call id, so idempotent local tools can reconcile an already-applied result.
    public func retryInterruptedDelivery(
        ownerUserID: String,
        projectID: String,
        deliveryID: String,
        expectedModelFailureID: UUID? = nil
    ) async throws -> DeliveryAttemptReceipt {
        // Obtain capacity before clearing the uncertain-call marker or reactivating the Todo.
        // Otherwise a saturated client can expose a durable "running" retry that is only waiting
        // behind unrelated work and can also exceed the normal Agent Worker process limit.
        let store = try await service.store()
        guard let delivery = try await store.delivery(
            ownerUserID: ownerUserID, deliveryID: deliveryID
        ) else { throw AgentGroupChatError.notFound }
        let scoped = try await store.usesScopedInbox(delivery)
        let executionPermit = try await acquireExecutionPermit(priority: .interactive)
        switch await activeDeliveryRegistry.acquire(
            deliveryID: deliveryID, ownerUserID: ownerUserID,
            agentID: delivery.targetAgentID, lane: delivery.lane, roomID: delivery.roomID, scoped: scoped
        ) {
        case .acquired:
            break
        case .deliveryActive:
            await executionPermit.releaseAndWait()
            throw AgentGroupChatError.conflict
        case .managerActive:
            await executionPermit.releaseAndWait()
            return .init(
                deliveryID: deliveryID, agentID: delivery.targetAgentID,
                outcome: .suspended,
                detail: "该收件箱正在处理其他消息，当前回合结束后会继续处理。"
            )
        }
        do {
            let result = try await retryRegisteredInterruptedDelivery(
                ownerUserID: ownerUserID,
                projectID: projectID,
                deliveryID: deliveryID,
                expectedModelFailureID: expectedModelFailureID
            )
            await activeDeliveryRegistry.unregister(deliveryID: deliveryID)
            await executionPermit.releaseAndWait()
            return result
        } catch {
            await activeDeliveryRegistry.unregister(deliveryID: deliveryID)
            await executionPermit.releaseAndWait()
            throw error
        }
    }

    func retryRegisteredInterruptedDelivery(
        ownerUserID: String,
        projectID: String,
        deliveryID: String,
        expectedModelFailureID: UUID? = nil
    ) async throws -> DeliveryAttemptReceipt {
        let store = try await service.store()
        guard var delivery = try await store.delivery(
            ownerUserID: ownerUserID,
            deliveryID: deliveryID
        ), let room = try await store.room(
            ownerUserID: ownerUserID,
            roomID: delivery.roomID
        ), room.projectID == projectID, room.status == .active,
           var savedRun = try await store.run(
            ownerUserID: ownerUserID,
            deliveryID: deliveryID
           ) else { throw AgentGroupChatError.conflict }

        // A retry button can outlive the failure it describes. Never let a
        // stale click authorize an unrelated attempt or an uncertain tool call.
        if let expectedModelFailureID {
            guard delivery.status == .failed, savedRun.canRetryUnavailableModel,
                  savedRun.events.last?.id == expectedModelFailureID else { throw AgentGroupChatError.conflict }
        }
        let historyRetry = savedRun.canRetryHistoryLookup
        if savedRun.canRetryUnavailableModel || historyRetry, delivery.status == .failed, delivery.lane == .manager {
            savedRun.checkpoint.status = .paused
            savedRun.checkpoint.stopReason = nil
            savedRun.checkpoint.elapsedSeconds = 0
            if historyRetry {
                let prompt = LocalAgentPromptCatalog.render(.historyRetry, language: savedRun.checkpoint.agentPromptLanguage)
                savedRun.checkpoint.messages.append(.init(role: .system, content: prompt))
            }
            savedRun.events.append(.init(
                kind: historyRetry ? "history_retry_authorized" : "model_retry_authorized",
                detail: historyRetry ? "用户已选择刷新团队目录并继续读取聊天记录。" : "用户已选择从失败的模型请求继续，沿用已完成的工具结果。",
                modelCalls: savedRun.checkpoint.modelCalls
            ))
            savedRun.updatedAtUnixMs = max(now(), savedRun.updatedAtUnixMs)
            _ = try await store.reactivateManagerDeliveryForReview(
                ownerUserID: ownerUserID, deliveryID: deliveryID, nowUnixMs: now(), retryRun: savedRun
            )
            return try await resumeRegisteredDelivery(
                ownerUserID: ownerUserID, projectID: projectID, deliveryID: deliveryID
            )
        }

        guard savedRun.checkpoint.status == .needsReview else { throw AgentGroupChatError.conflict }
        let nativeReview = delivery.lane == .executor && nativeExecutor != nil
        let inFlightCallID = savedRun.checkpoint.inFlightCallID
        guard nativeReview || (inFlightCallID != nil && savedRun.checkpoint.pendingCalls.contains(
            where: { $0.id == inFlightCallID }
        )) else { throw AgentGroupChatError.conflict }

        if delivery.status == .failed, delivery.lane == .manager {
            delivery = try await store.reactivateManagerDeliveryForReview(
                ownerUserID: ownerUserID,
                deliveryID: deliveryID,
                nowUnixMs: now()
            )
        } else if delivery.status != .running {
            throw AgentGroupChatError.conflict
        }

        savedRun.checkpoint.inFlightCallID = nil
        savedRun.checkpoint.status = .paused
        savedRun.checkpoint.stopReason = nil
        // The interrupted attempt may have consumed the complete run budget while waiting for
        // its side effect. An explicit Human retry is a new attempt and needs a fresh deadline;
        // model/tool history remains intact for reconciliation.
        savedRun.checkpoint.elapsedSeconds = 0
        savedRun.events.append(.init(
            kind: "retry_authorized",
            detail: "Human 已明确重试中断步骤：\(inFlightCallID ?? "Rust Host 当前步骤")",
            modelCalls: savedRun.checkpoint.modelCalls
        ))
        if delivery.triggerKind == .todo,
           let todo = try await store.todoForDelivery(
            ownerUserID: ownerUserID,
            deliveryID: deliveryID
           ), todo.status == .blocked {
            _ = try await store.updateAgentTodoAfterHumanReview(
                ownerUserID: ownerUserID,
                agentID: todo.agentID,
                todoID: todo.id,
                update: .init(status: .pending, blockedReason: ""),
                nowUnixMs: now()
            )
            _ = try await store.updateAgentTodo(
                ownerUserID: ownerUserID,
                agentID: todo.agentID,
                todoID: todo.id,
                update: .init(status: .inProgress, blockedReason: ""),
                nowUnixMs: now()
            )
            _ = try await store.appendAgentTodoProgress(
                ownerUserID: ownerUserID,
                agentID: todo.agentID,
                todoID: todo.id,
                kind: .progress,
                runID: savedRun.context.runID,
                stage: "retry_authorized",
                detail: "Human 已确认重试中断步骤，Todo 已恢复执行。",
                assetUpdateSuggestions: [],
                nowUnixMs: now()
            )
        }
        savedRun.updatedAtUnixMs = max(now(), savedRun.updatedAtUnixMs)
        try await store.saveRun(savedRun)
        await service.publishChange(.init(
            ownerUserID: ownerUserID,
            roomID: savedRun.context.roomID,
            agentID: savedRun.context.agentID,
            runID: savedRun.id,
            kind: .runUpdated
        ))
        return try await resumeRegisteredDelivery(
            ownerUserID: ownerUserID,
            projectID: projectID,
            deliveryID: deliveryID,
            resumeNativeRun: true
        )
    }

    public func abandonDelivery(
        ownerUserID: String,
        projectID: String,
        deliveryID: String
    ) async throws {
        let store = try await service.store()
        guard let delivery = try await store.delivery(
            ownerUserID: ownerUserID,
            deliveryID: deliveryID
        ), let room = try await store.room(
            ownerUserID: ownerUserID,
            roomID: delivery.roomID
        ), room.projectID == projectID, room.status == .active,
           delivery.status == .running,
           var run = try await store.run(ownerUserID: ownerUserID, deliveryID: deliveryID) else {
            throw AgentGroupChatError.conflict
        }
        let detail = "用户已结束这个未完成的Agent Run。"
        run.checkpoint.status = .failed
        run.checkpoint.stopReason = detail
        run.events.append(.init(
            kind: "abandoned",
            detail: detail,
            modelCalls: run.checkpoint.modelCalls
        ))
        run.updatedAtUnixMs = max(now(), run.updatedAtUnixMs)
        try await store.saveRun(run)
        if delivery.triggerKind == .todo {
            try await failDeliveryAndNotifyManager(
                store: store,
                ownerUserID: ownerUserID,
                delivery: delivery,
                runID: run.context.runID,
                detail: detail,
                stage: "abandoned"
            )
        } else {
            _ = try await store.failDelivery(
                ownerUserID: ownerUserID,
                deliveryID: deliveryID,
                error: detail,
                nowUnixMs: now()
            )
        }
        await service.publishChange(.init(
            ownerUserID: ownerUserID,
            roomID: run.context.roomID,
            agentID: run.context.agentID,
            runID: run.id,
            kind: .runUpdated
        ))
        await service.publishChange(.init(
            ownerUserID: ownerUserID,
            roomID: run.context.roomID,
            agentID: run.context.agentID,
            kind: .roomUpdated
        ))
    }

    func recoverCommittedCommunicationTool(
        run: LocalAgentGroupChatRun, store: PostgresAgentGroupChatStore
    ) async throws -> LocalAgentGroupChatRun? {
        let context = run.context
        guard context.lane == .manager, run.checkpoint.toolVisibility != nil,
              let callID = run.checkpoint.inFlightCallID,
              let call = run.checkpoint.pendingCalls.first(where: { $0.id == callID }) else { return nil }
        let canRecover: Bool
        switch call.name {
        case LocalAgentChatToolProvider.sendMessageToolName:
            canRecover = try await store.replayAgentSend(
                ownerUserID: context.ownerUserID,
                identity: LocalAgentChatToolProvider.sendIdentity(context: context, call: call)
            ) != nil
        case LocalAgentTaskTools.startTaskName:
            let key = AgentTaskCallIdentity.key(runID: context.runID, callID: callID)
            canRecover = try await store.taskCallRequest(owner: context.ownerUserID, key: key)?.source == context
        default:
            return nil
        }
        guard canRecover else { return nil }
        var recovered = run
        recovered.checkpoint.inFlightCallID = nil
        recovered.checkpoint.status = .running
        recovered.checkpoint.stopReason = nil
        recovered.events.append(.init(
            kind: "communication_receipt_recovered",
            detail: call.name, modelCalls: recovered.checkpoint.modelCalls
        ))
        recovered.updatedAtUnixMs = max(now(), recovered.updatedAtUnixMs)
        try await store.saveRun(recovered)
        return recovered
    }

    func runClaimedDeliveryHandlingFailure(
        store: PostgresAgentGroupChatStore,
        ownerUserID: String,
        projectID: String,
        room: ProjectAgentRoom,
        member: ProjectAgentRoomMember,
        delivery: ProjectAgentDelivery
    ) async throws -> DeliveryAttemptReceipt {
        let receipt: DeliveryAttemptReceipt
        do {
            // A failed Todo delivery can be explicitly reactivated by moving its Todo back to
            // pending. Delivery and Run are intentionally one-to-one, so the next claim must
            // resume the durable checkpoint instead of trying to create a second Run.
            let savedRun = try await store.run(
                ownerUserID: ownerUserID,
                deliveryID: delivery.id
            )
            receipt = try await runClaimedDelivery(
                store: store,
                ownerUserID: ownerUserID,
                projectID: projectID,
                room: room,
                member: member,
                delivery: delivery,
                savedRun: savedRun
            )
        } catch {
            if try await store.delivery(ownerUserID: ownerUserID, deliveryID: delivery.id)?.status == .cancelled {
                return .init(deliveryID: delivery.id, agentID: delivery.targetAgentID, outcome: .completed, detail: nil)
            }
            let detail = Self.failureDetail(error)
            var savedRunID: String?
            var interruptedInFlightCall = false
            if var savedRun = try await store.run(
                ownerUserID: ownerUserID,
                deliveryID: delivery.id
            ) {
                if savedRun.wasStopped {
                    return .init(deliveryID: delivery.id, agentID: delivery.targetAgentID, outcome: .completed, detail: nil)
                }
                if let recovered = try await recoverCommittedCommunicationTool(run: savedRun, store: store) {
                    await service.publishChange(.init(
                        ownerUserID: ownerUserID, roomID: room.id, agentID: recovered.context.agentID,
                        runID: recovered.id, kind: .roomUpdated
                    ))
                    return .init(deliveryID: delivery.id, agentID: delivery.targetAgentID, outcome: .suspended, detail: detail)
                }
                if Self.interruptedRead(savedRun.checkpoint),
                   Self.isAutomaticTriggerRecoveryEligible(savedRun.checkpoint) {
                    // Leave the durable delivery running for the normal recovery drain,
                    // including its pause checks and consecutive-crash accounting.
                    return .init(deliveryID: delivery.id, agentID: delivery.targetAgentID,
                                 outcome: .suspended, detail: detail)
                }
                savedRunID = savedRun.context.runID
                interruptedInFlightCall = savedRun.checkpoint.inFlightCallID != nil && !Self.interruptedRead(savedRun.checkpoint)
                savedRun.checkpoint.status = interruptedInFlightCall ? .needsReview : .failed
                savedRun.checkpoint.stopReason = interruptedInFlightCall
                    ? "独立执行进程在工具结果确认前中断；副作用结果未知，需要人工核实，不能自动重放。"
                    : detail
                savedRun.events.append(.init(
                    kind: interruptedInFlightCall ? "needs_review" : "stopped",
                    detail: savedRun.checkpoint.stopReason ?? detail,
                    modelCalls: savedRun.checkpoint.modelCalls
                ))
                savedRun.updatedAtUnixMs = max(now(), savedRun.updatedAtUnixMs)
                try await store.saveRun(savedRun)
                await service.publishChange(.init(
                    ownerUserID: ownerUserID,
                    roomID: savedRun.context.roomID,
                    agentID: savedRun.context.agentID,
                    runID: savedRun.id,
                    kind: .runUpdated
                ))
            }
            if try await store.delivery(ownerUserID: ownerUserID, deliveryID: delivery.id)?.status == .running {
                if interruptedInFlightCall, delivery.lane == .executor {
                    try await suspendTodoForReview(
                        store: store,
                        ownerUserID: ownerUserID,
                        delivery: delivery,
                        runID: savedRunID,
                        detail: "独立执行进程中断时工具结果尚未确认；请核实副作用后再决定是否重试。"
                    )
                } else {
                    try await failDeliveryAndNotifyManager(
                        store: store,
                        ownerUserID: ownerUserID,
                        delivery: delivery,
                        runID: savedRunID,
                        detail: interruptedInFlightCall
                            ? "通讯 Run 的工具结果未知，需要人工核实；后续通讯仍可继续。"
                            : detail,
                        stage: interruptedInFlightCall ? "worker_interrupted" : "executor_failed"
                    )
                }
            }
            receipt = .init(
                deliveryID: delivery.id,
                agentID: delivery.targetAgentID,
                outcome: interruptedInFlightCall ? .suspended : .failed,
                detail: interruptedInFlightCall
                    ? "独立执行进程中断，工具副作用结果待人工核实。"
                    : detail
            )
        }
        return receipt
    }
}
