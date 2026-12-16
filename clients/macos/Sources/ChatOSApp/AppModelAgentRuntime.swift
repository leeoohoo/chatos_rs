import ChatOSConnector
import Foundation

@MainActor
extension AppModel {
    func ensureAgentRuntimeCoordinators() {
        if agentRuntimeCoordinator.needsRestart {
            restartAgentHeartbeatCoordinator()
        }
    }

    func restartAgentHeartbeatCoordinator() {
        agentRuntimeCoordinator.restart(
            ownerUserID: authenticatedUserID, service: agentGroupChatService,
            scheduler: agentGroupChatScheduler, directTasks: directProjectTasks, hub: localAgentEventHub
        )
    }

    func ensureAgentArtifactStorageCoordinator() {
        artifactStorageCoordinator.start(
            ownerUserID: authenticatedUserID, service: agentGroupChatService, forceRestart: false
        )
    }

    func restartAgentArtifactStorageCoordinator() {
        artifactStorageCoordinator.start(
            ownerUserID: authenticatedUserID, service: agentGroupChatService, forceRestart: true
        )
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
