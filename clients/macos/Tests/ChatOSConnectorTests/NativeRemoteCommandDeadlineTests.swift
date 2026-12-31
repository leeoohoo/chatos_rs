@testable import ChatOSConnector
import ChatOSCore
import Foundation
import XCTest

final class NativeRemoteCommandDeadlineTests: XCTestCase {
    func testOnlyRemoteCommandsUseTheCommandBudget() async throws {
        XCTAssertEqual(NativeMCPRemoteConnectionController.commandTimeoutSeconds(nil), 20)
        XCTAssertEqual(NativeMCPRemoteConnectionController.commandTimeoutSeconds(.number(60)), 60)
        XCTAssertEqual(NativeMCPRemoteConnectionController.commandTimeoutSeconds(.number(0)), 1)
        XCTAssertEqual(NativeMCPRemoteConnectionController.commandTimeoutSeconds(.number(3600)), 120)
        for name in ["remote_connection_controller_run_command", "remote_connection_controller_upload_project_file",
                     "process_wait"] {
            let host = PlatformToolHostStub(mode: .oneSideEffectingClaim, toolName: name)
            let claim = try await NativeLocalAgentToolClient(host: host).claimNext(
                ownerUserID: "user-1", workerID: "worker-1"
            )
            let deadline = NativeRemoteCommandDeadline.forInvocation(try XCTUnwrap(claim).invocation)
            if name == "remote_connection_controller_run_command" {
                XCTAssertEqual(deadline?.duration, .seconds(30))
            } else {
                XCTAssertNil(deadline)
            }
        }
    }

    func testStalledCommandDoesNotKeepRenewingOrReportSuccess() async {
        let start = ContinuousClock.now
        let deadline = NativeRemoteCommandDeadline(duration: .milliseconds(80), sideEffecting: true)
        let result = await deadline.run {
            // Simulate native work which cannot be interrupted by Task.cancel().
            await withCheckedContinuation { continuation in
                DispatchQueue.global().asyncAfter(deadline: .now() + 2) {
                    continuation.resume(returning: .succeeded(.null))
                }
            }
        }
        XCTAssertLessThan(start.duration(to: .now), .seconds(1))
        guard case let .needsReview(_, .object(detail)) = result else {
            return XCTFail("An unconfirmed remote side effect must not be automatically replayed")
        }
        XCTAssertEqual(detail["timed_out"], .bool(true))
    }

    func testWorkerCommitsReturnedRemoteTimeoutAsFailureWithOriginalEvidence() async throws {
        let host = PlatformToolHostStub(mode: .oneSideEffectingClaim, toolName: "remote_connection_controller_run_command")
        let worker = NativeLocalAgentPlatformToolWorker(
            client: .init(host: host), executor: RemoteTimeoutExecutor(), workerID: "worker-1"
        )
        await worker.configure(ownerUserID: "user-1")
        await worker.wake()
        for _ in 0..<200 {
            if await host.commitCount() > 0 { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let outcome = try await host.committedOutcome()
        await worker.reset()
        XCTAssertEqual(outcome?["type"], .string("failed"))
        XCTAssertEqual(outcome?["error"], .string("command_timed_out"))
        XCTAssertEqual(outcome?["detail"], RemoteTimeoutExecutor.output)
    }
    func testRemoteFailuresReturnSafeCodesAndUnknownEffectsStillRequireReview() async throws {
        for failure in [NativeRemoteFailure.exists, .uncertain] {
            let host = PlatformToolHostStub(mode: .oneSideEffectingClaim, toolName: "remote_connection_controller_upload_file")
            let worker = NativeLocalAgentPlatformToolWorker(
                client: .init(host: host), executor: RemoteFailureExecutor(failure: failure), workerID: "worker"
            )
            await worker.configure(ownerUserID: "user-1")
            await worker.wake()
            for _ in 0..<200 {
                if await host.commitCount() > 0 { break }
                try await Task.sleep(for: .milliseconds(10))
            }
            let result = try await host.committedOutcome()
            await worker.reset()
            XCTAssertEqual(result?["type"], .string(failure == .uncertain ? "needs_review" : "failed"))
            guard case let .object(detail)? = result?["detail"] else { return XCTFail("Missing remote error code") }
            XCTAssertEqual(detail["error_code"], .string(failure.rawValue))
        }
    }
}

private struct RemoteFailureExecutor: NativeLocalAgentPlatformToolExecuting {
    let failure: NativeRemoteFailure
    func execute(ownerUserID: String, invocation: LocalAgentToolInvocationRecord) async throws -> LocalAgentJSONValue {
        throw failure
    }

}

private struct RemoteTimeoutExecutor: NativeLocalAgentPlatformToolExecuting {
    static let output: LocalAgentJSONValue = .object([
        "success": .bool(false), "exit_code": .number(137),
        "timed_out": .bool(true), "stderr": .string("partial"),
    ])

    func execute(ownerUserID: String, invocation: LocalAgentToolInvocationRecord) async throws -> LocalAgentJSONValue {
        Self.output
    }
}
