import ChatOSAPI
import ChatOSAgentRuntime
import ChatOSConnector
import ChatOSCore
import AppKit
import Combine
import Foundation
import SwiftUI

@MainActor
extension AppModel {
    func ensureAgentRuntimeCoordinators() {
        guard AgentRuntimeCoordinatorPolicy.shouldStart(
            hasHeartbeatTask: agentHeartbeatTask.map { !$0.isCancelled } ?? false,
            hasCommunicationTask: agentCommunicationTask.map { !$0.isCancelled } ?? false,
            hasExecutorRecoveryTask: agentExecutorRecoveryTask.map { !$0.isCancelled } ?? false
        ) else { return }
        restartAgentHeartbeatCoordinator()
    }

    /// Runs independently of the Agent workspace UI. A due Agent gets one account-level wake-up;
    /// Relay reads its complete unread inbox and its durable TodoList in that single run.
    func restartAgentHeartbeatCoordinator() {
        agentRuntimeCoordinatorGeneration &+= 1
        let generation = agentRuntimeCoordinatorGeneration
        agentHeartbeatTask?.cancel()
        agentCommunicationTask?.cancel()
        agentExecutorRecoveryTask?.cancel()
        agentHeartbeatTask = nil
        agentCommunicationTask = nil
        agentExecutorRecoveryTask = nil
        agentDirectProjectTaskRecovery?.cancel()
        agentDirectProjectTaskRecovery = nil
        guard let ownerUserID = authenticatedUserID else {
            return
        }
        let service = agentGroupChatService
        let scheduler = agentGroupChatScheduler
        let directTasks = directProjectTasks
        if let directTasks, let hub = localAgentEventHub {
            agentDirectProjectTaskRecovery = Task { [weak self] in
                let updates = await hub.updates()
                for await update in updates {
                    guard !Task.isCancelled, self?.authenticatedUserID == ownerUserID else { return }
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
                guard !Task.isCancelled, self?.authenticatedUserID == ownerUserID else { return }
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
                guard !Task.isCancelled, self?.authenticatedUserID == ownerUserID else { return }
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
                    guard !Task.isCancelled, self?.authenticatedUserID == ownerUserID else {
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

    func ensureAgentArtifactStorageCoordinator() {
        startAgentArtifactStorageCoordinator(forceRestart: false)
    }

    func restartAgentArtifactStorageCoordinator() {
        startAgentArtifactStorageCoordinator(forceRestart: true)
    }

    private func startAgentArtifactStorageCoordinator(forceRestart: Bool) {
        guard let ownerUserID = authenticatedUserID else {
            agentArtifactStorageGeneration &+= 1
            agentArtifactStorageTask?.cancel()
            agentArtifactStorageTask = nil
            agentArtifactStorageOwnerUserID = nil
            return
        }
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
        let service = agentGroupChatService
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
                    guard !Task.isCancelled, self?.authenticatedUserID == ownerUserID else {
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

enum AgentRuntimeCoordinatorPolicy {
    static func shouldStart(
        hasHeartbeatTask: Bool,
        hasCommunicationTask: Bool,
        hasExecutorRecoveryTask: Bool
    ) -> Bool {
        !hasHeartbeatTask || !hasCommunicationTask || !hasExecutorRecoveryTask
    }
}

enum AgentArtifactStorageCoordinatorPolicy {
    static func shouldStart(
        existingOwnerUserID: String?,
        requestedOwnerUserID: String,
        hasLiveTask: Bool,
        forceRestart: Bool
    ) -> Bool {
        forceRestart
            || !hasLiveTask
            || existingOwnerUserID != requestedOwnerUserID
    }
}

enum AgentRuntimePollingPolicy {
    static let minimumHeartbeatDelayMilliseconds: Int64 = 1_000
    static let maximumHeartbeatDelayMilliseconds: Int64 = 300_000
    static let idleHeartbeatDelayMilliseconds: Int64 = 1_800_000
    static let communicationRecoveryInterval: Duration = .seconds(30)
    static let executorRecoveryInterval: Duration = .seconds(30)
    static let minimumArtifactStorageDelayMilliseconds: Int64 = 1_000
    static let maximumArtifactStorageDelayMilliseconds: Int64 = 300_000
    static let idleArtifactStorageDelayMilliseconds: Int64 = 1_800_000

    static func shouldContinueDraining(processedCount: Int, batchSize: Int) -> Bool {
        batchSize > 0 && processedCount >= batchSize
    }

    static func heartbeatDelayMilliseconds(
        nextDueUnixMs: Int64?,
        nowUnixMs: Int64
    ) -> Int64 {
        // Profile saves, authentication changes and system wake all restart the coordinator.
        // With no scheduled heartbeat, this timer is only a crash-recovery safety net.
        guard let nextDueUnixMs else { return idleHeartbeatDelayMilliseconds }
        return min(
            maximumHeartbeatDelayMilliseconds,
            max(minimumHeartbeatDelayMilliseconds, nextDueUnixMs - nowUnixMs)
        )
    }

    static func artifactStorageDelayMilliseconds(
        nextDueUnixMs: Int64?,
        nowUnixMs: Int64
    ) -> Int64 {
        // Room/run changes wake storage immediately; nil means this is only a recovery sweep.
        guard let nextDueUnixMs else { return idleArtifactStorageDelayMilliseconds }
        return min(
            maximumArtifactStorageDelayMilliseconds,
            max(minimumArtifactStorageDelayMilliseconds, nextDueUnixMs - nowUnixMs)
        )
    }

    static func shouldWakeArtifactStorage(
        for changeKind: NativeAgentGroupChatChange.Kind
    ) -> Bool {
        switch changeKind {
        case .roomUpdated: true
        case .deliveryClaimed, .runUpdated: false
        }
    }

    static func shouldWakeCommunicationRecovery(
        for changeKind: NativeAgentGroupChatChange.Kind
    ) -> Bool {
        switch changeKind {
        case .roomUpdated: true
        // Model/tool checkpoints do not create communication work. Chat and Todo mutations
        // publish roomUpdated, while startup and the fallback timer reconcile missed signals.
        case .deliveryClaimed, .runUpdated: false
        }
    }

    static func shouldWakeExecutorRecovery(
        for changeKind: NativeAgentGroupChatChange.Kind
    ) -> Bool {
        switch changeKind {
        case .roomUpdated: true
        // A running Agent persists several checkpoints per model/tool turn. Those updates belong
        // to the live owner in this process and must not launch an interrupted-Run scan. Queue
        // mutations publish roomUpdated; startup and the fallback timer cover crash recovery.
        case .deliveryClaimed, .runUpdated: false
        }
    }
}
