import ChatOSCore
import Foundation
import Observation

/// Account-bound process tasks and their observable state share one generation.
@MainActor
@Observable
final class AgentHostLifecycleCoordinator {
    private(set) var runtimeState = LocalAgentRuntimeState()
    private(set) var workspaceOwnerUserID: String?
    private(set) var lastError: String?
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
    private var hostExited = false

    func bind(ownerUserID: String, accountGeneration: UInt64) {
        cancelProbes()
        resetRestarts()
        resetBootstrap()
        hostExited = false
        owner = ownerUserID
        self.accountGeneration = accountGeneration
    }

    func accepts(_ ownerUserID: String, generation: UInt64) -> Bool {
        owner == ownerUserID && self.generation == generation && !hostExited
    }

    // Reuse a launch already restoring this account, including long migrations.
    func beginLaunch(ownerUserID: String, afterSystemWake: Bool = false) -> UInt64? {
        guard owner == ownerUserID, launchTask == nil else { return nil }
        cancelProbes()
        // A wake can reset backoff only when it actually starts a replacement.
        if afterSystemWake {
            resetRestarts()
        } else {
            restartTask?.cancel()
            restartTask = nil
            recovery.cancelRestart()
        }
        resetBootstrap()
        generation &+= 1
        hostExited = false
        workspaceOwnerUserID = nil
        lastError = nil
        runtimeState.beginLaunch(ownerUserID: ownerUserID, generation: generation)
        return generation
    }

    func transition(
        _ step: LocalAgentHostLaunchTransition, ownerUserID: String, generation: UInt64
    ) throws {
        guard !Task.isCancelled, accepts(ownerUserID, generation: generation) else {
            throw CancellationError()
        }
        switch step {
        case .handshaking:
            runtimeState.beginHandshake(ownerUserID: ownerUserID, generation: generation)
        case .synchronizing:
            runtimeState.beginSynchronization(ownerUserID: ownerUserID, generation: generation)
        case .restoredServicesReady:
            runtimeState.becomeReady(ownerUserID: ownerUserID, generation: generation)
            lastError = nil
        case .workspaceReady:
            workspaceOwnerUserID = ownerUserID
        }
    }

    func fail(_ message: String, ownerUserID: String, generation: UInt64) {
        guard accepts(ownerUserID, generation: generation) else { return }
        lastError = message
        runtimeState.becomeDegraded(ownerUserID: ownerUserID, generation: generation, errorMessage: message)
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
        runtimeState.stop(generation: generation)
        lastError = nil
        workspaceOwnerUserID = nil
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

    private func resetRestarts() {
        recovery.resetRestarts()
        restartTask?.cancel()
        restartTask = nil
    }

    @discardableResult
    func checkHealth(
        probe: @escaping @MainActor () async -> Bool,
        restart: @escaping @MainActor (String) -> Void
    ) -> Task<Void, Never>? {
        guard let owner, !hostExited, healthTask == nil, launchTask == nil,
              !recovery.hasExhaustedRestarts else { return nil }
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

    @discardableResult
    func scheduleRestart(restart: @escaping @MainActor (String) -> Void) -> Restart {
        guard let owner, !hostExited else { return .ignored }
        // The old process can no longer become ready. Invalidate in-flight
        // callbacks before they can reset the retry budget or publish readiness.
        cancelProbes()
        resetBootstrap()
        workspaceOwnerUserID = nil
        // Even when the budget is exhausted, late launch callbacks stay invalid.
        defer { hostExited = true }
        guard let plan = recovery.scheduleRestart(
            ownerUserID: owner, accountGeneration: accountGeneration, lifecycleGeneration: generation
        ) else {
            guard recovery.hasExhaustedRestarts else { return .ignored }
            let message = NSLocalizedString("任务服务多次启动失败，联系人和项目暂时无法加载。请重新打开应用；若仍失败，请查看诊断日志。", comment: "Local task service failed to recover")
            fail(message, ownerUserID: owner, generation: generation)
            return .exhausted
        }
        runtimeState.scheduleRestart(
            ownerUserID: owner, generation: generation, attempt: plan.token.attempt, errorMessage: lastError
        )
        restartTask = Task { [weak self, launchTask] in
            do { try await Task.sleep(for: plan.delay) } catch { return }
            // beginLaunch coalesces an active launch. Wait for the previous
            // operation to settle or it could absorb the only recovery signal.
            await launchTask?.value
            guard !Task.isCancelled, let self,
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
        guard owner == ownerUserID, !hostExited else { return nil }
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
            if let failure {
                if runtimeState.isReady(for: ownerUserID) {
                    // A failed gateway refresh must not discard restored local services.
                    lastError = failure.localizedDescription
                } else {
                    fail(failure.localizedDescription, ownerUserID: ownerUserID, generation: token.lifecycleGeneration)
                }
            } else {
                runtimeState.becomeReady(ownerUserID: ownerUserID, generation: token.lifecycleGeneration)
                lastError = nil
                configured = true
                resetRestarts()
            }
            completion(token, failure)
        }
        bootstrapTask = task
        return task
    }
}
