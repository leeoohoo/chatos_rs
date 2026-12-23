@testable import ChatOSConnector
import ChatOSCore
import Foundation
import XCTest

final class NativeLocalAgentPlatformToolWorkerTests: XCTestCase {
    func testBuiltinAuditLimitIsAnExplicitPreviewInsteadOfSilentTruncation() {
        let detail = String(repeating: "路径", count: 9_000)

        let preview = NativeLocalConnectorService.agentBuiltinAuditDetailPreview(detail)

        XCTAssertEqual(preview.count, 16_000)
        XCTAssertTrue(preview.contains("进度详情为预览"))
        XCTAssertTrue(preview.contains("分页读取工具或交付文件"))
        XCTAssertNotEqual(preview, String(detail.prefix(16_000)))
    }

    func testExternalOnlyTaskCanUseUnifiedSkillControlsWithoutBuiltinAccess() throws {
        let authorization = try NativeLocalAgentTaskToolAuthorization.resolve([
            "tool_options": .object([
                "requires_execution": .bool(false), "enabled_builtin_kinds": .array([]),
                "plugin_hints": .array([]), "external_mcp_config_ids": .array([.string("mcp-1")]),
                "plugin_release_snapshots": .array([]),
            ]),
        ])
        XCTAssertTrue(authorization.allows("agent_skill_activate"))
        XCTAssertTrue(authorization.allows("agent_skill_read_resource"))
        XCTAssertFalse(authorization.allows("execute_command"))
        XCTAssertFalse(authorization.allows("read_file"))
        for invalid: LocalAgentJSONValue in [.null, .array([.number(1)]), .array([.string("")]),
            .array([.string("mcp-1"), .string("mcp-1")])] {
            XCTAssertThrowsError(try NativeLocalAgentTaskToolAuthorization.resolve([
                "tool_options": .object(["requires_execution": .bool(false), "enabled_builtin_kinds": .array([]),
                    "external_mcp_config_ids": invalid]),
            ]))
        }
    }
    func testReturnedToolErrorCommitsFailureEvenForSideEffectingTool() async throws {
        let host = PlatformToolHostStub(mode: .oneSideEffectingClaim)
        let worker = NativeLocalAgentPlatformToolWorker(
            client: .init(host: host), executor: ReturnedErrorPlatformToolExecutor(),
            workerID: "worker-1"
        )
        await worker.configure(ownerUserID: "user-1")
        await worker.wake()
        for _ in 0..<200 {
            if await host.commitCount() > 0 { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let outcome = try await host.committedOutcomeType()
        XCTAssertEqual(outcome, .string("failed"))
        await worker.reset()
    }

    func testNonzeroTerminalExitReturnsEvidenceWithoutPausingTheRunForReview() async throws {
        for tool in ["execute_command", "process_wait", "process_poll"] {
            let host = PlatformToolHostStub(mode: .oneSideEffectingClaim, toolName: tool)
            let output: LocalAgentJSONValue = .object([
                "success": .bool(false), "exit_code": .number(17), "output": .string("matched")
            ])
            let worker = NativeLocalAgentPlatformToolWorker(
                client: .init(host: host), executor: ReturnedErrorPlatformToolExecutor(output: output),
                workerID: "worker-1"
            )
            await worker.configure(ownerUserID: "user-1")
            await worker.wake()
            for _ in 0..<200 {
                if await host.commitCount() > 0 { break }
                try await Task.sleep(for: .milliseconds(10))
            }
            let outcome = try await host.committedOutcome()
            XCTAssertEqual(outcome?["type"], .string("failed"))
            XCTAssertEqual(outcome?["detail"], output)
            await worker.reset()
        }
    }

    func testWaitingForApprovalDoesNotBlockApprovedClaimExecution() async throws {
        let host = PlatformToolHostStub(mode: .oneSideEffectingClaim)
        let executor = CountingPlatformToolExecutor()
        let approvalHandler = BlockingPlatformToolApprovalHandler()
        let worker = NativeLocalAgentPlatformToolWorker(
            client: .init(host: host),
            executor: executor,
            approvalHandler: approvalHandler,
            workerID: "worker-1",
            activityWindow: .seconds(1)
        )

        await worker.configure(ownerUserID: "user-1")
        for _ in 0..<200 {
            if await approvalHandler.didStart(), await host.commitCount() == 1 { break }
            try await Task.sleep(for: .milliseconds(10))
        }

        let approvalStarted = await approvalHandler.didStart()
        let executionCount = await executor.executionCount()
        let commitCount = await host.commitCount()
        XCTAssertTrue(approvalStarted)
        XCTAssertEqual(executionCount, 1)
        XCTAssertEqual(commitCount, 1)
        await worker.reset()
    }

    func testApprovalWakeDuringActiveResolutionRunsAgainAfterExit() async throws {
        let host = PlatformToolHostStub(mode: .idle)
        let approvalHandler = GatedPlatformToolApprovalHandler()
        let worker = NativeLocalAgentPlatformToolWorker(
            client: .init(host: host),
            executor: CountingPlatformToolExecutor(),
            approvalHandler: approvalHandler,
            workerID: "worker-1",
            activityWindow: .zero
        )

        await worker.configure(ownerUserID: "user-1")
        for _ in 0..<100 {
            if await approvalHandler.callCount() == 1 { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        await worker.wake()
        await approvalHandler.resumeFirstCall()
        for _ in 0..<100 {
            if await approvalHandler.callCount() == 2 { break }
            try await Task.sleep(for: .milliseconds(10))
        }

        let calls = await approvalHandler.callCount()
        XCTAssertEqual(calls, 2)
        await worker.reset()
    }

    func testTaskWriteSessionEnforcesOwnedPathsAndCannotDowngradeScope() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("task-write-ownership-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = NativeMCPCodeWriteStore()
        let scope = NativeMCPCodeWriteScope(workspaceID: "workspace", sessionID: "conversation", runID: "run")
        let paths = ["src", "standalone.txt"]
        let opened = try await store.call(
            name: "open_edit_session", arguments: [:], scope: scope, projectRoot: root, ownedPaths: paths
        )
        let id = try XCTUnwrap(opened.jsonObject?["result"]?.jsonObject?["session_id"]?.jsonString)
        func write(_ path: String) -> NativeJSONValue {
            .object(["kind": .string("write"), "path": .string(path),
                     "content": .string("created"), "expected_sha256": .null])
        }
        for forbidden in ["src-other/file.txt", "other.txt", "../escape.txt"] {
            do {
                _ = try await store.call(
                    name: "stage_edit_batch",
                    arguments: ["session_id": .string(id), "operations": .array([
                        write("src/not-staged.txt"), write(forbidden),
                    ])],
                    scope: scope, projectRoot: root, ownedPaths: paths
                )
                XCTFail("out-of-scope batch must be rejected: \(forbidden)")
            } catch is NativeMCPCodeWriteError {}
        }
        _ = try await store.call(
            name: "stage_edit_batch",
            arguments: ["session_id": .string(id), "operations": .array([
                write("src/nested/file.txt"), write("standalone.txt"),
            ])],
            scope: scope, projectRoot: root, ownedPaths: paths
        )
        do {
            _ = try await store.call(
                name: "commit_edit_session", arguments: ["session_id": .string(id)],
                scope: scope, projectRoot: root
            )
            XCTFail("omitting frozen ownership must not broaden the session")
        } catch is NativeMCPCodeWriteError {}
        let committed = try await store.call(
            name: "commit_edit_session", arguments: ["session_id": .string(id)],
            scope: scope, projectRoot: root, ownedPaths: paths.reversed()
        )
        XCTAssertEqual(committed.jsonObject?["changed_target_count"], .number(2))
        XCTAssertEqual(try String(contentsOf: root.appendingPathComponent("src/nested/file.txt"), encoding: .utf8), "created")
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent("standalone.txt").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("src/not-staged.txt").path))
    }

    func testTaskWriteOwnershipRejectsSymbolicLinkParentsAndParentDeletion() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("task-write-links-\(UUID().uuidString)", isDirectory: true)
        let actual = root.appendingPathComponent("actual", isDirectory: true)
        try FileManager.default.createDirectory(at: actual, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("owned"), withDestinationURL: actual)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = NativeMCPCodeWriteStore()
        let scope = NativeMCPCodeWriteScope(workspaceID: "workspace", sessionID: "conversation", runID: "run")
        let paths = ["owned", "actual/child.txt"]
        let opened = try await store.call(
            name: "open_edit_session", arguments: [:], scope: scope, projectRoot: root, ownedPaths: paths
        )
        let id = try XCTUnwrap(opened.jsonObject?["result"]?.jsonObject?["session_id"]?.jsonString)
        for operation: NativeJSONValue in [
            .object(["kind": .string("write"), "path": .string("owned/new.txt"),
                     "content": .string("must not write"), "expected_sha256": .null]),
            .object(["kind": .string("delete"), "path": .string("actual"), "expected_sha256": .null]),
        ] {
            do {
                _ = try await store.call(
                    name: "stage_edit_batch",
                    arguments: ["session_id": .string(id), "operations": .array([operation])],
                    scope: scope, projectRoot: root, ownedPaths: paths
                )
                XCTFail("alias writes and parent deletion must be rejected")
            } catch is NativeMCPCodeWriteError {}
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: actual.appendingPathComponent("new.txt").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: actual.path))
    }

    func testTerminalCommandResolverSkipsBlankCompatibilityField() {
        XCTAssertEqual(
            NativeLocalAgentTerminalCommandResolver.resolve([
                "common": LocalAgentJSONValue.string("  "),
                "command": .string("command -v godot"),
            ]),
            "command -v godot"
        )
        XCTAssertEqual(
            NativeLocalAgentTerminalCommandResolver.resolve([
                "common": NativeJSONValue.string(""),
                "command": .string("git status --short"),
            ]),
            "git status --short"
        )
    }

    func testTerminalCommandResolverPrefersCanonicalCommandOverLegacyAlias() {
        // Approval presentation and both native execution paths share this resolver.
        // An old model may mistake the legacy `common` field for a human summary.
        XCTAssertEqual(
            NativeLocalAgentTerminalCommandResolver.resolve([
                "common": LocalAgentJSONValue.string("只读项目、系统临时 Postgres"),
                "command": .string("python3 -B -m unittest discover -s tests"),
            ]),
            "python3 -B -m unittest discover -s tests"
        )
        XCTAssertEqual(
            NativeLocalAgentTerminalCommandResolver.resolve([
                "common": NativeJSONValue.string("只读项目、系统临时 Postgres"),
                "command": .string("python3 -B -m unittest discover -s tests"),
            ]),
            "python3 -B -m unittest discover -s tests"
        )
    }

    func testTerminalCommandResolverPreservesLegacyOnlyPayloads() {
        XCTAssertEqual(
            NativeLocalAgentTerminalCommandResolver.resolve([
                "common": LocalAgentJSONValue.string("git status --short"),
            ]),
            "git status --short"
        )
        XCTAssertEqual(
            NativeLocalAgentTerminalCommandResolver.resolve([
                "command": NativeJSONValue.string(" \n"),
                "common": .string("git status --short"),
            ]),
            "git status --short"
        )
    }

    func testTerminalPurposeIsTrimmedAndStrictlyBounded() {
        XCTAssertEqual(
            NativeLocalAgentTerminalCommandResolver.purpose([
                "purpose": NativeJSONValue.string("  验证项目能否通过类型检查  "),
            ]),
            "验证项目能否通过类型检查"
        )
        XCTAssertNil(NativeLocalAgentTerminalCommandResolver.purpose([
            "purpose": NativeJSONValue.string(" \n "),
        ]))
        XCTAssertNil(NativeLocalAgentTerminalCommandResolver.purpose([
            "purpose": NativeJSONValue.string(String(repeating: "a", count: 501)),
        ]))
    }

    func testTerminalSchemaPublishesOnlyCanonicalCommandField() {
        guard case let .object(tool)? = NativeMCPTerminalStore.toolDefinitions.first(where: {
            guard case let .object(fields) = $0 else { return false }
            return fields["name"]?.jsonString == "execute_command"
        }), case let .object(parameters)? = tool["inputSchema"],
              case let .object(properties)? = parameters["properties"] else {
            return XCTFail("missing terminal command schema")
        }
        XCTAssertNil(properties["common"])
        XCTAssertNotNil(properties["command"])
        XCTAssertNotNil(properties["purpose"])
        XCTAssertEqual(
            parameters["required"],
            NativeJSONValue.array([.string("purpose"), .string("command")])
        )
    }

    func attachmentRecord(
        _ spec: LocalAgentConversationAttachmentSpec
    ) -> LocalAgentConversationAttachmentRecord {
        .init(
            attachmentID: spec.attachmentID,
            conversationID: "conversation/a",
            turnID: "turn-1",
            messageID: "message-1",
            ordinal: 1,
            displayName: spec.displayName,
            mediaType: spec.mediaType,
            byteSize: spec.byteSize,
            sha256: spec.sha256,
            authorizedLocalRef: spec.authorizedLocalRef,
            metadata: spec.metadata,
            createdAtUnixMs: 1
        )
    }
}

actor RecordingProjectToolExecutor: NativeLocalAgentProjectToolExecuting {
    private var invocation: LocalAgentToolInvocationRecord?
    private var releasedRuns: [String] = []

    func execute(
        ownerUserID: String,
        invocation: LocalAgentToolInvocationRecord
    ) async throws -> LocalAgentJSONValue {
        self.invocation = invocation
        return .object(["dispatched": .bool(true)])
    }

    func recordedInvocation() -> LocalAgentToolInvocationRecord? { invocation }

    func release(runID: String) async {
        releasedRuns.append(runID)
    }

    func releasedRunIDs() -> [String] { releasedRuns }

    func reset() async {}
}

struct FailingPlatformToolExecutor: NativeLocalAgentPlatformToolExecuting {
    func execute(
        ownerUserID: String,
        invocation: LocalAgentToolInvocationRecord
    ) async throws -> LocalAgentJSONValue {
        throw CocoaError(.fileReadCorruptFile)
    }
}

struct RecoverablePlatformToolExecutor: NativeLocalAgentPlatformToolExecuting {
    func execute(
        ownerUserID: String,
        invocation: LocalAgentToolInvocationRecord
    ) async throws -> LocalAgentJSONValue {
        throw NativeLocalAgentPlatformToolError.projectToolRejected(
            "文本匹配数量不符合预期：期望 4，实际 3"
        )
    }
}

struct PluginInstallerIntentFailingPlatformToolExecutor:
    NativeLocalAgentPlatformToolExecuting
{
    func execute(
        ownerUserID: String,
        invocation: LocalAgentToolInvocationRecord
    ) async throws -> LocalAgentJSONValue {
        throw NativeLocalAgentPluginInstallerToolError.explicitInstallIntentRequired
    }
}

private struct ReturnedErrorPlatformToolExecutor: NativeLocalAgentPlatformToolExecuting {
    var output: LocalAgentJSONValue = .object(["is_error": .bool(true), "content": .object(["error": .string("skill rejected")])])
    func execute(ownerUserID: String, invocation: LocalAgentToolInvocationRecord) async throws -> LocalAgentJSONValue {
        output
    }
}

actor CountingPlatformToolExecutor: NativeLocalAgentPlatformToolExecuting {
    private var count = 0

    func execute(
        ownerUserID: String,
        invocation: LocalAgentToolInvocationRecord
    ) async throws -> LocalAgentJSONValue {
        count += 1
        return .object(["executed": .bool(true)])
    }

    func executionCount() -> Int { count }
}

private actor BlockingPlatformToolApprovalHandler: NativeLocalAgentToolApprovalHandling {
    private var started = false

    func resolveNextPending(ownerUserID: String) async throws -> Bool {
        started = true
        try await Task.sleep(for: .seconds(60))
        return false
    }

    func didStart() -> Bool { started }
}

private actor GatedPlatformToolApprovalHandler: NativeLocalAgentToolApprovalHandling {
    private var calls = 0
    private var firstCallContinuation: CheckedContinuation<Void, Never>?

    func resolveNextPending(ownerUserID: String) async throws -> Bool {
        calls += 1
        if calls == 1 {
            await withCheckedContinuation { continuation in
                firstCallContinuation = continuation
            }
        }
        return false
    }

    func callCount() -> Int { calls }

    func resumeFirstCall() {
        firstCallContinuation?.resume()
        firstCallContinuation = nil
    }
}

actor RecordingPlatformToolExecutor: NativeLocalAgentPlatformToolExecuting {
    private var releasedRuns: [String] = []

    func execute(
        ownerUserID: String,
        invocation: LocalAgentToolInvocationRecord
    ) async throws -> LocalAgentJSONValue {
        .object(["executed": .bool(true)])
    }

    func release(runID: String) async {
        releasedRuns.append(runID)
    }

    func releasedRunIDs() -> [String] { releasedRuns }
}

actor DelayedPlatformToolExecutor: NativeLocalAgentPlatformToolExecuting {
    private let delay: Duration
    private var cancelled = false

    init(delay: Duration) {
        self.delay = delay
    }

    func execute(
        ownerUserID: String,
        invocation: LocalAgentToolInvocationRecord
    ) async throws -> LocalAgentJSONValue {
        do {
            try await Task.sleep(for: delay)
            return .object(["completed": .bool(true)])
        } catch is CancellationError {
            cancelled = true
            throw CancellationError()
        }
    }

    func wasCancelled() -> Bool { cancelled }
}

actor ConcurrentPlatformToolExecutor: NativeLocalAgentPlatformToolExecuting {
    private let target: Int
    private var started = 0
    private var waiters: [CheckedContinuation<Void, Never>] = []

    init(target: Int) {
        self.target = target
    }

    func execute(
        ownerUserID: String,
        invocation: LocalAgentToolInvocationRecord
    ) async throws -> LocalAgentJSONValue {
        started += 1
        if started == target {
            let continuations = waiters
            waiters.removeAll()
            continuations.forEach { $0.resume() }
        } else if started < target {
            await withCheckedContinuation { continuation in
                waiters.append(continuation)
            }
        }
        return .object(["invocation_id": .string(invocation.invocationID)])
    }

    func startedCount() -> Int { started }
}
