import ChatOSAgentRuntime
@testable import ChatOSConnector
import ChatOSCore
import Foundation
import XCTest

extension LocalAgentDirectProjectCommunicationTests {
    func testTaskInstructionsKeepCredentialValuesPrivateWhileAllowingProse() {
        let guidance = "请使用现有通路，不读取或转交凭据、不扩权。"
        XCTAssertFalse(TaskInstructionPrivacy.sensitive(guidance))
        XCTAssertFalse(TaskInstructionPrivacy.sensitive("无需提供凭据"))
        XCTAssertTrue(VoicePrivacy.sensitive(guidance))
        for sample in [
            "凭据", "发布凭据：fixture", "发布凭据 = fixture", "发布凭据是fixture",
            "发布凭据\nfixture", "发布凭据 fixture", "token=fixture", "Bearer fixture",
            "ssh-ed25519 fixture", "/Users/fixture", "私钥", "read private key"
        ] {
            XCTAssertTrue(TaskInstructionPrivacy.sensitive(sample), sample)
            XCTAssertTrue(TaskInstructionPrivacy.sensitive(guidance + " " + sample), sample)
        }
    }

    func testImplicitKeepChecksBothExecutionScopes() {
        let project = ProjectAgentMessageProject(id: "a", name: "A")
        func access(_ remote: String? = nil, write: Bool = false, computer: Bool = false,
                    extra: String? = nil) -> DirectTaskAccess {
            var kinds: Set<String> = ["CodeMaintainerRead", "TerminalController"]
            if write { kinds.insert("CodeMaintainerWrite") }
            if remote != nil { kinds.insert("RemoteConnectionController") }
            if let extra { kinds.insert(extra) }
            return DirectTaskAccess(project: project, computer: computer, kinds: kinds, remote: remote)
        }
        let check = access("stage")
        let build = access(write: true)
        XCTAssertTrue(check.independent(of: build))
        XCTAssertTrue(build.independent(of: check))
        XCTAssertFalse(check.independent(of: access("stage", write: true)))
        XCTAssertFalse(build.independent(of: access("stage", write: true)))
        XCTAssertFalse(build.independent(of: build))
        for restricted in [access(computer: true), access(extra: "OtherTool"), access(extra: "RemoteConnectionController")] {
            XCTAssertFalse(restricted.independent(of: check))
            XCTAssertFalse(check.independent(of: restricted))
        }
    }

    func testOldRemoteReviewDisplaysEvidenceWithoutReopeningOrLeakingOutput() throws {
        let record: [String: Any] = [
            "run_id": "old", "owner_user_id": "alice", "owner_entity_type": "task", "owner_entity_id": "t",
            "profile_key": "task_execution", "capability_policy_revision": "cap", "input": [:], "version": 1,
            "status": "needs_review", "created_at_unix_ms": 1, "updated_at_unix_ms": 2,
            "terminal_outcome": ["reason_code": "tool_result_requires_review"],
            "continuation_input": ["invocations": [[
                "status": "needs_review", "tool_name": "remote_connection_controller_run_command",
                "result": ["exit_code": 137, "timed_out": true, "stdout": "private output", "command": "private command"]
            ]]]
        ]
        let run = try JSONDecoder().decode(LocalAgentRunRecord.self, from: JSONSerialization.data(withJSONObject: record))
        let issue = DirectTaskIssue(run: run)
        let text = try XCTUnwrap(issue.diagnostic)
        XCTAssertTrue(text.contains("超时"))
        XCTAssertTrue(text.contains("137"))
        XCTAssertTrue(text.contains("已保存部分输出"))
        XCTAssertFalse(text.contains("private"))
        XCTAssertTrue(issue.needsReview)
        XCTAssertFalse(issue.hasAlternative)
    }

    func testRecoveryRequiresANewMethodCompleteHistoryAndRemainingBudget() throws {
        let task = LocalAgentTaskRecord(
            graphID: "g", ownerUserID: "alice", sourceEntityType: "agent_direct_message", sourceEntityID: "message",
            taskID: "t", title: "Validate", modelConfigRef: "m", modelConfigRevision: nil,
            input: .object(["retry_instructions": .array([.string("use cache" + AgentTaskToolScope.catalogPrefix + "Browser")])]),
            status: "blocked", displayStatus: nil, runEvidenceVersion: nil, activeRunID: nil, terminalRunID: "current",
            resultSummary: nil, version: 5, createdAtUnixMs: 1, updatedAtUnixMs: 2
        )
        func run(_ id: String, next: String, spent: Int, verified: Bool = true) throws -> LocalAgentRunRecord {
            let record: [String: Any] = [
                "run_id": id, "owner_user_id": "alice", "owner_entity_type": "task", "owner_entity_id": "t",
                "profile_key": "task_execution", "capability_policy_revision": "cap", "input": [:], "version": 1,
                "status": "succeeded", "created_at_unix_ms": 1, "updated_at_unix_ms": 2,
                "iteration": spent, "max_iterations": 10,
                "terminal_outcome": ["task_acceptance": ["current_check": verified, "blocker": [
                    "classification": "replan_required", "evidence": "Dependency missing", "next_method": next
                ]]]
            ]
            return try JSONDecoder().decode(LocalAgentRunRecord.self, from: JSONSerialization.data(withJSONObject: record))
        }
        let prior = try run("older", next: "check lockfile", spent: 6)
        let current = try run("current", next: "check mirror", spent: 3)
        let stale = DirectTaskIssue(run: try run("current", next: "check mirror", spent: 3, verified: false))
        XCTAssertTrue(stale.hasAlternative)
        XCTAssertNil(stale.question)
        XCTAssertEqual(stale.evidence, "Dependency missing")
        let gap = try JSONDecoder().decode(LocalAgentRunRecord.self, from: JSONSerialization.data(withJSONObject: [
            "run_id": "gap", "owner_user_id": "alice", "owner_entity_type": "task", "owner_entity_id": "t",
            "profile_key": "task_execution", "capability_policy_revision": "cap", "input": [:], "version": 1,
            "status": "succeeded", "created_at_unix_ms": 1, "updated_at_unix_ms": 2,
            "terminal_outcome": ["task_acceptance": ["current_check": false, "verification_gap": "acceptance"]]
        ] as [String: Any]))
        XCTAssertNil(DirectTaskIssue(run: gap).evidence)
        XCTAssertFalse(DirectTaskIssue(run: gap).hasAlternative)
        let issue = DirectTaskIssue(run: current)
        XCTAssertNotNil(issue.recoveryInstruction(for: task, run: current, history: [current, prior]))
        let alternative = try run("current", next: "使用已授权通道，不转交凭据。", spent: 3)
        XCTAssertNotNil(DirectTaskIssue(run: alternative).recoveryInstruction(
            for: task, run: alternative, history: [alternative, prior]
        ))
        XCTAssertNil(issue.recoveryInstruction(for: task, run: current, history: [current]))
        for method in ["  \n", "USE   cache", "check lockfile", "Dependency missing", "read private key"] {
            let candidate = try run("current", next: method, spent: 3)
            XCTAssertNil(DirectTaskIssue(run: candidate).recoveryInstruction(
                for: task, run: candidate, history: [candidate, prior]
            ), method)
        }
        let invalid = try run("current", next: "check\0mirror", spent: 2)
        XCTAssertNil(DirectTaskIssue(run: invalid).recoveryInstruction(for: task, run: invalid, history: [invalid, prior]))
        let exhausted = try run("current", next: "check mirror", spent: 4)
        XCTAssertFalse(DirectTaskIssue(run: exhausted).canTryMethod(
            "check mirror", task: task, run: exhausted, history: [exhausted, prior]
        ))
    }

    enum PreflightTurn { case onResume, later }

    enum BlockedAttempt { case first, afterRetry, verified, duplicateMethod, superseded, unverified, missingHistory, historyAtPublication }

    func exerciseBlockedAttempt(
        _ attempt: BlockedAttempt, host: DirectTaskHostStub, service: NativeLocalAgentDirectProjectTasks,
        store: PostgresAgentGroupChatStore, context: LocalAgentChatRunContext, graphID: String
    ) async throws {
        let classification = attempt == .afterRetry ? "retry_with_changed_method" : "replan_required"
        let version: UInt64 = attempt == .afterRetry ? 5 : 3
        await host.startRunning()
        if attempt == .afterRetry {
            await host.block(classification, nextMethod: "check local cache", evidence: "Dependency missing",
                             fingerprint: nil, version: 3)
            try await service.drain(ownerUserID: context.ownerUserID)
            await host.startRunning()
        }
        let previous = await host.retries
        XCTAssertEqual(previous.count, attempt == .afterRetry ? 1 : 0)
        // A new description of the obstacle alone must not trigger another attempt.
        let verified: Bool? = switch attempt {
        case .first, .afterRetry: nil
        case .unverified: false
        default: true
        }
        if attempt == .historyAtPublication { await host.loseRunHistory() }
        let method = attempt == .duplicateMethod ? "cli" : (attempt == .historyAtPublication ? "new method" : nil)
        await host.block(classification, nextMethod: method, fingerprint: nil, currentCheck: verified, version: version)
        for _ in 0..<2 { try await service.drain(ownerUserID: context.ownerUserID, reconcileFinished: true) }
        let retries = await host.retries
        XCTAssertEqual(retries, previous)
        let blocked = try await store.listMessages(ownerUserID: context.ownerUserID, roomID: context.roomID)
            .compactMap(DirectTaskNotice.init).filter { $0.kind == .blocked }
        XCTAssertEqual(blocked.count, 1)
        let pending = try await store.pendingDirectTasks(ownerUserID: context.ownerUserID)
        XCTAssertTrue(pending.isEmpty)
        let wake = try await claimResult(context, store: store)
        let result = try await store.directTaskResult(wake)
        XCTAssertEqual(result?.detail, "Saved changes. CLI unavailable, validation pending.")
        if attempt == .superseded {
            _ = try await store.postMessage(ownerUserID: context.ownerUserID, roomID: context.roomID, draft: .init(
                senderKind: .human, senderID: context.ownerUserID, content: "Stop this work", selectedProjects: context.selectedProjects
            ))
        }
        if attempt == .missingHistory { await host.loseRunHistory() }
        XCTAssertEqual(result?.blockerHandling, "check_recovery")
        let lookup = try await service.manage(context: wake, call: .init(
            id: "status", name: LocalAgentTaskTools.getTaskName,
            arguments: #"{"task_ref":"\#(graphID)"}"#
        ))
        let facts = try JSONDecoder().decode([String: LocalAgentJSONValue].self, from: Data(lookup.content.utf8))
        XCTAssertEqual(facts["result"], .string("Saved changes. CLI unavailable, validation pending."))
        XCTAssertNil(facts["current_check"])
        let mayReplan = ![BlockedAttempt.superseded, .missingHistory, .historyAtPublication].contains(attempt)
        XCTAssertEqual(facts["retryable"], .bool(mayReplan), lookup.content)
        XCTAssertNil(facts["follow_up_tool"])
        let repeated = attempt == .afterRetry ? "CHECK  local cache" : "cli"
        let replay = try await service.manage(context: wake, call: .init(
            id: "repeat", name: LocalAgentTaskTools.retryTaskName,
            arguments: #"{"task_ref":"\#(graphID)","version":\#(version),"instruction":"\#(repeated)"}"#
        ))
        XCTAssertTrue(replay.isError, replay.content)
        if mayReplan {
            XCTAssertEqual(facts["requires_replan"], .bool(true))
            func resume(_ turn: LocalAgentChatRunContext, version: UInt64, instruction: String) async throws -> AgentToolOutcome {
                try await service.manage(context: turn, call: .init(id: UUID().uuidString,
                    name: LocalAgentTaskTools.retryTaskName,
                    arguments: #"{"task_ref":"\#(graphID)","version":\#(version),"instruction":"\#(instruction)"}"#))
            }
            let repeatedHint = try await resume(wake, version: version, instruction: "TRY the  existing script")
            XCTAssertTrue(repeatedHint.isError)
            let stale = try await resume(wake, version: 2, instruction: "Read the test XML and check roles")
            XCTAssertTrue(stale.isError)
            if !context.isGroupChat {
                try await store.setDirectRoomPaused(ownerUserID: context.ownerUserID, roomID: context.roomID, paused: true)
                let paused = try await resume(wake, version: version, instruction: "Read the test XML and check roles")
                XCTAssertTrue(paused.isError)
                try await store.setDirectRoomPaused(ownerUserID: context.ownerUserID, roomID: context.roomID, paused: false)
            }
            let next = try await resume(wake, version: version, instruction: "Read the test XML and check roles")
            XCTAssertFalse(next.isError, next.content)
            XCTAssertTrue(next.content.contains(graphID))
            let duplicate = try await resume(wake, version: version, instruction: "Read the test XML and check roles")
            XCTAssertTrue(duplicate.isError)
            await host.startRunning()
            await host.block("replan_required", nextMethod: nil, evidence: "same error reworded", currentCheck: true, version: version + 2)
            try await service.drain(ownerUserID: context.ownerUserID)
            let later = try await claimResult(wake, store: store)
            let another = try await resume(later, version: version + 2, instruction: "Try a third phrasing")
            XCTAssertTrue(another.isError)
            let retries = await host.retries
            XCTAssertEqual(retries.count, previous.count + 1)
            XCTAssertTrue(retries.last?.contains("Read the test XML and check roles") == true)
            let created = await host.creates
            XCTAssertEqual(created, 1)
            return
        }
        let rewritten = try await service.manage(context: wake, call: .init(
            id: "rewrite", name: LocalAgentTaskTools.retryTaskName,
            arguments: #"{"task_ref":"\#(graphID)","version":\#(version),"instruction":"Check the remaining local items with a fresh approach."}"#
        ))
        XCTAssertTrue(rewritten.isError, rewritten.content)
        let current = try await store.directTaskResult(wake)
        XCTAssertEqual(current?.taskRef, graphID)
        let finalRetries = await host.retries
        XCTAssertEqual(finalRetries, previous)
    }

    func exerciseRecovery(
        host: DirectTaskHostStub, service: NativeLocalAgentDirectProjectTasks, store: PostgresAgentGroupChatStore,
        context: LocalAgentChatRunContext, registry: AgentToolProviderRegistry, graphID: String,
        preflight: PreflightTurn? = nil, loseReceipt: Bool = false
    ) async throws {
        let owner = context.ownerUserID
        func read() async throws -> [String: LocalAgentJSONValue] {
            let result = try await registry.execute(.init(
                id: "read-status", name: LocalAgentTaskTools.getTaskName,
                arguments: #"{"task_ref":"\#(graphID)"}"#
            ))
            XCTAssertFalse(result.isError, result.content)
            return try JSONDecoder().decode([String: LocalAgentJSONValue].self, from: Data(result.content.utf8))
        }
        await host.block("retry_with_changed_method", version: 3)
        try await service.drain(ownerUserID: owner)
        let first = await host.retries
        XCTAssertEqual(first.count, 1)
        XCTAssertTrue(first.first?.contains("inspect output files") == true)
        let retry = try await read()
        XCTAssertEqual(retry["version"], .number(4))
        XCTAssertEqual(retry["status"], .string("ready"))
        XCTAssertEqual(retry["result_delivery"], .string("automatic_wake"))
        XCTAssertEqual(retry["remote_bound"], .bool(false))
        XCTAssertEqual(retry["capabilities"], .array([.string("project_read"), .string("terminal")]))
        let started = try await store.listMessages(ownerUserID: owner, roomID: context.roomID).compactMap(DirectTaskNotice.init)
        XCTAssertEqual(started.last?.stateHint, .retrying)
        XCTAssertFalse(started.contains { $0.kind == .blocked })
        await host.block("replan_required", nextMethod: "check the local endpoint", version: 5)
        try await service.drain(ownerUserID: owner)
        let second = await host.retries
        XCTAssertEqual(second.count, 2)
        XCTAssertTrue(second.last?.contains("check the local endpoint") == true)
        let replanned = try await read()
        XCTAssertEqual(replanned["status"], .string("ready"))
        XCTAssertEqual(replanned["version"], .number(6))
        await host.block("retry_with_changed_method", nextMethod: "INSPECT  output files", version: 7)
        for _ in 0..<2 { try await service.drain(ownerUserID: owner, reconcileFinished: true) }
        let attempts = await host.retries
        XCTAssertEqual(attempts, second)
        let ended = try await store.listMessages(ownerUserID: owner, roomID: context.roomID).compactMap(DirectTaskNotice.init)
        XCTAssertEqual(ended.filter { $0.kind == .blocked }.map(\.text), ["Saved changes. CLI unavailable, validation pending."])
        let checked = try await read()
        XCTAssertEqual(checked["version"], .number(7))
        XCTAssertEqual(checked["retryable"], .bool(false))
        XCTAssertNil(checked["result_delivery"])
        await host.block("user_action_required", question: "Which account?", version: 8)
        try await service.drain(ownerUserID: owner, reconcileFinished: true)
        let question = try await store.listMessages(ownerUserID: owner, roomID: context.roomID).compactMap(DirectTaskNotice.init)
        let decision = try await read()
        XCTAssertEqual(decision["user_action_kind"], .string("decision"))
        XCTAssertEqual(decision["user_question"], .string("Which account?"))
        XCTAssertEqual(question.last?.stateHint, .userInput)
        XCTAssertTrue(question.last?.text.contains("Which account?") == true)
        // The earlier block is superseded. The only queued result is v8,
        // and reading it must not consume the later user response.
        let projects = try XCTUnwrap(context.selectedProjects)
        var current = try await claimResult(context, store: store)
        let result = try await store.directTaskResult(current)
        XCTAssertEqual(result?.detail, "Saved changes. CLI unavailable, validation pending.\n\nWhich account?")
        XCTAssertEqual(result?.blockerHandling, "verify_user_action")
        let archived = try await store.directTaskArchive(ownerUserID: owner, agentID: context.agentID)
        let blocked = try XCTUnwrap(archived.first { $0.id == graphID })
        XCTAssertTrue(blocked.isTerminal)
        XCTAssertFalse(blocked.canCancel)
        let refreshed = try await service.refreshBlockedActivities(archived, owner: owner, agent: context.agentID)
        let active = try XCTUnwrap(refreshed.first { $0.id == graphID })
        XCTAssertTrue(active.canCancel)
        XCTAssertEqual(active.version, 8)
        let pending = try await store.hasPendingDeliveries(ownerUserID: owner)
        XCTAssertFalse(pending)
        func nextMessage(_ selected: [ProjectAgentMessageProject]) async throws -> LocalAgentChatRunContext {
            _ = try await store.completeManagerCycleDelivery(
                ownerUserID: owner, deliveryID: current.deliveryID, agentID: current.agentID,
                readThroughMessageIDsByRoom: [current.roomID: current.triggerMessageID], nowUnixMs: 200
            )
            let next = try await store.postMessage(ownerUserID: owner, roomID: current.roomID, draft: .init(
                senderKind: .human, senderID: owner,
                content: preflight != nil ? "Continue and check stage" : "Use the test account and continue", selectedProjects: selected
            ))
            let delivery = try await store.claimNextDelivery(ownerUserID: owner, agentID: current.agentID, nowUnixMs: 300)
            let id = UUID()
            let fresh = try LocalAgentChatRunContext(
                ownerUserID: owner, projectID: current.projectID, roomID: current.roomID, agentID: current.agentID,
                deliveryID: XCTUnwrap(delivery).id, triggerMessageID: next.message.id, rootMessageID: next.message.id,
                runID: id.uuidString.lowercased(), hopCount: 0, selectedProjects: selected
            )
            var checkpoint = AgentRunCheckpoint(scope: LocalAgentGroupChatRun.runtimeScope(for: fresh), messages: [])
            checkpoint.id = id
            checkpoint.toolVisibility = AgentToolVisibility(names: LocalAgentCommunicationToolDisclosure.coreNames)
            try await store.saveRun(.init(id: id, context: fresh, modelConfigID: "model", policy: .init(),
                                          checkpoint: checkpoint, createdAtUnixMs: 300, updatedAtUnixMs: 300))
            return fresh
        }
        func resume(_ version: Int) async throws -> AgentToolOutcome {
            try await service.manage(context: current, call: .init(
                id: "retry", name: LocalAgentTaskTools.retryTaskName,
                arguments: #"{"task_ref":"\#(graphID)","version":\#(version),"instruction":"use test account"}"#
            ))
        }
        current = try await nextMessage([projects[0]])
        let outside = try await resume(8)
        XCTAssertTrue(outside.isError)
        let other = try await service.manage(context: current, call: .init(
            id: "outside", name: LocalAgentTaskTools.getTaskName, arguments: #"{"task_ref":"\#(graphID)"}"#
        ))
        XCTAssertFalse(other.isError, other.content)
        let metadata = try JSONDecoder().decode([String: LocalAgentJSONValue].self, from: Data(other.content.utf8))
        XCTAssertEqual(metadata["control_only"], .bool(true))
        XCTAssertEqual(metadata["cancellable"], .bool(true))
        XCTAssertEqual(metadata["retryable"], .bool(false))
        XCTAssertEqual(metadata["version"], .number(8))
        for key in ["progress", "result", "objective_preview", "project_slot", "remote_target", "evidence", "user_question"] {
            XCTAssertNil(metadata[key], key)
        }
        current = try await nextMessage([projects[1]])
        let stale = try await resume(7)
        XCTAssertTrue(stale.isError)
        if loseReceipt {
            try await store.execute("""
                ALTER TABLE local_agent_direct_task_dispatches ADD CONSTRAINT reject_ack_for_test
                CHECK (continuation_message_id IS NULL)
                """)
            do {
                _ = try await resume(8)
                XCTFail("The simulated receipt write must fail")
            } catch AgentGroupChatError.storage {}
            let accepted = await host.retries
            XCTAssertEqual(accepted, second + ["use test account"])
            try await store.execute("ALTER TABLE local_agent_direct_task_dispatches DROP CONSTRAINT reject_ack_for_test")
            await host.block("replan_required", nextMethod: nil, version: 10)
            // A finished dispatch must be reconciled even during an ordinary tick.
            let outstanding = try await store.pendingDirectTasks(ownerUserID: owner)
            XCTAssertEqual(outstanding.first?.pendingResume, true)
            try await service.drain(ownerUserID: owner)
            let reporting = try await store.taskReportingID(owner: owner, graph: graphID)
            XCTAssertEqual(reporting, current.triggerMessageID)
            let secondAttempt = try await resume(10)
            XCTAssertTrue(secondAttempt.isError)
            let retries = await host.retries
            XCTAssertEqual(retries, accepted)
            let pending = try await store.pendingDirectTasks(ownerUserID: owner)
            XCTAssertTrue(pending.isEmpty)
            return
        }
        let resumed = try await resume(8)
        XCTAssertFalse(resumed.isError, resumed.content)
        let sources = await host.resumeSources
        XCTAssertEqual(sources, [preflight != nil ? "Continue and check stage" : "Use the test account and continue"])
        let retryFacts = try JSONDecoder().decode([String: LocalAgentJSONValue].self, from: Data(resumed.content.utf8))
        XCTAssertEqual(retryFacts["result_delivery"], .string("automatic_wake"))
        XCTAssertEqual(retryFacts["same_request"], .bool(true))
        let resumedLookup = try await service.manage(context: current, call: .init(
            id: "resumed", name: LocalAgentTaskTools.getTaskName, arguments: #"{"task_ref":"\#(graphID)"}"#
        ))
        let resumedFacts = try JSONDecoder().decode([String: LocalAgentJSONValue].self, from: Data(resumedLookup.content.utf8))
        XCTAssertEqual(resumedFacts["same_request"], .bool(true))
        XCTAssertEqual(resumedFacts["requires_dispatch_decision"], .bool(false))
        if let preflight {
            if preflight == .later {
                current = try await nextMessage([projects[1]])
                let previous = try await store.taskReportingID(owner: owner, graph: graphID)
                XCTAssertNotEqual(previous, current.triggerMessageID)
            }
            let check = try await service.start(context: current, project: projects[1], call: .init(
                id: "independent", name: LocalAgentTaskTools.startTaskName,
                arguments: #"{"title":"Preflight","objective":"Verify Beta","suggested_method":"try the existing script","remote_target":"stage","capabilities":["project_read"]}"#
            ))
            XCTAssertFalse(check.isError, check.content)
            let rows = try await store.directTaskRequests(ownerUserID: owner, agentID: current.agentID, includeHistory: false)
            XCTAssertEqual(rows.count, 2)
            XCTAssertEqual(rows.compactMap { $0.0.remoteTarget?.id }, ["saved-server"])
            XCTAssertEqual(Set(rows.compactMap { $0.0.work?.ref }).count, preflight == .later ? 2 : 1)
            XCTAssertTrue(rows.allSatisfy { $0.0.input?["supersedes_task_ids"] == nil })
            return
        }
        let repeated = try await resume(8)
        XCTAssertTrue(repeated.isError)
        // A fresh failure and a new tool call ID must not spend one instruction twice.
        await host.block("replan_required", nextMethod: nil, version: 10)
        let duplicate = try await service.manage(context: current, call: .init(
            id: "duplicate", name: LocalAgentTaskTools.retryTaskName,
            arguments: #"{"task_ref":"\#(graphID)","version":10,"instruction":"USE  test account"}"#
        ))
        XCTAssertTrue(duplicate.isError)
        let attemptsAfterRetry = await host.retries
        XCTAssertEqual(attemptsAfterRetry, second + ["use test account"])
        current = try await nextMessage([projects[1]])
        await host.block("unknown_side_effects_needs_review", version: 10)
        let unsafe = try await resume(10)
        XCTAssertTrue(unsafe.isError)
        await host.block("replan_required", review: true, version: 11)
        let review = try await resume(11)
        XCTAssertTrue(review.isError)
        await host.forgetGraph()
        func lookup() async throws -> AgentToolOutcome {
            try await service.manage(context: current, call: .init(
                id: "archived", name: LocalAgentTaskTools.getTaskName,
                arguments: #"{"task_ref":"\#(graphID)"}"#
            ))
        }
        let staleArchive = try await lookup()
        XCTAssertTrue(staleArchive.isError, "A retry superseded the old report")
        let saved = try await store.directTaskRequest(ownerUserID: owner, graphID: graphID)
        _ = try await store.publishDirectTaskResult(
            XCTUnwrap(saved), status: "succeeded", version: 12, content: "**Recovered · 已完成**\n\nFinal report"
        )
        let report = try await lookup()
        XCTAssertFalse(report.isError, report.content)
        let archive = try JSONDecoder().decode([String: LocalAgentJSONValue].self, from: Data(report.content.utf8))
        XCTAssertEqual(archive["archived"], .bool(true))
        XCTAssertEqual(archive["result"], .string("Final report"))
        XCTAssertEqual(archive["retryable"], .bool(false))
        let cannotRecreate = try await resume(12)
        XCTAssertTrue(cannotRecreate.isError)
        let total = await host.retries
        XCTAssertEqual(total, second + ["use test account"])
        let graphs = await host.creates
        XCTAssertEqual(graphs, 1)
    }

    func claimResult(
        _ context: LocalAgentChatRunContext, store: PostgresAgentGroupChatStore
    ) async throws -> LocalAgentChatRunContext {
        _ = try await store.completeManagerCycleDelivery(
            ownerUserID: context.ownerUserID, deliveryID: context.deliveryID, agentID: context.agentID,
            readThroughMessageIDsByRoom: [context.roomID: context.triggerMessageID], nowUnixMs: 150
        )
        let claimed = try await store.claimNextDelivery(
            ownerUserID: context.ownerUserID, agentID: context.agentID, nowUnixMs: 160
        )
        let delivery = try XCTUnwrap(claimed)
        XCTAssertEqual(delivery.triggerKind, .directTaskResult)
        XCTAssertEqual(delivery.messageID, context.triggerMessageID)
        let id = UUID()
        let fresh = try LocalAgentChatRunContext(
            ownerUserID: context.ownerUserID, projectID: context.projectID, roomID: context.roomID, agentID: context.agentID,
            deliveryID: delivery.id, triggerMessageID: delivery.messageID, rootMessageID: delivery.rootMessageID,
            runID: id.uuidString.lowercased(), hopCount: delivery.hopCount, selectedProjects: context.selectedProjects
        )
        var checkpoint = AgentRunCheckpoint(scope: LocalAgentGroupChatRun.runtimeScope(for: fresh), messages: [])
        checkpoint.id = id
        checkpoint.toolVisibility = AgentToolVisibility(names: LocalAgentCommunicationToolDisclosure.coreNames)
        try await store.saveRun(.init(id: id, context: fresh, modelConfigID: "model", policy: .init(),
                                      checkpoint: checkpoint, createdAtUnixMs: 160, updatedAtUnixMs: 160))
        return fresh
    }
}
