@testable import ChatOSConnector
import ChatOSCore
import Foundation
import XCTest

extension NativeLocalAgentPlatformToolWorkerTests {
    func testTypedClientLeavesToolOwnershipToTheHostRoute() async throws {
        let host = PlatformToolHostStub(mode: .idle)
        let client = NativeLocalAgentToolClient(host: host)
        let claim = try await client.claimNext(
            ownerUserID: "user-1",
            workerID: "worker-1",
            excludeToolNames: ["another_reserved_tool"]
        )
        XCTAssertNil(claim)
        let command = try await host.lastCommand()
        guard case let .array(excluded)? = command["exclude_tool_names"] else {
            return XCTFail("missing exclude_tool_names")
        }
        let names = excluded.compactMap { value -> String? in
            guard case let .string(name) = value else { return nil }
            return name
        }
        XCTAssertEqual(names, ["another_reserved_tool"])
    }

    func testTypedClientRenewsExactClaimIdentity() async throws {
        let host = PlatformToolHostStub(mode: .renewingClaim(renewalAccepted: true))
        let client = NativeLocalAgentToolClient(host: host)
        let claimed = try await client.claimNext(
            ownerUserID: "user-1",
            workerID: "worker-1",
            leaseDurationMilliseconds: 1_000
        )
        let claim = try XCTUnwrap(claimed)

        let renewed = try await client.renew(
            ownerUserID: "user-1",
            claim: claim,
            leaseDurationMilliseconds: 2_000
        )
        XCTAssertTrue(renewed)
        let command = try await host.lastCommand()
        XCTAssertEqual(command["type"], .string("renew_tool_claim"))
        XCTAssertEqual(command["owner_user_id"], .string("user-1"))
        XCTAssertEqual(command["invocation_id"], .string("invocation-1"))
        XCTAssertEqual(command["claim_token"], .string("claim-token-1"))
        XCTAssertEqual(command["expected_version"], .number(2))
        XCTAssertEqual(command["lease_duration_ms"], .number(2_000))
    }

    func testTypedClientListsAndDecidesDurableToolApproval() async throws {
        let host = PlatformToolHostStub(mode: .onePendingApproval)
        let client = NativeLocalAgentToolClient(host: host)

        let pending = try await client.pendingApprovals(ownerUserID: "user-1", limit: 1)
        let invocation = try XCTUnwrap(pending.first)
        XCTAssertEqual(invocation.toolName, "commit_edit_session")
        XCTAssertEqual(invocation.approvalStatus, "pending")

        let result = try await client.decideApproval(
            ownerUserID: "user-1",
            invocation: invocation,
            approve: true,
            decidedBy: "macos-local-approval",
            reason: "Approved in the local client."
        )
        XCTAssertEqual(result.invocation.approvalStatus, "approved")
        let command = try await host.lastCommand()
        XCTAssertEqual(command["type"], .string("decide_tool_approval"))
        XCTAssertEqual(command["expected_version"], .number(2))
        XCTAssertEqual(command["decision"], .string("approve"))
    }

    func testWorkerCommitsSideEffectingExecutionErrorAsNeedsReview() async throws {
        let host = PlatformToolHostStub(mode: .oneSideEffectingClaim)
        let worker = NativeLocalAgentPlatformToolWorker(
            client: .init(host: host),
            executor: FailingPlatformToolExecutor(),
            workerID: "worker-1"
        )
        await worker.configure(ownerUserID: "user-1")

        var outcomeType: LocalAgentJSONValue?
        for _ in 0..<100 where outcomeType == nil {
            outcomeType = try await host.committedOutcomeType()
            if outcomeType == nil {
                try await Task.sleep(for: .milliseconds(10))
            }
        }
        XCTAssertEqual(outcomeType, .string("needs_review"))
        await worker.reset()
    }

    func testWorkerReturnsRecoverableSideEffectingValidationErrorToModel() async throws {
        let host = PlatformToolHostStub(mode: .oneSideEffectingClaim)
        let worker = NativeLocalAgentPlatformToolWorker(
            client: .init(host: host),
            executor: RecoverablePlatformToolExecutor(),
            workerID: "worker-1"
        )
        await worker.configure(ownerUserID: "user-1")

        var outcomeType: LocalAgentJSONValue?
        for _ in 0..<100 where outcomeType == nil {
            outcomeType = try await host.committedOutcomeType()
            if outcomeType == nil {
                try await Task.sleep(for: .milliseconds(10))
            }
        }
        XCTAssertEqual(outcomeType, .string("failed"))
        await worker.reset()
    }

    func testWorkerReturnsPluginInstallerIntentErrorToModel() async throws {
        let host = PlatformToolHostStub(mode: .oneSideEffectingClaim)
        let worker = NativeLocalAgentPlatformToolWorker(
            client: .init(host: host),
            executor: PluginInstallerIntentFailingPlatformToolExecutor(),
            workerID: "worker-1"
        )
        await worker.configure(ownerUserID: "user-1")

        var outcome: [String: LocalAgentJSONValue]?
        for _ in 0..<100 where outcome == nil {
            outcome = try await host.committedOutcome()
            if outcome == nil {
                try await Task.sleep(for: .milliseconds(10))
            }
        }
        XCTAssertEqual(outcome?["type"], .string("failed"))
        XCTAssertEqual(
            outcome?["error"],
            .string("当前用户消息没有明确授权安装；可以继续检查或比较，但不能安装")
        )
        await worker.reset()
    }

    func testWorkerCommitsSharedPreflightDenialWithoutExecutingNativeTool() async throws {
        let host = PlatformToolHostStub(mode: .preflightDeniedClaim)
        let executor = CountingPlatformToolExecutor()
        let worker = NativeLocalAgentPlatformToolWorker(
            client: .init(host: host),
            executor: executor,
            workerID: "worker-1"
        )
        await worker.configure(ownerUserID: "user-1")

        var outcomeType: LocalAgentJSONValue?
        for _ in 0..<100 where outcomeType == nil {
            outcomeType = try await host.committedOutcomeType()
            if outcomeType == nil {
                try await Task.sleep(for: .milliseconds(10))
            }
        }
        XCTAssertEqual(outcomeType, .string("failed"))
        let executionCount = await executor.executionCount()
        XCTAssertEqual(executionCount, 0)
        await worker.reset()
    }

    func testWorkerRenewsLongRunningClaimUntilCommit() async throws {
        let host = PlatformToolHostStub(mode: .renewingClaim(renewalAccepted: true))
        let executor = DelayedPlatformToolExecutor(delay: .milliseconds(350))
        let worker = NativeLocalAgentPlatformToolWorker(
            client: .init(host: host),
            executor: executor,
            workerID: "worker-1",
            claimLeaseDurationMilliseconds: 1_000,
            claimHeartbeatInterval: .milliseconds(50)
        )
        await worker.configure(ownerUserID: "user-1")

        for _ in 0..<200 {
            if await host.commitCount() > 0 { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let commits = await host.commitCount()
        let renewals = await host.renewalCount()
        XCTAssertEqual(commits, 1)
        XCTAssertGreaterThanOrEqual(renewals, 2)
        await worker.reset()
    }

    func testWorkerRetriesTransientRenewalFailuresBeforeLeaseExpiry() async throws {
        let host = PlatformToolHostStub(mode: .renewingClaimAfterTransientFailures(2))
        let executor = DelayedPlatformToolExecutor(delay: .milliseconds(700))
        let worker = NativeLocalAgentPlatformToolWorker(
            client: .init(host: host),
            executor: executor,
            workerID: "worker-1",
            claimLeaseDurationMilliseconds: 1_000,
            claimHeartbeatInterval: .milliseconds(50)
        )
        await worker.configure(ownerUserID: "user-1")

        for _ in 0..<200 {
            if await host.commitCount() > 0 { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let commits = await host.commitCount()
        let renewals = await host.renewalCount()
        XCTAssertEqual(commits, 1)
        XCTAssertGreaterThanOrEqual(renewals, 3)
        await worker.reset()
    }

    func testWorkerDoesNotCommitAfterClaimRenewalIsRejected() async throws {
        let host = PlatformToolHostStub(mode: .renewingClaim(renewalAccepted: false))
        let executor = DelayedPlatformToolExecutor(delay: .seconds(2))
        let worker = NativeLocalAgentPlatformToolWorker(
            client: .init(host: host),
            executor: executor,
            workerID: "worker-1",
            claimLeaseDurationMilliseconds: 1_000,
            claimHeartbeatInterval: .milliseconds(25)
        )
        await worker.configure(ownerUserID: "user-1")

        for _ in 0..<100 {
            if await host.renewalCount() > 0 { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        try await Task.sleep(for: .milliseconds(100))
        let renewals = await host.renewalCount()
        let commits = await host.commitCount()
        let cancelled = await executor.wasCancelled()
        XCTAssertEqual(renewals, 1)
        XCTAssertEqual(commits, 0)
        XCTAssertTrue(cancelled)
        await worker.reset()
    }

    func testWorkerResetStopsClaimHeartbeat() async throws {
        let host = PlatformToolHostStub(mode: .renewingClaim(renewalAccepted: true))
        let executor = DelayedPlatformToolExecutor(delay: .seconds(2))
        let worker = NativeLocalAgentPlatformToolWorker(
            client: .init(host: host),
            executor: executor,
            workerID: "worker-1",
            claimLeaseDurationMilliseconds: 1_000,
            claimHeartbeatInterval: .milliseconds(25)
        )
        await worker.configure(ownerUserID: "user-1")

        for _ in 0..<100 {
            if await host.renewalCount() >= 2 { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        await worker.reset()
        let countAfterReset = await host.renewalCount()
        try await Task.sleep(for: .milliseconds(100))
        let finalRenewalCount = await host.renewalCount()
        let commits = await host.commitCount()
        XCTAssertEqual(finalRenewalCount, countAfterReset)
        XCTAssertEqual(commits, 0)
    }
}
