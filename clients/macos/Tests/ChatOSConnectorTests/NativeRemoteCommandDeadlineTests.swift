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

    func testWorkerReturnsRemoteTimeoutToAgentWithEvidenceWithoutReplaying() async throws {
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
        guard case let .object(fields)? = outcome?["detail"] else { return XCTFail("Missing detail") }
        XCTAssertEqual(fields["error_code"], .string("remote_timeout"))
        XCTAssertEqual(fields["remote_completion"], .string("unknown"))
        XCTAssertEqual(fields["automatic_retry_safe"], .bool(false))
        XCTAssertEqual(fields["timeout_seconds"], .number(20))
        XCTAssertEqual(fields["exit_code"], .number(137))
        XCTAssertEqual(fields["stderr"], .string("partial"))
        XCTAssertEqual(fields["stdout"], .string("log"))
        XCTAssertEqual(fields["truncated"], .bool(true))
        let commits = await host.commitCount()
        XCTAssertEqual(commits, 1)
    }

    func testLostSSHConnectionAndKnownExitReturnToAgent() async throws {
        let jobs = NativeRemoteJobs()
        let scope = NativeRemoteJobScope(owner: "user-1", workspace: "ws", run: "run-1", connection: "server", version: 1)
        let stream = NativeRemoteStream { _, _, _, _ in
            CapturedProcessResult(exitCode: 255, stdout: Data(), stderr: Data(), timedOut: false, outputDiscarded: false)
        }
        let job = try await jobs.start(scope: scope, operation: .command("fixture", 30), stream: stream)
        let id = try XCTUnwrap(job.jsonObject?["job_id"]?.jsonString)
        let status = try await jobs.status(id, scope: scope, wait: 3)
        XCTAssertEqual(status.jsonObject?["status"], .string("failed"))
        XCTAssertEqual(status.jsonObject?["remote_completion"], .string("unknown"))
        XCTAssertEqual(status.jsonObject?["automatic_retry_safe"], .bool(false))
        XCTAssertEqual(status.jsonObject?["error_code"], .string("connection_failed"))
        await jobs.release()
        let cases: [(String, LocalAgentJSONValue, String)] = [
            ("job_status", .init(native: status), "failed"),
            ("job_status", .object(["error_code": .string("result_unknown")]), "needs_review"),
            ("run_command", .object(["success": .bool(false), "exit_code": .number(255)]), "failed"),
            ("run_command", .object(["success": .bool(false), "exit_code": .number(2)]), "failed")
        ]
        for (tool, output, expected) in cases {
            let host = PlatformToolHostStub(mode: .oneSideEffectingClaim, toolName: "remote_connection_controller_" + tool)
            let worker = NativeLocalAgentPlatformToolWorker(
                client: .init(host: host), executor: RemoteTimeoutExecutor(value: output), workerID: "worker"
            )
            await worker.configure(ownerUserID: "user-1")
            for _ in 0..<200 {
                if await host.commitCount() > 0 { break }
                try await Task.sleep(for: .milliseconds(10))
            }
            let outcome = try await host.committedOutcome()
            await worker.reset()
            XCTAssertEqual(outcome?["type"], .string(expected))
            guard case let .object(original) = output, case let .object(detail)? = outcome?["detail"]
            else { return XCTFail("Missing command evidence") }
            for (key, value) in original { XCTAssertEqual(detail[key], value) }
            if detail["exit_code"] == .number(255) {
                XCTAssertEqual(detail["automatic_retry_safe"], .bool(false))
            }
        }
    }

    func testBackgroundTimeoutAndPrelaunchFailureHaveDifferentEvidence() async throws {
        let jobs = NativeRemoteJobs()
        let scope = NativeRemoteJobScope(owner: "u", workspace: "ws", run: "r", connection: "c", version: 1)
        for started in [true, false] {
            let stream = NativeRemoteStream { _, _, _, _ in
                guard started else { throw NativeOpenSSHError.launchFailed("private local path") }
                return CapturedProcessResult(exitCode: 137, stdout: Data(), stderr: Data(), timedOut: true, outputDiscarded: false)
            }
            let job = try await jobs.start(scope: scope, operation: .command("fixture", 45), stream: stream)
            let id = try XCTUnwrap(job.jsonObject?["job_id"]?.jsonString)
            let status = try await jobs.status(id, scope: scope, wait: 3).jsonObject
            XCTAssertEqual(status?["status"], .string("failed"))
            XCTAssertEqual(status?["error_code"], .string(started ? "remote_timeout" : "ssh_not_started"))
            XCTAssertEqual(status?["timeout_seconds"], .number(45))
            XCTAssertEqual(status?["timed_out"], started ? .bool(true) : nil)
            XCTAssertEqual(status?["side_effects_started"], started ? nil : .bool(false))
            XCTAssertEqual(status?["automatic_retry_safe"], started ? .bool(false) : nil)
        }
        await jobs.release()
    }

    func testRemoteFailuresReturnSafeCodesAndUnknownEffectsStillRequireReview() async throws {
        let cases: [(String, NativeRemoteFailure, NativeRemoteFailure)] = [
            ("upload_file", .exists, .exists), ("upload_file", .uncertain, .uncertain),
            ("read_file", .uncertain, .readInterrupted), ("list_directory", .uncertain, .readInterrupted),
            ("run_command", .launchFailed, .launchFailed), ("run_command", .uncertain, .uncertain),
        ]
        for (tool, failure, expected) in cases {
            let host = PlatformToolHostStub(mode: .oneSideEffectingClaim, toolName: "remote_connection_controller_" + tool)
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
            XCTAssertEqual(result?["type"], .string(expected == .uncertain ? "needs_review" : "failed"))
            guard case let .object(detail)? = result?["detail"] else { return XCTFail("Missing remote error code") }
            XCTAssertEqual(detail["error_code"], .string(expected.rawValue))
            if expected == .launchFailed { XCTAssertEqual(detail["side_effects_started"], .bool(false)) }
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
    var value: LocalAgentJSONValue = Self.output
    static let output: LocalAgentJSONValue = .object([
        "success": .bool(false), "exit_code": .number(137),
        "timed_out": .bool(true), "stderr": .string("partial"),
        "stdout": .string("log"), "truncated": .bool(true),
    ])

    func execute(ownerUserID: String, invocation: LocalAgentToolInvocationRecord) async throws -> LocalAgentJSONValue {
        value
    }
}
