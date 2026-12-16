import ChatOSCore
import Foundation

/// Owns process lifetimes and account-scoped work. AppModel publishes UI state
/// and supplies the concrete service adapters.
@MainActor
final class AgentHostLifecycleCoordinator {
    private(set) var generation: UInt64 = 0
    private var owner: String?
    private var accountGeneration: UInt64 = 0
    private var launchTask: Task<Void, Never>?
    private var shutdownTask: Task<Void, Never>?
    private var healthTask: Task<Void, Never>?
    private var restartTask: Task<Void, Never>?
    private var bootstrapTask: Task<Void, Never>?
    private var recovery = LocalAgentHostRecoveryState()
    private var bootstrap = LocalAgentControlPlaneBootstrapState()
    private var configured = false

    func bind(ownerUserID: String, accountGeneration: UInt64) {
        cancelProbes()
        resetRestarts()
        resetBootstrap()
        owner = ownerUserID
        self.accountGeneration = accountGeneration
    }

    func accepts(_ ownerUserID: String, generation: UInt64) -> Bool {
        owner == ownerUserID && self.generation == generation
    }

    // Reuse a launch already restoring this account, including long migrations.
    func beginLaunch(ownerUserID: String) -> UInt64? {
        guard owner == ownerUserID, launchTask == nil else { return nil }
        cancelProbes()
        restartTask?.cancel()
        restartTask = nil
        recovery.cancelRestart()
        resetBootstrap()
        generation &+= 1
        return generation
    }

    @discardableResult
    func launch(
        generation: UInt64,
        operation: @escaping @MainActor () async -> Void
    ) -> Task<Void, Never> {
        let task = Task { [weak self, shutdownTask] in
            await shutdownTask?.value
            guard !Task.isCancelled, self?.generation == generation else { return }
            await operation()
            if self?.generation == generation { self?.launchTask = nil }
        }
        launchTask = task
        return task
    }

    func stop(shutdown: @escaping @MainActor () async -> Void) {
        let pendingBootstrap = bootstrapTask
        owner = nil
        generation &+= 1
        cancelProbes()
        resetRestarts()
        resetBootstrap()
        launchTask?.cancel()
        // New sessions wait for all earlier shutdown stages, even after
        // multiple sign-out events. Never cancel a pending teardown.
        shutdownTask = Task { [shutdownTask, launchTask] in
            await shutdownTask?.value
            await launchTask?.value
            await pendingBootstrap?.value
            await shutdown()
        }
        launchTask = nil
    }

    private func cancelProbes() {
        recovery.cancelHealthCheck()
        healthTask?.cancel()
        healthTask = nil
    }

    func resetRestarts() {
        recovery.resetRestarts()
        restartTask?.cancel()
        restartTask = nil
    }

    @discardableResult
    func checkHealth(
        probe: @escaping @MainActor () async -> Bool,
        restart: @escaping @MainActor (String) -> Void
    ) -> Task<Void, Never>? {
        guard let owner, healthTask == nil, launchTask == nil else { return nil }
        let token = recovery.beginHealthCheck(
            ownerUserID: owner, accountGeneration: accountGeneration, lifecycleGeneration: generation
        )
        let task = Task { [weak self] in
            let running = await probe()
            guard !Task.isCancelled, let self,
                  recovery.acceptsHealthCheck(token, ownerUserID: self.owner,
                      accountGeneration: accountGeneration, lifecycleGeneration: generation),
                  recovery.finishHealthCheck(token) else { return }
            healthTask = nil
            if !running {
                resetRestarts()
                restart(owner)
            }
        }
        healthTask = task
        return task
    }

    enum Restart {
        case ignored, exhausted, scheduled(Int)
    }

    func scheduleRestart(restart: @escaping @MainActor (String) -> Void) -> Restart {
        guard let owner, restartTask == nil else { return .ignored }
        guard let plan = recovery.scheduleRestart(
            ownerUserID: owner, accountGeneration: accountGeneration, lifecycleGeneration: generation
        ) else { return recovery.hasExhaustedRestarts ? .exhausted : .ignored }
        restartTask = Task { [weak self] in
            do { try await Task.sleep(for: plan.delay) } catch { return }
            guard let self,
                  recovery.acceptsRestart(plan.token, ownerUserID: self.owner,
                      accountGeneration: accountGeneration, lifecycleGeneration: generation),
                  recovery.finishRestart(plan.token) else { return }
            restartTask = nil
            restart(owner)
        }
        return .scheduled(plan.token.attempt)
    }

    private func resetBootstrap() {
        configured = false
        bootstrap.reset()
        bootstrapTask?.cancel()
        bootstrapTask = nil
    }

    func accepts(_ token: LocalAgentControlPlaneBootstrapToken) -> Bool {
        bootstrap.accepts(token, ownerUserID: owner, accountGeneration: accountGeneration,
                          lifecycleGeneration: generation)
    }

    @discardableResult
    func configure(
        ownerUserID: String, force: Bool,
        operation: @escaping @MainActor (LocalAgentControlPlaneBootstrapToken) async throws -> Void,
        completion: @escaping @MainActor (LocalAgentControlPlaneBootstrapToken, Error?) -> Void
    ) -> Task<Void, Never>? {
        guard owner == ownerUserID else { return nil }
        let previous = bootstrapTask
        if force { resetBootstrap() }
        guard !configured, bootstrapTask == nil else { return nil }
        let token = bootstrap.begin(
            ownerUserID: ownerUserID, accountGeneration: accountGeneration, lifecycleGeneration: generation
        )
        let task = Task { [weak self, shutdownTask, launchTask] in
            await shutdownTask?.value
            await launchTask?.value
            await previous?.value
            guard !Task.isCancelled, self?.accepts(token) == true else { return }
            let failure: Error?
            do {
                try await operation(token)
                failure = nil
            } catch {
                failure = error
            }
            guard let self, accepts(token), bootstrap.finish(token) else { return }
            bootstrapTask = nil
            if failure is CancellationError { return }
            if failure == nil {
                configured = true
                resetRestarts()
            }
            completion(token, failure)
        }
        bootstrapTask = task
        return task
    }
}
