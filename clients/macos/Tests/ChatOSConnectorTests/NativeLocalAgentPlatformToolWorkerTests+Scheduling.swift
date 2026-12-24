@testable import ChatOSConnector
import ChatOSCore
import Foundation
import XCTest

extension NativeLocalAgentPlatformToolWorkerTests {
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
            activityWindow: .milliseconds(20)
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
            activityWindow: .milliseconds(50)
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
        XCTAssertFalse(
            NativeLocalAgentPlatformToolPollingPolicy.shouldReleaseRunResources(
                forEventType: "tool_invocation_completed"
            )
        )
    }
}
