@testable import ChatOSConnector
import ChatOSCore
import Foundation
import XCTest

extension NativeLocalAgentPlatformToolWorkerTests {
    // A long fallback keeps the tests independent of poll jitter. A timeout
    // proves that the signal was lost instead of passing on the next tick.
    private func waitForWorker(_ condition: () async -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while !(await condition()) {
            guard ContinuousClock.now < deadline else { throw URLError(.timedOut) }
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    func testWakeInterruptsBothIdlePollsAndApprovalWakesClaimsWithoutAnEvent() async throws {
        let host = PlatformToolHostStub(mode: .eventDrivenClaim)
        let approvals = TestApprovals()
        let worker = NativeLocalAgentPlatformToolWorker(
            client: .init(host: host), executor: CountingPlatformToolExecutor(),
            approvalHandler: approvals, workerID: "worker-1", pollInterval: .seconds(30)
        )
        await worker.configure(ownerUserID: "user-1")
        try await waitForWorker { await approvals.lookups == 1 }
        try await waitForWorker { await host.claimAttemptCount() == 1 }
        await worker.wake()
        try await waitForWorker { await approvals.lookups == 2 }
        try await waitForWorker { await host.claimAttemptCount() == 2 }
        // No hub is installed. Approval writeback itself must wake the claim loop.
        await approvals.allowClaim(on: host)
        try await waitForWorker { await host.commitCount() == 1 }
        await worker.reset()
        let commits = await host.commitCount()
        XCTAssertEqual(commits, 1)
    }

    func testManyWakesDuringOneLookupCoalesceIntoOneAdditionalRead() async throws {
        let host = PlatformToolHostStub(mode: .idle)
        await host.holdClaims(true)
        let worker = NativeLocalAgentPlatformToolWorker(
            client: .init(host: host), executor: CountingPlatformToolExecutor(),
            pollInterval: .seconds(30)
        )
        await worker.configure(ownerUserID: "user-1")
        try await waitForWorker { await host.claimAttemptCount() == 1 }
        for _ in 0..<20 { await worker.wake() }
        await host.holdClaims(false)
        try await waitForWorker { await host.claimAttemptCount() >= 2 }
        await worker.reset()
        let reads = await host.claimAttemptCount()
        XCTAssertEqual(reads, 2)
    }

    func testReconcileAfterSubscriptionFindsClaimWithoutBatchEvent() async throws {
        let host = PlatformToolHostStub(mode: .eventDrivenClaim)
        await host.holdCursor(true)
        let hub = NativeLocalAgentEventHub(host: host)
        let worker = NativeLocalAgentPlatformToolWorker(
            client: .init(host: host), executor: CountingPlatformToolExecutor(),
            eventHub: hub, workerID: "worker-1", pollInterval: .seconds(30)
        )
        await worker.configure(ownerUserID: "user-1")
        try await waitForWorker { await host.claimAttemptCount() == 1 }
        await host.makeClaimAvailable()
        await host.holdCursor(false)
        try await waitForWorker { await host.commitCount() == 1 }
        await worker.reset()
        await hub.reset()
        let commits = await host.commitCount()
        XCTAssertEqual(commits, 1)
    }

    func testWakeDuringRefillFailureKeepsIndependentCommandsConcurrent() async throws {
        let host = PlatformToolHostStub(mode: .staggeredClaims)
        let executor = ConcurrentPlatformToolExecutor(target: 2)
        let worker = NativeLocalAgentPlatformToolWorker(
            client: .init(host: host), executor: executor, workerID: "worker-1",
            activityWindow: .milliseconds(10), pollInterval: .seconds(30), maximumConcurrentClaims: 2
        )
        await worker.configure(ownerUserID: "user-1")
        try await waitForWorker { await executor.startedCount() == 1 }
        try await waitForWorker { await host.claimAttemptCount() >= 2 }
        // Hold a refill across the end of the bootstrap window. The first
        // command cannot finish until an independent second claim starts.
        await host.holdClaims(true)
        await host.failNextRefill()
        await worker.wake()
        try await waitForWorker { await host.claimAttemptCount() >= 3 }
        try await Task.sleep(for: .milliseconds(25))
        await host.makeStaggeredClaimAvailable()
        await worker.wake()
        await host.holdClaims(false)
        try await waitForWorker { await host.commitCount() == 2 }
        await worker.reset()
        let started = await executor.startedCount()
        XCTAssertEqual(started, 2)
    }

    func testRefillFailureAfterPollDeadlineDoesNotCancelRunningCommand() async throws {
        let host = PlatformToolHostStub(mode: .oneSideEffectingClaim, toolName: "execute_command")
        await host.failNextRefill()
        let executor = DelayedPlatformToolExecutor(delay: .milliseconds(120))
        let worker = NativeLocalAgentPlatformToolWorker(
            client: .init(host: host), executor: executor, workerID: "worker-1",
            activityWindow: .zero, maximumConcurrentClaims: 2
        )
        await worker.configure(ownerUserID: "user-1")
        for _ in 0..<200 {
            if await host.commitCount() > 0 { break }
            if await executor.wasCancelled() { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        let attempts = await host.claimAttemptCount()
        let commits = await host.commitCount()
        let cancelled = await executor.wasCancelled()
        XCTAssertEqual(attempts, 2)
        XCTAssertEqual(commits, 1)
        XCTAssertFalse(cancelled)
        await worker.reset()
    }

    func testQuitWaitsForClaimResponseAndCommitsWithoutClaimingMoreWork() async throws {
        let host = PlatformToolHostStub(mode: .concurrentClaims(2), toolName: "execute_command")
        await host.holdClaims(true)
        let worker = NativeLocalAgentPlatformToolWorker(
            client: .init(host: host), executor: CountingPlatformToolExecutor(),
            workerID: "worker-1", maximumConcurrentClaims: 2
        )
        await worker.configure(ownerUserID: "user-1")
        for _ in 0..<200 {
            if await host.claimAttemptCount() == 1 { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        let drained = await worker.prepareForTermination(timeout: .zero)
        XCTAssertFalse(drained)
        await worker.wake()
        await host.holdClaims(false)
        let finished = await worker.prepareForTermination(timeout: .seconds(2))
        XCTAssertTrue(finished)
        let claims = await host.claimAttemptCount()
        let commits = await host.commitCount()
        XCTAssertEqual(claims, 1)
        XCTAssertEqual(commits, 1)
        await worker.reset()
    }

    func testRefreshThenQuitPreservesRunningCommandAndItsHeartbeat() async throws {
        let host = PlatformToolHostStub(mode: .concurrentClaims(2), toolName: "execute_command")
        let executor = DelayedPlatformToolExecutor(delay: .milliseconds(350))
        let worker = NativeLocalAgentPlatformToolWorker(
            client: .init(host: host), executor: executor, workerID: "worker-1",
            claimHeartbeatInterval: .milliseconds(15), maximumConcurrentClaims: 1
        )
        await worker.configure(ownerUserID: "user-1")
        for _ in 0..<200 {
            if await host.renewalCount() > 0 { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        let before = await host.renewalCount()
        XCTAssertGreaterThan(before, 0)
        try await worker.configure(ownerUserID: "user-1", externalMCPConfigs: [], refreshing: true)
        let finished = await worker.prepareForTermination(timeout: .seconds(2))
        XCTAssertTrue(finished)
        let after = await host.renewalCount()
        let cancelled = await executor.wasCancelled()
        let commits = await host.commitCount()
        let claims = await host.claimAttemptCount()
        XCTAssertGreaterThan(after, before)
        XCTAssertFalse(cancelled)
        XCTAssertEqual(commits, 1)
        XCTAssertEqual(claims, 1)
        await worker.reset()
    }

    func testRefreshCannotCarryRunningCommandIntoAnotherAccount() async throws {
        let host = PlatformToolHostStub(mode: .oneSideEffectingClaim, toolName: "execute_command")
        let executor = DelayedPlatformToolExecutor(delay: .seconds(4))
        let worker = NativeLocalAgentPlatformToolWorker(
            client: .init(host: host), executor: executor, workerID: "worker-1",
            claimHeartbeatInterval: .milliseconds(15)
        )
        await worker.configure(ownerUserID: "user-1")
        for _ in 0..<200 {
            if await host.renewalCount() > 0 { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        try await worker.configure(ownerUserID: "user-2", externalMCPConfigs: [], refreshing: true)
        let cancelled = await executor.wasCancelled()
        let commits = await host.commitCount()
        XCTAssertTrue(cancelled)
        XCTAssertEqual(commits, 0)
        await worker.reset()
    }

    func testWorkerKeepsMonitoringAfterBootstrapPollingBecomesIdle() async throws {
        let host = PlatformToolHostStub(mode: .eventDrivenClaim)
        let eventHub = NativeLocalAgentEventHub(host: host)
        let worker = NativeLocalAgentPlatformToolWorker(
            client: .init(host: host),
            executor: FailingPlatformToolExecutor(),
            eventHub: eventHub,
            workerID: "worker-1",
            activityWindow: .zero
        )
        await worker.configure(ownerUserID: "user-1")

        for _ in 0..<200 {
            if await host.commitCount() > 0 { break }
            try await Task.sleep(for: .milliseconds(10))
        }

        let commits = await host.commitCount()
        let eventListRequests = await host.eventListRequestCount()
        XCTAssertEqual(commits, 1)
        XCTAssertGreaterThan(eventListRequests, 0)
        await worker.reset()
    }

    func testWorkerReconcilesToolMaterializedShortlyAfterConfigure() async throws {
        let host = PlatformToolHostStub(mode: .delayedClaim(emptyAttempts: 2))
        let worker = NativeLocalAgentPlatformToolWorker(
            client: .init(host: host),
            executor: FailingPlatformToolExecutor(),
            workerID: "worker-1",
            activityWindow: .seconds(1)
        )
        await worker.configure(ownerUserID: "user-1")

        for _ in 0..<200 {
            if await host.commitCount() == 1 { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let commits = await host.commitCount()
        let attempts = await host.claimAttemptCount()
        XCTAssertEqual(commits, 1)
        XCTAssertGreaterThan(attempts, 2)
        await worker.reset()
    }

    func testWorkerStartsEventMonitoringAfterRecoveringPersistedWork() async throws {
        let host = PlatformToolHostStub(mode: .oneSideEffectingClaim)
        let eventHub = NativeLocalAgentEventHub(host: host)
        let worker = NativeLocalAgentPlatformToolWorker(
            client: .init(host: host),
            executor: FailingPlatformToolExecutor(),
            eventHub: eventHub,
            workerID: "worker-1"
        )
        await worker.configure(ownerUserID: "user-1")

        for _ in 0..<200 {
            if await host.commitCount() > 0,
               await host.eventListRequestCount() > 0 { break }
            try await Task.sleep(for: .milliseconds(10))
        }

        let commits = await host.commitCount()
        let eventListRequests = await host.eventListRequestCount()
        XCTAssertEqual(commits, 1)
        XCTAssertGreaterThan(eventListRequests, 0)
        await worker.reset()
    }

    func testWorkerWakesFromSharedToolBatchEvent() async throws {
        let host = PlatformToolHostStub(mode: .eventDrivenClaim)
        let eventHub = NativeLocalAgentEventHub(host: host)
        let worker = NativeLocalAgentPlatformToolWorker(
            client: .init(host: host),
            executor: FailingPlatformToolExecutor(),
            eventHub: eventHub,
            workerID: "worker-1",
            pollInterval: .seconds(30)
        )
        await worker.configure(ownerUserID: "user-1")
        await worker.wake()

        for _ in 0..<200 {
            if await host.commitCount() > 0 { break }
            try await Task.sleep(for: .milliseconds(10))
        }

        let commits = await host.commitCount()
        let claimAttempts = await host.claimAttemptCount()
        XCTAssertEqual(commits, 1)
        XCTAssertGreaterThanOrEqual(claimAttempts, 2)
        await worker.reset()
    }

    func testWorkerReleasesRunResourcesFromTerminalEvent() async throws {
        let host = PlatformToolHostStub(mode: .terminalEvent("run_succeeded"))
        let eventHub = NativeLocalAgentEventHub(host: host)
        let executor = RecordingPlatformToolExecutor()
        let worker = NativeLocalAgentPlatformToolWorker(
            client: .init(host: host),
            executor: executor,
            eventHub: eventHub,
            workerID: "worker-1",
            activityWindow: .milliseconds(50)
        )
        await worker.configure(ownerUserID: "user-1")
        await worker.wake()

        for _ in 0..<200 {
            if await executor.releasedRunIDs() == ["run-1"] { break }
            try await Task.sleep(for: .milliseconds(10))
        }

        let releasedRunIDs = await executor.releasedRunIDs()
        let commitCount = await host.commitCount()
        XCTAssertEqual(releasedRunIDs, ["run-1"])
        XCTAssertEqual(commitCount, 0)
        await worker.reset()
    }

    func testWorkerExecutesFourIndependentPlatformClaimsConcurrently() async throws {
        let host = PlatformToolHostStub(mode: .concurrentClaims(4))
        let executor = ConcurrentPlatformToolExecutor(target: 4)
        let worker = NativeLocalAgentPlatformToolWorker(
            client: .init(host: host),
            executor: executor,
            workerID: "worker-1",
            maximumConcurrentClaims: 4
        )
        await worker.configure(ownerUserID: "user-1")

        for _ in 0..<200 {
            if await executor.startedCount() == 4 { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let started = await executor.startedCount()
        XCTAssertEqual(started, 4)
        for _ in 0..<200 {
            if await host.commitCount() == 4 { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let commits = await host.commitCount()
        XCTAssertEqual(commits, 4)
        await worker.reset()
    }

    func testWorkerRefillsCapacityWhenClaimArrivesDuringLongRunningExecution() async throws {
        let host = PlatformToolHostStub(mode: .staggeredClaims)
        let executor = ConcurrentPlatformToolExecutor(target: 2)
        let worker = NativeLocalAgentPlatformToolWorker(
            client: .init(host: host),
            executor: executor,
            workerID: "worker-1",
            maximumConcurrentClaims: 2
        )
        await worker.configure(ownerUserID: "user-1")

        for _ in 0..<200 {
            if await executor.startedCount() == 1 { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let firstStartedCount = await executor.startedCount()
        XCTAssertEqual(firstStartedCount, 1)

        await host.makeStaggeredClaimAvailable()
        for _ in 0..<200 {
            if await executor.startedCount() == 2 { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let finalStartedCount = await executor.startedCount()
        XCTAssertEqual(finalStartedCount, 2)

        for _ in 0..<200 {
            if await host.commitCount() == 2 { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let commits = await host.commitCount()
        XCTAssertEqual(commits, 2)
        await worker.reset()
    }

    func testPlatformToolPollingPolicyUsesOnlyActionableEvents() {
        XCTAssertEqual(NativeLocalAgentPlatformToolPollingPolicy.activityWindow, .seconds(15))
        XCTAssertNil(NativeLocalAgentConcurrencyPolicy.validated(0))
        XCTAssertEqual(NativeLocalAgentConcurrencyPolicy.validated(7), 7)
        XCTAssertNil(NativeLocalAgentConcurrencyPolicy.validated(17))
        XCTAssertTrue(NativeLocalAgentPlatformToolPollingPolicy.shouldWake(forEventTypes: [
            "tool_batch_requested",
        ]))
        XCTAssertTrue(NativeLocalAgentPlatformToolPollingPolicy.shouldWake(forEventTypes: [
            "tool_invocation_approved",
        ]))
        XCTAssertTrue(NativeLocalAgentPlatformToolPollingPolicy.shouldWake(forEventTypes: [
            "tool_claim_expired_requeued",
        ]))
        XCTAssertFalse(NativeLocalAgentPlatformToolPollingPolicy.shouldWake(forEventTypes: [
            "tool_invocation_claimed",
            "tool_invocation_completed",
            "run_succeeded",
        ]))
        XCTAssertTrue(
            NativeLocalAgentPlatformToolPollingPolicy.shouldReleaseRunResources(
                forEventType: "run_succeeded"
            )
        )
        XCTAssertTrue(
            NativeLocalAgentPlatformToolPollingPolicy.shouldReleaseRunResources(
                forEventType: "run_failed"
            )
        )
        XCTAssertTrue(
            NativeLocalAgentPlatformToolPollingPolicy.shouldReleaseRunResources(
                forEventType: "run_cancelled"
            )
        )
        XCTAssertTrue(NativeLocalAgentPlatformToolPollingPolicy.shouldReleaseRunResources(
            forEventType: "iteration_limit_reached"
        ))
        for type in ["tool_invocation_completed", "run_needs_review", "tool_claim_expired_needs_review", "run_paused"] {
            XCTAssertFalse(NativeLocalAgentPlatformToolPollingPolicy.shouldReleaseRunResources(forEventType: type))
        }
    }
}

private actor TestApprovals: NativeLocalAgentToolApprovalHandling {
    private(set) var lookups = 0
    private var pending: PlatformToolHostStub?

    func resolveNextPending(ownerUserID: String) async throws -> Bool {
        lookups += 1
        guard lookups == 2 else { return false }
        while pending == nil { try await Task.sleep(for: .milliseconds(5)) }
        await pending?.makeClaimAvailable()
        return true
    }

    func allowClaim(on host: PlatformToolHostStub) { pending = host }
}
