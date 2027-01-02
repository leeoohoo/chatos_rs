import ChatOSAgentRuntime
import ChatOSCore
import Foundation

extension LocalAgentGroupChatScheduler {
    /// Chat surfaces only append/display messages. Recovery belongs to the Agent trigger runtime.
    /// Atomic durable claims and the active-delivery registry exclude live work across concurrent
    /// drain callers without holding an account-wide lease for the lifetime of a model Run. Any remaining
    /// durable `running` checkpoint was left behind by an app exit or interrupted provider request.
    /// Only interrupted reads or writes with a durable receipt can resume automatically.
    /// AgentRuntime checks the current registry again before replaying a read.
    func recoverInterruptedRuns(
        store: PostgresAgentGroupChatStore,
        ownerUserID: String,
        maximumRuns: Int,
        lane: LocalAgentRunLane? = nil
    ) async throws -> [DeliveryAttemptReceipt] {
        guard maximumRuns > 0 else { return [] }
        let runs = try await store.listInterruptedRuns(
            ownerUserID: ownerUserID, limit: 500, dueAtUnixMs: now(), lane: lane
        )
        return try await withThrowingTaskGroup(
            of: ScheduledWorkCompletion.self,
            returning: [DeliveryAttemptReceipt].self
        ) { group in
            var completed: [OrderedDeliveryAttemptReceipt] = []
            var nextRunIndex = 0
            var inFlightCount = 0
            var shouldSchedule = true
            var firstError: Error?
            while inFlightCount > 0
                    || (shouldSchedule && !Task.isCancelled && nextRunIndex < runs.count
                        && completed.count < maximumRuns) {
                while shouldSchedule, !Task.isCancelled, nextRunIndex < runs.count,
                      completed.count + inFlightCount < maximumRuns {
                    let run = runs[nextRunIndex]
                    let deliveryID = run.context.deliveryID
                    if await activeDeliveryRegistry.isActive(run.context, ownerUserID: ownerUserID) {
                        nextRunIndex += 1
                        continue
                    }
                    do {
                        try await runtime.checkExecutionAdmission()
                    } catch {
                        if firstError == nil { firstError = error }
                        shouldSchedule = false
                        break
                    }
                    let executionPermit: LocalAgentExecutionPermit?
                    if inFlightCount == 0 {
                        executionPermit = await executionGovernor.acquire(priority: .background)
                    } else {
                        executionPermit = await executionGovernor.tryAcquire()
                    }
                    guard let executionPermit else { break }
                    if Task.isCancelled {
                        await executionPermit.releaseAndWait()
                        shouldSchedule = false
                        break
                    }
                    let order = nextRunIndex
                    nextRunIndex += 1
                    guard await activeDeliveryRegistry.acquire(
                        deliveryID: deliveryID, ownerUserID: ownerUserID,
                        agentID: run.context.agentID, lane: run.context.lane, roomID: run.context.roomID,
                        scoped: run.context.selectedProjects != nil
                    ) == .acquired else {
                        await executionPermit.releaseAndWait()
                        continue
                    }
                    inFlightCount += 1
                    group.addTask {
                        do {
                            let receipt = try await recoverInterruptedRun(
                                store: store,
                                ownerUserID: ownerUserID,
                                run: run
                            )
                            await activeDeliveryRegistry.unregister(deliveryID: deliveryID)
                            await executionPermit.releaseAndWait()
                            return .finished(receipt.map {
                                OrderedDeliveryAttemptReceipt(order: order, receipt: $0)
                            })
                        } catch {
                            await activeDeliveryRegistry.unregister(deliveryID: deliveryID)
                            await executionPermit.releaseAndWait()
                            return .failed(error)
                        }
                    }
                }

                guard inFlightCount > 0 else { break }
                guard let completion = try await group.next() else { break }
                inFlightCount -= 1
                switch completion {
                case let .finished(receipt):
                    if let receipt {
                        completed.append(receipt)
                    }
                case let .failed(error):
                    if firstError == nil { firstError = error }
                    shouldSchedule = false
                }
            }

            if let firstError { throw firstError }
            completed.sort { $0.order < $1.order }
            return completed.map(\.receipt)
        }
    }

    private func recoverInterruptedRun(
        store: PostgresAgentGroupChatStore,
        ownerUserID: String,
        run: LocalAgentGroupChatRun
    ) async throws -> DeliveryAttemptReceipt? {
        let deliveryID = run.context.deliveryID
        // Re-read after acquiring ownership. A Human retry may have changed both the
        // checkpoint and Todo between the account snapshot and this recovery attempt.
        guard let currentDelivery = try await store.delivery(
            ownerUserID: ownerUserID,
            deliveryID: deliveryID
        ), currentDelivery.status == .running,
           let storedRun = try await store.run(
            ownerUserID: ownerUserID,
            deliveryID: deliveryID
           ), (storedRun.contextRetryAtUnixMs ?? 0) <= now() else {
            return nil
        }
        if try await store.isDirectRoomPaused(ownerUserID: ownerUserID, roomID: currentDelivery.roomID) {
            return nil
        }
        let currentRun = try await recoverCommittedCommunicationTool(run: storedRun, store: store) ?? storedRun
        if Self.interruptedCheckpointDisposition(currentRun.checkpoint) == .needsReview {
            let detail = currentRun.checkpoint.stopReason
                ?? "工具调用已开始但结果未被持久确认，需要检查副作用后再决定是否重试。"
            if currentRun.checkpoint.status != .needsReview {
                var reviewedRun = currentRun
                reviewedRun.checkpoint.status = .needsReview
                reviewedRun.checkpoint.stopReason = detail
                reviewedRun.events.append(.init(
                    kind: "needs_review",
                    detail: detail,
                    modelCalls: reviewedRun.checkpoint.modelCalls
                ))
                reviewedRun.updatedAtUnixMs = max(now(), reviewedRun.updatedAtUnixMs)
                try await store.saveRun(reviewedRun)
                await service.publishChange(.init(
                    ownerUserID: ownerUserID,
                    roomID: reviewedRun.context.roomID,
                    agentID: reviewedRun.context.agentID,
                    runID: reviewedRun.id,
                    kind: .runUpdated
                ))
            }
            if currentDelivery.lane == .executor {
                try await suspendTodoForReview(
                    store: store,
                    ownerUserID: ownerUserID,
                    delivery: currentDelivery,
                    runID: currentRun.context.runID,
                    detail: detail
                )
            } else {
                _ = try await store.failDelivery(
                    ownerUserID: ownerUserID,
                    deliveryID: currentDelivery.id,
                    error: detail,
                    nowUnixMs: now()
                )
            }
            return .init(
                deliveryID: currentDelivery.id,
                agentID: currentDelivery.targetAgentID,
                outcome: .suspended,
                detail: detail
            )
        }
        var isRecoveryEligible = Self.isAutomaticTriggerRecoveryEligible(
            currentRun.checkpoint
        )
        // Older builds could leave a Todo blocked while its durable delivery stayed
        // running and its Run later paused on repeated identity rejections. Once the
        // Human explicitly resolves that blocker, the Todo becomes pending but cannot
        // be claimed again because the original delivery is still running. Repair that
        // split state in place and resume the same durable Run.
        if !isRecoveryEligible,
           currentDelivery.triggerKind == .todo,
           currentRun.checkpoint.status == .paused,
           currentRun.checkpoint.pendingCalls.isEmpty,
           currentRun.checkpoint.inFlightCallID == nil,
           let todo = try await store.todoForDelivery(
            ownerUserID: ownerUserID,
            deliveryID: currentDelivery.id
           ), todo.status == .pending {
            _ = try await store.updateAgentTodo(
                ownerUserID: ownerUserID,
                agentID: todo.agentID,
                todoID: todo.id,
                update: .init(status: .inProgress, blockedReason: ""),
                nowUnixMs: now()
            )
            isRecoveryEligible = true
        }
        if !isRecoveryEligible, currentDelivery.lane == .manager {
            let detail = currentRun.checkpoint.stopReason
                ?? "通讯 Run 已停止；旧 Delivery 已终止，后续通讯将继续处理。"
            _ = try await store.failDelivery(
                ownerUserID: ownerUserID,
                deliveryID: currentDelivery.id,
                error: detail,
                nowUnixMs: now()
            )
            return .init(
                deliveryID: currentDelivery.id,
                agentID: currentDelivery.targetAgentID,
                outcome: .failed,
                detail: detail
            )
        }
        guard isRecoveryEligible else { return nil }

        let automaticRecoveryCount = Self.consecutiveAutomaticRecoveryCount(currentRun.events)
        if automaticRecoveryCount >= Self.maximumConsecutiveAutomaticRecoveries {
            let detail = currentRun.checkpoint.hasTransientContextFailure
                ? "多次重试后仍无法读取这条消息的历史上下文，这轮消息已停止处理。"
                : "该任务连续 \(automaticRecoveryCount) 次在自动恢复期间中断，已只终止本任务，避免反复拉起影响其他会话。"
            var failedRun = currentRun
            failedRun.checkpoint.status = .failed
            failedRun.checkpoint.stopReason = detail
            failedRun.contextRetryAtUnixMs = nil
            failedRun.events.append(.init(
                kind: Self.automaticRecoveryCircuitOpenEventKind,
                detail: detail,
                modelCalls: failedRun.checkpoint.modelCalls
            ))
            failedRun.updatedAtUnixMs = max(now(), failedRun.updatedAtUnixMs)
            try await store.saveRun(failedRun)
            try await failDeliveryAndNotifyManager(
                store: store,
                ownerUserID: ownerUserID,
                delivery: currentDelivery,
                runID: currentRun.context.runID,
                detail: detail,
                stage: "automatic_recovery_circuit_open"
            )
            await service.publishChange(.init(
                ownerUserID: ownerUserID,
                roomID: currentRun.context.roomID,
                agentID: currentRun.context.agentID,
                runID: currentRun.id,
                kind: .runUpdated
            ))
            await publishTodoWakeupChange(store: store, delivery: currentDelivery)
            return .init(
                deliveryID: currentDelivery.id,
                agentID: currentDelivery.targetAgentID,
                outcome: .failed,
                detail: detail
            )
        }

        // Persist the attempt before launching another Worker. If the process is killed again,
        // the next app launch observes the durable count and eventually opens a circuit for only
        // this Delivery. A successful/terminal result needs no counter reset because this Run is
        // no longer selected by the interrupted-run query; an explicit Human retry is a boundary.
        var recoveringRun = currentRun
        recoveringRun.events.append(.init(
            kind: Self.automaticRecoveryStartedEventKind,
            detail: "自动恢复第 \(automaticRecoveryCount + 1) 次。",
            modelCalls: recoveringRun.checkpoint.modelCalls
        ))
        recoveringRun.updatedAtUnixMs = max(now(), recoveringRun.updatedAtUnixMs)
        try await store.saveRun(recoveringRun)
        await service.publishChange(.init(
            ownerUserID: ownerUserID,
            roomID: recoveringRun.context.roomID,
            agentID: recoveringRun.context.agentID,
            runID: recoveringRun.id,
            kind: .runUpdated
        ))
        return try await resumeRegisteredDelivery(
            ownerUserID: ownerUserID,
            projectID: currentRun.context.projectID,
            deliveryID: deliveryID
        )
    }

    static let automaticRecoveryStartedEventKind = "automatic_recovery_started"
    static let automaticRecoveryCircuitOpenEventKind = "automatic_recovery_circuit_open"
    static let maximumConsecutiveAutomaticRecoveries = 3

    enum InterruptedCheckpointDisposition: Sendable, Equatable {
        case safeRetry
        case explicitFailure
        case needsReview
    }

    static func interruptedRead(_ checkpoint: AgentRunCheckpoint) -> Bool {
        guard checkpoint.status != .needsReview,
              let id = checkpoint.inFlightCallID, let call = checkpoint.pendingCalls.first,
              call.id == id, checkpoint.receipts[id] == nil else { return false }
        if let tool = checkpoint.inFlightTool {
            return tool.name == call.name && tool.effect == .readOnly
        }
        // Before effect snapshots, only the built-in registry is authoritative.
        let name = call.name == LocalAgentChatToolProvider.inboxToolName
            ? LocalAgentChatToolProvider.readAllUnreadToolName : call.name
        return LocalAgentChatToolProvider.toolDefinitions.first { $0.name == name }?.effect == .readOnly
    }

    static func interruptedCheckpointDisposition(
        _ checkpoint: AgentRunCheckpoint
    ) -> InterruptedCheckpointDisposition {
        if checkpoint.status == .needsReview || (checkpoint.inFlightCallID != nil && !interruptedRead(checkpoint)) {
            return .needsReview
        }
        if checkpoint.status == .paused && checkpoint.pausedByUser == true { return .safeRetry }
        if checkpoint.isRetryableContextPause || checkpoint.status == .ready || checkpoint.status == .running {
            return .safeRetry
        }
        guard checkpoint.status == .paused,
              let reason = checkpoint.stopReason,
              [
                  AgentContextError.unavailable.localizedDescription,
                  AgentContextError.syncUncertain.localizedDescription,
              ].contains(reason) else {
            return .explicitFailure
        }
        return .safeRetry
    }

    static func consecutiveAutomaticRecoveryCount(_ events: [AgentRunEvent]) -> Int {
        let boundary = events.lastIndex(where: { event in
            event.kind == "retry_authorized" || event.kind == "user_paused" || event.kind == automaticRecoveryCircuitOpenEventKind
        })
        let start = boundary.map { events.index(after: $0) } ?? events.startIndex
        return events[start...]
            .filter { $0.kind == automaticRecoveryStartedEventKind }
            .count
    }

    static func isAutomaticTriggerRecoveryEligible(
        _ checkpoint: AgentRunCheckpoint
    ) -> Bool {
        // Claiming a Delivery and persisting its initial Run are deliberately durable before the
        // first model request starts. If the app exits in that narrow window, the Delivery is
        // already `running` while the checkpoint is still `ready`. Replaying that checkpoint is
        // side-effect free and is required to keep the manager/executor lane from being occupied
        // forever after restart.
        interruptedCheckpointDisposition(checkpoint) == .safeRetry
    }
}
