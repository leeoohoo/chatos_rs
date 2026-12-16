import ChatOSConnector
import Foundation

@MainActor
final class ConnectorLifecycleCoordinator {
    private var recoveryTask: Task<Void, Never>?
    private var sleepPreparationTask: Task<Void, Never>?
    private var sleepPreparationGeneration: UInt64 = 0
    private var recoveryGeneration: UInt64 = 0
    private var lastRecoveryDate: Date?

    func stop() {
        recoveryGeneration &+= 1
        recoveryTask?.cancel()
        recoveryTask = nil
        lastRecoveryDate = nil
        cancelSleepPreparation()
    }

    private func cancelSleepPreparation() {
        sleepPreparationGeneration &+= 1
        sleepPreparationTask?.cancel()
        sleepPreparationTask = nil
    }

    func recover(
        service: NativeLocalConnectorService,
        forceReconnect: Bool,
        refreshStatus: @escaping @MainActor () -> Void
    ) {
        cancelSleepPreparation()
        let now = Date()
        let secondsSinceLastRecovery = lastRecoveryDate.map {
            now.timeIntervalSince($0)
        }
        let hasLiveTask = recoveryTask.map { !$0.isCancelled } ?? false
        guard LocalConnectorRecoveryPolicy.shouldStart(
            forceReconnect: forceReconnect,
            hasLiveTask: hasLiveTask,
            secondsSinceLastRecovery: secondsSinceLastRecovery
        ) else { return }

        recoveryTask?.cancel()
        recoveryGeneration += 1
        let generation = recoveryGeneration
        lastRecoveryDate = now
        recoveryTask = Task { [weak self] in
            await service.recoverGatewayConnection(forceReconnect: forceReconnect)
            do {
                try await Task.sleep(for: .milliseconds(500))
            } catch {
                guard self?.recoveryGeneration == generation else { return }
                self?.recoveryTask = nil
                return
            }
            guard !Task.isCancelled,
                  self?.recoveryGeneration == generation else { return }
            refreshStatus()
            self?.recoveryTask = nil
        }
    }

    func prepareForSleep(service: NativeLocalConnectorService) {
        sleepPreparationTask?.cancel()
        sleepPreparationGeneration &+= 1
        let generation = sleepPreparationGeneration
        sleepPreparationTask = Task { [weak self] in
            await service.prepareForSystemSleep()
            guard !Task.isCancelled,
                  let self,
                  sleepPreparationGeneration == generation else { return }
            sleepPreparationTask = nil
        }
    }
}
