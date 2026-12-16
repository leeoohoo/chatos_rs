import ChatOSConnector
import Foundation

/// One generation owns the account's background workers. Invalidating the
/// generation before cancellation prevents a late defer from clearing a replacement.
@MainActor
final class AgentRuntimeCoordinator {
    private var agentHeartbeatTask: Task<Void, Never>?
    private var agentCommunicationTask: Task<Void, Never>?
    private var agentExecutorRecoveryTask: Task<Void, Never>?
    private var agentDirectProjectTaskRecovery: Task<Void, Never>?
    private var agentRuntimeCoordinatorGeneration: UInt64 = 0

    var needsRestart: Bool {
        AgentRuntimeCoordinatorPolicy.shouldStart(
            hasHeartbeatTask: agentHeartbeatTask.map { !$0.isCancelled } ?? false,
            hasCommunicationTask: agentCommunicationTask.map { !$0.isCancelled } ?? false,
            hasExecutorRecoveryTask: agentExecutorRecoveryTask.map { !$0.isCancelled } ?? false
        )
    }

    func stop() {
        agentRuntimeCoordinatorGeneration &+= 1
        agentHeartbeatTask?.cancel()
        agentCommunicationTask?.cancel()
        agentExecutorRecoveryTask?.cancel()
        agentDirectProjectTaskRecovery?.cancel()
        agentHeartbeatTask = nil
        agentCommunicationTask = nil
        agentExecutorRecoveryTask = nil
        agentDirectProjectTaskRecovery = nil
    }

    func restart(
        ownerUserID: String?, service: NativeAgentGroupChatService,
        scheduler: LocalAgentGroupChatScheduler, directTasks: NativeLocalAgentDirectProjectTasks?,
        hub: NativeLocalAgentEventHub?
    ) {
        stop()
        guard let ownerUserID else { return }
        let generation = agentRuntimeCoordinatorGeneration
        if let directTasks, let hub {
            agentDirectProjectTaskRecovery = Task { [weak self] in
                let updates = await hub.updates()
                for await update in updates {
                    guard !Task.isCancelled, self?.agentRuntimeCoordinatorGeneration == generation else { return }
                    guard update.ownerUserID == ownerUserID else { continue }
                    switch update.kind {
                    case .reconcile:
                        try? await directTasks.drain(ownerUserID: ownerUserID, reconcileFinished: true)
                    case let .events(events):
                        guard events.contains(where: {
                            ["task_run_created", "task_state_reconciled", "run_succeeded", "run_failed",
                             "run_cancelled", "run_needs_review", "task_graph_created", "tool_batch_completed"]
                                .contains($0.eventType)
                        }) else { continue }
                        let started = Set(events.filter { $0.eventType == "task_run_created" }.map(\.runID))
                        try? await directTasks.drain(ownerUserID: ownerUserID, startedRunIDs: started)
                    }
                }
            }
        }
        agentCommunicationTask = Task { [weak self] in
            defer {
                if self?.agentRuntimeCoordinatorGeneration == generation {
                    self?.agentCommunicationTask = nil
                }
            }
            let batchSize = 64
            let changes = await service.changes(ownerUserID: ownerUserID)
            let wakeups = AsyncStream<Void>(bufferingPolicy: .bufferingNewest(1)) { continuation in
                // Subscribe before the startup wake so a write racing with recovery remains buffered.
                continuation.yield()
                let changeTask = Task {
                    for await change in changes {
                        guard !Task.isCancelled else { break }
                        if AgentRuntimePollingPolicy.shouldWakeCommunicationRecovery(
                            for: change.kind
                        ) {
                            continuation.yield()
                        }
                    }
                }
                let fallbackTask = Task {
                    while !Task.isCancelled {
                        do {
                            try await Task.sleep(
                                for: AgentRuntimePollingPolicy.communicationRecoveryInterval
                            )
                        } catch {
                            break
                        }
                        guard !Task.isCancelled else { break }
                        continuation.yield()
                    }
                }
                continuation.onTermination = { _ in
                    changeTask.cancel()
                    fallbackTask.cancel()
                }
            }
            for await _ in wakeups {
                guard !Task.isCancelled, self?.agentRuntimeCoordinatorGeneration == generation else { return }
                var shouldContinue = true
                while shouldContinue, !Task.isCancelled {
                    do {
                        let results = try await scheduler.drainCommunications(
                            ownerUserID: ownerUserID,
                            maximumRuns: batchSize
                        )
                        // A full batch may leave more durable work behind; drain it without waiting
                        // for another event. An empty/partial batch returns to the wake stream.
                        shouldContinue = AgentRuntimePollingPolicy.shouldContinueDraining(
                            processedCount: results.count,
                            batchSize: batchSize
                        )
                        if shouldContinue { await Task.yield() }
                    } catch is CancellationError {
                        return
                    } catch {
                        guard !Task.isCancelled else { return }
                        try? await Task.sleep(for: .seconds(10))
                    }
                }
            }
        }
        agentExecutorRecoveryTask = Task { [weak self] in
            defer {
                if self?.agentRuntimeCoordinatorGeneration == generation {
                    self?.agentExecutorRecoveryTask = nil
                }
            }
            let batchSize = 64
            let changes = await service.changes(ownerUserID: ownerUserID)
            let wakeups = AsyncStream<Void>(bufferingPolicy: .bufferingNewest(1)) { continuation in
                continuation.yield()
                let changeTask = Task {
                    for await change in changes {
                        guard !Task.isCancelled else { break }
                        if AgentRuntimePollingPolicy.shouldWakeExecutorRecovery(
                            for: change.kind
                        ) {
                            continuation.yield()
                        }
                    }
                }
                let fallbackTask = Task {
                    while !Task.isCancelled {
                        do {
                            try await Task.sleep(
                                for: AgentRuntimePollingPolicy.executorRecoveryInterval
                            )
                        } catch {
                            break
                        }
                        continuation.yield()
                    }
                }
                continuation.onTermination = { _ in
                    changeTask.cancel()
                    fallbackTask.cancel()
                }
            }
            for await _ in wakeups {
                guard !Task.isCancelled, self?.agentRuntimeCoordinatorGeneration == generation else { return }
                var shouldContinue = true
                while shouldContinue, !Task.isCancelled {
                    do {
                        try await directTasks?.drain(ownerUserID: ownerUserID)
                        let results = try await scheduler.drainAccount(
                            ownerUserID: ownerUserID,
                            maximumRuns: batchSize
                        )
                        shouldContinue = AgentRuntimePollingPolicy.shouldContinueDraining(
                            processedCount: results.count,
                            batchSize: batchSize
                        )
                        if shouldContinue { await Task.yield() }
                    } catch is CancellationError {
                        return
                    } catch {
                        guard !Task.isCancelled else { return }
                        shouldContinue = false
                    }
                }
            }
        }
        agentHeartbeatTask = Task { [weak self] in
            defer {
                if self?.agentRuntimeCoordinatorGeneration == generation {
                    self?.agentHeartbeatTask = nil
                }
            }
            while !Task.isCancelled {
                do {
                    let store = try await service.store()
                    let now = Int64(Date().timeIntervalSince1970 * 1_000)
                    let deliveries = try await store.enqueueDueAgentHeartbeats(
                        ownerUserID: ownerUserID,
                        nowUnixMs: now
                    )
                    // Heartbeats are manager-lane work. Publish a process-local invalidation so
                    // the durable account coordinator drains them without making this deadline
                    // loop wait behind a long executor Run.
                    for roomID in Set(deliveries.map(\.roomID)) {
                        await service.publishChange(.init(
                            ownerUserID: ownerUserID,
                            roomID: roomID,
                            kind: .roomUpdated
                        ))
                    }
                    guard !Task.isCancelled, self?.agentRuntimeCoordinatorGeneration == generation else {
                        return
                    }
                    let nextDue = try await store.nextAgentHeartbeatDue(
                        ownerUserID: ownerUserID
                    )
                    let delayReferenceTime = Int64(Date().timeIntervalSince1970 * 1_000)
                    let delayMilliseconds = AgentRuntimePollingPolicy.heartbeatDelayMilliseconds(
                        nextDueUnixMs: nextDue,
                        nowUnixMs: delayReferenceTime
                    )
                    try await Task.sleep(for: .milliseconds(delayMilliseconds))
                } catch is CancellationError {
                    return
                } catch {
                    guard !Task.isCancelled else { return }
                    try? await Task.sleep(for: .seconds(10))
                }
            }
        }
    }
}

@MainActor
final class AgentArtifactStorageCoordinator {
    private var agentArtifactStorageTask: Task<Void, Never>?
    private var agentArtifactStorageOwnerUserID: String?
    private var agentArtifactStorageGeneration: UInt64 = 0

    func stop() {
        agentArtifactStorageGeneration &+= 1
        agentArtifactStorageTask?.cancel()
        agentArtifactStorageTask = nil
        agentArtifactStorageOwnerUserID = nil
    }

    func start(ownerUserID: String?, service: NativeAgentGroupChatService, forceRestart: Bool) {
        guard let ownerUserID else { return stop() }
        let hasLiveTask = agentArtifactStorageTask.map { !$0.isCancelled } ?? false
        guard AgentArtifactStorageCoordinatorPolicy.shouldStart(
            existingOwnerUserID: agentArtifactStorageOwnerUserID,
            requestedOwnerUserID: ownerUserID,
            hasLiveTask: hasLiveTask,
            forceRestart: forceRestart
        ) else { return }

        agentArtifactStorageGeneration &+= 1
        let generation = agentArtifactStorageGeneration
        agentArtifactStorageTask?.cancel()
        agentArtifactStorageOwnerUserID = ownerUserID
        agentArtifactStorageTask = Task { [weak self] in
            defer {
                if self?.agentArtifactStorageGeneration == generation {
                    self?.agentArtifactStorageTask = nil
                    self?.agentArtifactStorageOwnerUserID = nil
                }
            }
            let changes = await service.changes(ownerUserID: ownerUserID)
            let wakeups = AsyncStream<Void>.makeStream(
                bufferingPolicy: .bufferingNewest(1)
            )
            let changeTask = Task {
                for await change in changes {
                    guard !Task.isCancelled else { return }
                    if AgentRuntimePollingPolicy.shouldWakeArtifactStorage(for: change.kind) {
                        wakeups.continuation.yield()
                    }
                }
            }
            var timerTask: Task<Void, Never>?
            defer {
                changeTask.cancel()
                timerTask?.cancel()
                wakeups.continuation.finish()
            }
            wakeups.continuation.yield()
            for await _ in wakeups.stream {
                guard !Task.isCancelled else { return }
                timerTask?.cancel()
                timerTask = nil
                do {
                    _ = try await service.persistPendingAgentArtifacts(ownerUserID: ownerUserID)
                    guard !Task.isCancelled, self?.agentArtifactStorageGeneration == generation else {
                        return
                    }
                    let store = try await service.store()
                    let nextDue = try await store.nextAgentArtifactStorageDue(ownerUserID: ownerUserID)
                    let now = Int64(Date().timeIntervalSince1970 * 1_000)
                    let delayMilliseconds = AgentRuntimePollingPolicy.artifactStorageDelayMilliseconds(
                        nextDueUnixMs: nextDue,
                        nowUnixMs: now
                    )
                    timerTask = Task {
                        do {
                            try await Task.sleep(for: .milliseconds(delayMilliseconds))
                        } catch {
                            return
                        }
                        guard !Task.isCancelled else { return }
                        wakeups.continuation.yield()
                    }
                } catch is CancellationError {
                    return
                } catch {
                    guard !Task.isCancelled else { return }
                    timerTask = Task {
                        do {
                            try await Task.sleep(for: .seconds(10))
                        } catch {
                            return
                        }
                        guard !Task.isCancelled else { return }
                        wakeups.continuation.yield()
                    }
                }
            }
        }
    }
}

@MainActor
final class TemporaryFileMaintenanceCoordinator {
    private var temporaryFileMaintenanceTask: Task<Void, Never>?

    func stop() {
        temporaryFileMaintenanceTask?.cancel()
        temporaryFileMaintenanceTask = nil
    }

    func restart(ownerUserID: String?, projects: NativeLocalProjectsService) {
        stop()
        let maintenance = NativeLocalTemporaryFileMaintenanceService(
            rootURL: RuntimeConfiguration.nativeConnectorStateURL.deletingLastPathComponent()
        )
        temporaryFileMaintenanceTask = Task(priority: .utility) {
            while !Task.isCancelled {
                _ = try? await maintenance.cleanupStaleFiles()
                if let ownerUserID, !Task.isCancelled {
                    await projects.cleanupStalePluginDeliveryFiles(ownerUserID: ownerUserID)
                }
                do {
                    try await Task.sleep(for: .seconds(60 * 60))
                } catch {
                    return
                }
            }
        }
    }
}
