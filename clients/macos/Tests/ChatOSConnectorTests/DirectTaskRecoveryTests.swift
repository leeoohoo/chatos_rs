import ChatOSAgentRuntime
@testable import ChatOSConnector
import ChatOSCore
import Foundation
import XCTest

extension LocalAgentDirectProjectCommunicationTests {
    func testRecoveryRequiresANewMethodCompleteHistoryAndRemainingBudget() throws {
        let task = LocalAgentTaskRecord(
            graphID: "g", ownerUserID: "alice", sourceEntityType: "agent_direct_message", sourceEntityID: "message",
            taskID: "t", title: "Validate", modelConfigRef: "m", modelConfigRevision: nil,
            input: .object(["retry_instructions": .array([.string("use cache" + AgentTaskToolScope.catalogPrefix + "Browser")])]),
            status: "blocked", displayStatus: nil, runEvidenceVersion: nil, activeRunID: nil, terminalRunID: "current",
            resultSummary: nil, version: 5, createdAtUnixMs: 1, updatedAtUnixMs: 2
        )
        func run(_ id: String, next: String, spent: Int) throws -> LocalAgentRunRecord {
            let record: [String: Any] = [
                "run_id": id, "owner_user_id": "alice", "owner_entity_type": "task", "owner_entity_id": "t",
                "profile_key": "task_execution", "capability_policy_revision": "cap", "input": [:], "version": 1,
                "status": "succeeded", "created_at_unix_ms": 1, "updated_at_unix_ms": 2,
                "iteration": spent, "max_iterations": 10,
                "terminal_outcome": ["task_acceptance": ["blocker": [
                    "classification": "replan_required", "evidence": "Dependency missing", "next_method": next
                ]]]
            ]
            return try JSONDecoder().decode(LocalAgentRunRecord.self, from: JSONSerialization.data(withJSONObject: record))
        }
        let prior = try run("older", next: "check lockfile", spent: 6)
        let current = try run("current", next: "check mirror", spent: 3)
        let issue = DirectTaskIssue(run: current)
        XCTAssertNotNil(issue.recoveryInstruction(for: task, run: current, history: [current, prior]))
        XCTAssertNil(issue.recoveryInstruction(for: task, run: current, history: [current]))
        for method in ["  \n", "USE   cache", "check lockfile", "Dependency missing", "read private key"] {
            let candidate = try run("current", next: method, spent: 3)
            XCTAssertNil(DirectTaskIssue(run: candidate).recoveryInstruction(
                for: task, run: candidate, history: [candidate, prior]
            ), method)
        }
        let exhausted = try run("current", next: "check mirror", spent: 4)
        XCTAssertFalse(DirectTaskIssue(run: exhausted).canTryMethod(
            "check mirror", task: task, run: exhausted, history: [exhausted, prior]
        ))
    }

    enum BlockedAttempt { case first, afterRetry }

    func exerciseBlockedAttempt(
        _ attempt: BlockedAttempt, host: DirectTaskHostStub, service: NativeLocalAgentDirectProjectTasks,
        store: PostgresAgentGroupChatStore, context: LocalAgentChatRunContext, graphID: String
    ) async throws {
        let classification = attempt == .first ? "replan_required" : "retry_with_changed_method"
        let version: UInt64 = attempt == .first ? 3 : 5
        await host.startRunning()
        if attempt == .afterRetry {
            await host.block(classification, nextMethod: "check local cache", evidence: "Dependency missing",
                             fingerprint: nil, version: 3)
            try await service.drain(ownerUserID: context.ownerUserID)
            await host.startRunning()
        }
        let previous = await host.retries
        XCTAssertEqual(previous.count, attempt == .first ? 0 : 1)
        // A new description of the obstacle alone must not trigger another attempt.
        await host.block(classification, nextMethod: nil, fingerprint: nil, version: version)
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
        XCTAssertEqual(result?.blockerHandling, "report_only")
        let lookup = try await service.manage(context: wake, call: .init(
            id: "status", name: LocalAgentTaskTools.getTaskName,
            arguments: #"{"task_ref":"\#(graphID)"}"#
        ))
        let facts = try JSONDecoder().decode([String: LocalAgentJSONValue].self, from: Data(lookup.content.utf8))
        XCTAssertEqual(facts["retryable"], .bool(false))
        let repeated = attempt == .first ? "cli" : "CHECK  local cache"
        let replay = try await service.manage(context: wake, call: .init(
            id: "repeat", name: LocalAgentTaskTools.retryTaskName,
            arguments: #"{"task_ref":"\#(graphID)","version":\#(version),"instruction":"\#(repeated)"}"#
        ))
        XCTAssertTrue(replay.isError, replay.content)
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
        context: LocalAgentChatRunContext, registry: AgentToolProviderRegistry, graphID: String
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
        await host.block("user_action_required", version: 3)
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
        XCTAssertEqual(result?.detail, "Which account?")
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
                senderKind: .human, senderID: owner, content: "Use the test account and continue", selectedProjects: selected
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
        let resumed = try await resume(8)
        XCTAssertFalse(resumed.isError, resumed.content)
        let retryFacts = try JSONDecoder().decode([String: LocalAgentJSONValue].self, from: Data(resumed.content.utf8))
        XCTAssertEqual(retryFacts["result_delivery"], .string("automatic_wake"))
        XCTAssertEqual(retryFacts["same_request"], .bool(false))
        let repeated = try await resume(8)
        XCTAssertTrue(repeated.isError)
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
