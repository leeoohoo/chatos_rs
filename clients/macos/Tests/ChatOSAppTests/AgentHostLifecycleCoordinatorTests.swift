import ChatOSCore
import Testing
@testable import ChatOSApp

@MainActor
struct AgentHostLifecycleCoordinatorTests {
    @Test func exitDuringBootstrapCannotBeOverwrittenByLateSuccess() async throws {
        let lifecycle = AgentHostLifecycleCoordinator()
        lifecycle.bind(ownerUserID: "a", accountGeneration: 1)
        _ = try #require(lifecycle.beginLaunch(ownerUserID: "a"))
        let gate = LoadTestGate()
        var completed = false
        let task = lifecycle.configure(ownerUserID: "a", force: false) { _ in
            await gate.wait()
        } completion: { _, _ in completed = true }
        await gate.started()
        var restarts = [String]()
        lifecycle.scheduleRestart { restarts.append($0) }
        gate.release()
        await task?.value
        #expect(!completed)
        #expect(lifecycle.runtimeState.phase == .restarting)
        let probe = lifecycle.checkHealth(probe: { false }) { restarts.append($0) }
        #expect(probe == nil)
        await probe?.value
        try await Task.sleep(for: .milliseconds(400))
        #expect(restarts == ["a"])
        lifecycle.stop {}
    }

    @Test func exitDuringSlowLaunchKeepsOneRestartUntilLaunchFinishes() async throws {
        let lifecycle = AgentHostLifecycleCoordinator()
        lifecycle.bind(ownerUserID: "a", accountGeneration: 1)
        let first = try #require(lifecycle.beginLaunch(ownerUserID: "a"))
        let gate = LoadTestGate()
        let launch = lifecycle.launch(generation: first) { await gate.wait() }
        await gate.started()
        var attempts = 0
        var next: UInt64?
        lifecycle.scheduleRestart { owner in
            attempts += 1
            next = lifecycle.beginLaunch(ownerUserID: owner)
        }
        lifecycle.scheduleRestart { _ in Issue.record("duplicate recovery") }
        // A system wake should reuse the in-flight launch without cancelling its pending recovery.
        #expect(lifecycle.beginLaunch(ownerUserID: "a", afterSystemWake: true) == nil)
        #expect(!lifecycle.accepts("a", generation: first))
        try await Task.sleep(for: .milliseconds(400))
        #expect(attempts == 0)
        gate.release()
        await launch.value
        for _ in 0..<50 where attempts == 0 { try await Task.sleep(for: .milliseconds(10)) }
        #expect(attempts == 1)
        #expect(next == first + 1)
        lifecycle.stop {}
    }

    @Test func exhaustedRecoveryRejectsLateReadyUntilANewLaunch() throws {
        let lifecycle = AgentHostLifecycleCoordinator()
        lifecycle.bind(ownerUserID: "a", accountGeneration: 1)
        // Advance through the retry budget without waiting for the backoff timers.
        for attempt in 1...5 {
            _ = try #require(lifecycle.beginLaunch(ownerUserID: "a"))
            guard case .scheduled(let scheduled) = lifecycle.scheduleRestart(restart: { _ in }) else {
                Issue.record("expected a restart plan")
                return
            }
            #expect(scheduled == attempt)
        }
        let last = try #require(lifecycle.beginLaunch(ownerUserID: "a"))
        guard case .exhausted = lifecycle.scheduleRestart(restart: { _ in }) else {
            Issue.record("restart budget was not enforced")
            return
        }
        #expect(throws: CancellationError.self) {
            try lifecycle.transition(.restoredServicesReady, ownerUserID: "a", generation: last)
        }
        #expect(lifecycle.runtimeState.phase == .degraded)
        let bootstrap = lifecycle.configure(ownerUserID: "a", force: true, operation: { _ in }) { _, _ in }
        #expect(bootstrap == nil)
        let fresh = try #require(lifecycle.beginLaunch(ownerUserID: "a", afterSystemWake: true))
        try lifecycle.transition(.restoredServicesReady, ownerUserID: "a", generation: fresh)
        #expect(lifecycle.runtimeState.isReady(for: "a"))
        lifecycle.stop {}
    }

    @Test func lateTransitionsAndFailuresCannotChangeTheNewOwner() throws {
        let lifecycle = AgentHostLifecycleCoordinator()
        lifecycle.bind(ownerUserID: "a", accountGeneration: 1)
        let first = try #require(lifecycle.beginLaunch(ownerUserID: "a"))
        try lifecycle.transition(.workspaceReady, ownerUserID: "a", generation: first)
        #expect(lifecycle.workspaceOwnerUserID == "a")
        lifecycle.stop {}
        #expect(lifecycle.runtimeState.phase == .stopped)
        #expect(lifecycle.workspaceOwnerUserID == nil)
        lifecycle.bind(ownerUserID: "b", accountGeneration: 2)
        let second = try #require(lifecycle.beginLaunch(ownerUserID: "b"))
        #expect(throws: CancellationError.self) {
            try lifecycle.transition(.workspaceReady, ownerUserID: "a", generation: first)
        }
        lifecycle.fail("old", ownerUserID: "a", generation: first)
        #expect(lifecycle.lastError == nil)
        #expect(lifecycle.workspaceOwnerUserID == nil)
        #expect(lifecycle.runtimeState.phase == .launching)
        try lifecycle.transition(.restoredServicesReady, ownerUserID: "b", generation: second)
        #expect(lifecycle.runtimeState.isReady(for: "b"))
    }

    @Test func launchIsSharedAndShutdownPrecedesNextAccount() async throws {
        let lifecycle = AgentHostLifecycleCoordinator()
        var events: [String] = []
        lifecycle.bind(ownerUserID: "a", accountGeneration: 1)
        let first = try #require(lifecycle.beginLaunch(ownerUserID: "a"))
        let gate = LoadTestGate()
        lifecycle.launch(generation: first) {
            await gate.wait()
            events.append("finish a")
        }
        await gate.started()
        #expect(lifecycle.beginLaunch(ownerUserID: "a") == nil)
        lifecycle.stop { events.append("shutdown a") }
        lifecycle.bind(ownerUserID: "b", accountGeneration: 2)
        let second = try #require(lifecycle.beginLaunch(ownerUserID: "b"))
        let launch = lifecycle.launch(generation: second) { events.append("launch b") }
        #expect(!lifecycle.accepts("a", generation: first))
        gate.release()
        await launch.value
        #expect(events == ["finish a", "shutdown a", "launch b"])
    }

    @Test func delayedHealthProbeCannotRestartAnotherAccount() async throws {
        let lifecycle = AgentHostLifecycleCoordinator()
        lifecycle.bind(ownerUserID: "a", accountGeneration: 1)
        let gate = LoadTestGate()
        var restarts: [String] = []
        let task = lifecycle.checkHealth(probe: {
            await gate.wait()
            return false
        }, restart: { restarts.append($0) })
        let probe = try #require(task)
        await gate.started()
        lifecycle.stop {}
        lifecycle.bind(ownerUserID: "b", accountGeneration: 2)
        gate.release()
        await probe.value
        await lifecycle.checkHealth(probe: { false }, restart: { restarts.append($0) })?.value
        #expect(restarts == ["b"])
    }

    @Test func replacementBootstrapIgnoresLateResultAndCoalescesRefresh() async throws {
        let lifecycle = AgentHostLifecycleCoordinator()
        lifecycle.bind(ownerUserID: "a", accountGeneration: 1)
        let gate = LoadTestGate()
        var results: [String] = []
        let first = lifecycle.configure(ownerUserID: "a", force: false) { _ in
            await gate.wait()
        } completion: { _, _ in results.append("old") }
        _ = try #require(first)
        await gate.started()
        let forced = lifecycle.configure(ownerUserID: "a", force: true) { _ in
        } completion: { _, _ in results.append("new") }
        gate.release()
        await forced?.value
        let duplicate = lifecycle.configure(ownerUserID: "a", force: false) { _ in
        } completion: { _, _ in results.append("duplicate") }
        #expect(duplicate == nil)
        #expect(results == ["new"])
    }
}

@MainActor
struct AccountLoadCoordinatorTests {
    @Test func lateResultCannotOverwriteNewAccount() async {
        let loader = AccountLoadCoordinator(PluginApplicationsLoadState())
        let gate = LoadTestGate()
        var values: [String] = []
        let first = loader.load(ownerUserID: "a", accountGeneration: 1) { _ in
            await gate.wait()
            return "old"
        } completion: { result in
            if let value = try? result.get() { values.append(value) }
        }
        await gate.started()
        await loader.load(ownerUserID: "b", accountGeneration: 2) { _ in
            "new"
        } completion: { result in
            if let value = try? result.get() { values.append(value) }
        }.value
        gate.release()
        await first.value
        #expect(values == ["new"])
    }

    @Test func stopInvalidatesIntermediateWorkspaceUpdates() async throws {
        let loader = AccountLoadCoordinator(WorkspaceLoadState())
        let gate = LoadTestGate()
        var pending: WorkspaceLoadToken?
        let first = loader.load(ownerUserID: "a", accountGeneration: 1) { token in
            pending = token
            await gate.wait()
        } completion: { _ in
            Issue.record("Stopped workspace load delivered a result")
        }
        await gate.started()
        let token = try #require(pending)
        #expect(loader.accepts(token, ownerUserID: "a", accountGeneration: 1))
        loader.stop()
        #expect(!loader.accepts(token, ownerUserID: "a", accountGeneration: 1))
        gate.release()
        await first.value
    }
}

@MainActor
private final class LoadTestGate {
    private var waiter: CheckedContinuation<Void, Never>?
    private var pending: CheckedContinuation<Void, Never>?

    func started() async {
        if pending == nil {
            await withCheckedContinuation { waiter = $0 }
        }
    }

    func wait() async {
        await withCheckedContinuation { continuation in
            pending = continuation
            waiter?.resume()
            waiter = nil
        }
    }

    func release() {
        pending?.resume()
        pending = nil
    }
}
