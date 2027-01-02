import ChatOSAgentRuntime
@testable import ChatOSConnector
import ChatOSCore
import Foundation
import XCTest

final class DirectTaskResultTests: XCTestCase {
    func testTenStepsRetainOriginalCommitmentsAndUpdatesAcrossRestartWithoutUnrelatedWork() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("work-\(UUID())")
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("chat.db")
        let store = try await NativeAgentGroupChatService(databaseURL: url).store()
        let agent = try await store.createAgent(ownerUserID: "alice",
            draft: .init(name: "小川", rolePrompt: "Review", modelConfigID: "model", thinkingLevel: "high"))
        let room = try await store.openHumanAgentDirect(ownerUserID: "alice", agentID: agent.id)
        let alpha = ProjectAgentMessageProject(id: "alpha", name: "Alpha")
        let beta = ProjectAgentMessageProject(id: "beta", name: "Beta")
        let start = try await store.postMessage(ownerUserID: "alice", roomID: room.id,
            draft: .init(senderKind: .human, senderID: "alice", content: "Publish the app", selectedProjects: [alpha,beta]))
        let claimed = try await store.claimNextDelivery(ownerUserID: "alice", agentID: agent.id, nowUnixMs: 1)
        let source = try LocalAgentChatRunContext(ownerUserID: "alice", projectID: room.projectID, roomID: room.id,
            agentID: agent.id, deliveryID: XCTUnwrap(claimed?.id), triggerMessageID: start.message.id,
            rootMessageID: start.message.id, runID: UUID().uuidString, hopCount: 0, selectedProjects: [alpha,beta])
        let work = AgentWorkBinding(source)
        let unrelated = AgentWorkBinding(source, separate: "unrelated")
        XCTAssertNotEqual(work.ref, unrelated.ref)
        _ = try await store.postMessage(ownerUserID: "alice", roomID: room.id, draft: .init(
            senderKind: .agent, senderID: agent.id, content: "I will check the live version",
            replyToMessageID: start.message.id, sourceRunID: source.runID, causationID: source.deliveryID,
            rootMessageID: start.message.id, selectedProjects: [alpha,beta]))
        var refs = [String]()
        for index in 0..<13 {
            var request = makeRequest(String(index, radix: 16), source: source, project: index == 11 ? beta : alpha,
                                      original: start.message.content)
            request.work = index == 10 ? unrelated : work
            if index == 12 { request.remoteTarget = .init(id:"unrelated-server",version:1) }
            try await store.saveDirectTaskRequest(request)
            refs.append(request.graphID)
            let status = index == 5 ? "failed" : "succeeded"
            let label = index == 5 ? "执行失败" : "已完成"
            _ = try await store.publishDirectTaskResult(request, status: status, version: 2,
                content: "**Build · \(label)**\n\nverified-step-\(index)-end")
        }
        var active = makeRequest("d", source: source, project: alpha, original: start.message.content)
        active.work = work
        try await store.saveDirectTaskRequest(active)
        try await store.recordDirectTaskPublication(ownerUserID: "alice", graphID: active.graphID,
                                                    status: "running", version: 2, finished: false)
        for cursor in [1, 2, 1] {
            _ = try await store.publishDirectProgress(active, version: 2, status: "progress-\(cursor)",
                                                      content: "**Build · 进度**\n\nprogress-event-\(cursor)")
        }
        let correction = try await store.postMessage(ownerUserID: "alice", roomID: room.id,
            draft: .init(senderKind: .human, senderID: "alice", content: "Leave production unchanged",
                         selectedProjects: [beta,alpha]))
        for ref in refs.prefix(2) {
            try await store.linkWorkMessage(owner: "alice", graph: ref, message: correction.message.id)
        }
        let reopened = try await NativeAgentGroupChatService(databaseURL: url).store()
        let value = try await reopened.workContext(work, context: source, project: alpha, remote: nil)
        let snapshot = String(decoding: try JSONEncoder().encode(value), as: UTF8.self)
        XCTAssertEqual(snapshot.components(separatedBy: "Leave production unchanged").count, 2)
        XCTAssertTrue(snapshot.contains("I will check the live version"))
        XCTAssertTrue(snapshot.contains("progress-event-2"))
        XCTAssertFalse(snapshot.contains("progress-event-1"))
        try await reopened.recordDirectTaskPublication(ownerUserID: "alice", graphID: active.graphID,
                                                       status: "ready", version: 3, finished: false)
        let retry = try await reopened.workContext(work, context: source, project: alpha, remote: nil)
        let ready = String(decoding: try JSONEncoder().encode(retry), as: UTF8.self)
        XCTAssertFalse(ready.contains("progress-event"))
        XCTAssertTrue(ready.contains(active.graphID))
        for i in 0..<13 { XCTAssertEqual(snapshot.contains("verified-step-\(i)-end"), i < 10, "step \(i)") }
        XCTAssertTrue(snapshot.contains(refs[11]) && snapshot.contains(refs[12]))
        XCTAssertFalse(snapshot.contains(refs[10]))
        XCTAssertFalse(snapshot.contains("unrelated-server"))
        XCTAssertFalse(snapshot.contains("tool_options"))
        let separate = try await reopened.workContext(unrelated, context: source, project: alpha, remote: nil)
        let other = String(decoding: try JSONEncoder().encode(separate), as: UTF8.self)
        XCTAssertFalse(other.contains("Leave production unchanged"))
        XCTAssertTrue(other.contains("verified-step-10-end"))
        XCTAssertFalse(other.contains("verified-step-0-end"))
        XCTAssertFalse(other.contains(active.graphID))
    }

    func testEvidenceSurvivesTurnsWithoutAnExplicitObstacle() throws {
        let history = try ["Checked credentials", "Alias absent", "Alias absent", "Build succeeded"].map {
            try XCTUnwrap(AgentRequestReport.read(["state": "in_progress", "evidence": $0]))
        }
        let latest = try XCTUnwrap(AgentRequestReport.timeline(history))
        XCTAssertEqual(latest.priorEvidence, ["Checked credentials", "Alias absent"])
        XCTAssertEqual(latest.evidence, "Build succeeded")
        XCTAssertNil(latest.constraint)
        XCTAssertEqual(latest.state, .inProgress)
    }

    func testReportsRetainDistinctPriorObservationsUntilExplicitResolution() throws {
        func make(_ origin: String, _ reason: String) throws -> AgentRequestReport {
            try XCTUnwrap(AgentRequestReport.read(["state": "in_progress", "constraint": reason,
                "constraint_origin": origin, "evidence": "earlier test"]))
        }
        let first = try make("environment", "No alias")
        let method = try make("agent_choice", "No approval file")
        let ref = try XCTUnwrap(first.constraintRef)
        var reports = [first, first, method]
        let next = try XCTUnwrap(AgentRequestReport.timeline(reports))
        XCTAssertEqual(next.priorConstraints?.map(\.constraint), ["No alias"])
        XCTAssertEqual(next.priorConstraints?.first?.origin, .environment)
        XCTAssertEqual(next.constraintOrigin, .agentChoice)
        reports += try (1...9).map { try make("project", "Check \($0)") }
        let long = try XCTUnwrap(AgentRequestReport.timeline(reports))
        XCTAssertEqual(long.priorConstraints?.first?.ref, ref)
        XCTAssertEqual(long.omittedConstraints, 4)
        let resolved = try XCTUnwrap(AgentRequestReport.read(["state": "in_progress", "evidence": "Connected",
                                                               "resolved_constraints": [ref]]))
        XCTAssertEqual(AgentRequestReport.timeline(reports + [resolved])?.priorConstraints?.first?.origin, .agentChoice)
        XCTAssertEqual(AgentRequestReport.timeline(reports + [resolved, first])?.constraintRef, ref)
    }

    private func makeRequest(
        _ letter: String, source: LocalAgentChatRunContext, project: ProjectAgentMessageProject, original: String
    ) -> LocalAgentDirectTaskRequest {
        let hash = String(repeating: letter, count: 64)
        return LocalAgentDirectTaskRequest(
            graphID: "agent-direct-graph-" + hash, source: source, project: project,
            computerFileReadWrite: false, signature: "fixture", command: .object([
                "tasks": .array([.object([
                    "task_id": .string("agent-direct-task-" + hash),
                    "input": .object(["source_user_message": .string(original)])
                ])])
            ])
        )
    }

    func testContinuationKeepsAcceptanceAndGroupsSiblingResultsWithoutChangingAuthority() async throws {
        try await checkContinuation()
    }

    func testReorderedContinuationProjectsKeepTheSameRequest() async throws {
        try await checkContinuation(reorder: true)
    }

    func testContinuationAfterRunningEventDoesNotRollBackStatus() async throws {
        try await checkContinuation(lateAck: true)
    }

    func testNarrowedContinuationStillCountsTheSameTarget() async throws {
        try await checkContinuation(narrow: true)
    }

    private func checkContinuation(reorder: Bool = false, lateAck: Bool = false, narrow: Bool = false) async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("continuation-\(UUID())")
        defer { try? FileManager.default.removeItem(at: folder) }
        let service = NativeAgentGroupChatService(databaseURL: folder.appendingPathComponent("chat.db"))
        let store = try await service.store()
        let agent = try await store.createAgent(ownerUserID: "alice", draft: .init(name: "Agent", rolePrompt: "Review", modelConfigID: "test"))
        let room = try await store.openHumanAgentDirect(ownerUserID: "alice", agentID: agent.id)
        let project = ProjectAgentMessageProject(id: "a", name: "Alpha")
        let initial = [project, ProjectAgentMessageProject(id: "b", name: "Beta")]
        func send(_ text: String, selection: [ProjectAgentMessageProject]) async throws -> LocalAgentChatRunContext {
            let post = try await store.postMessage(ownerUserID: "alice", roomID: room.id,
                draft: .init(senderKind: .human, senderID: "alice", content: text, selectedProjects: selection))
            let claim = try await store.claimNextDelivery(ownerUserID: "alice", agentID: agent.id, nowUnixMs: 1)
            return try LocalAgentChatRunContext(ownerUserID: "alice", projectID: room.projectID, roomID: room.id,
                agentID: agent.id, deliveryID: XCTUnwrap(claim?.id), triggerMessageID: post.message.id,
                rootMessageID: post.message.id, runID: UUID().uuidString, hopCount: 0, selectedProjects: selection)
        }
        func finish(_ context: LocalAgentChatRunContext, state: AgentRequestReport.State = .inProgress) async throws {
            _ = try await store.completeManagerCycleDelivery(ownerUserID: "alice", deliveryID: context.deliveryID,
                agentID: agent.id, readThroughMessageIDsByRoom: [room.id: context.triggerMessageID], nowUnixMs: 2,
                requestReport: .init(state: state, evidence: "check", constraintOrigin: nil,
                                     constraint: nil, alternative: nil, nextStep: nil))
        }
        let first = try await send("Validate the order", selection: initial)
        let hash = String(repeating: "a", count: 64)
        var prior = LocalAgentDirectTaskRequest(graphID: "agent-direct-graph-" + hash, source: first, project: project,
            computerFileReadWrite: false, signature: "fixture", command: .object([
                "tasks": .array([.object(["task_id": .string("agent-direct-task-" + hash), "input": .object([
                    "source_user_message": .string("Validate the order"), "objective": .string("Test workflow"),
                    "acceptance_criteria": .array([.string("Order received")])
                ])])])
            ]), environment: "18362")
        if lateAck { prior.work = AgentWorkBinding(first) }
        try await store.saveDirectTaskRequest(prior)
        try await finish(first, state: .blocked)
        let next = try await send("Continue and check the server", selection: narrow ? [project] : (reorder ? Array(initial.reversed()) : initial))
        _ = try await store.publishDirectTaskResult(prior, status: "blocked", version: 2, content: "**Check · 等待回复**\n\nOld question")
        if lateAck {
            try await store.recordDirectTaskPublication(ownerUserID: "alice", graphID: prior.graphID,
                status: "running", version: 4, finished: false)
        }
        try await store.recordDirectTaskPublication(ownerUserID: "alice", graphID: prior.graphID,
            status: "retry_scheduled", version: 3, finished: false, continuationID: next.triggerMessageID,
            continuationNote: "Use the existing entry")
        let scheduled = try await store.directTaskInbox(next)
        XCTAssertEqual(scheduled?.first?.status, lateAck ? "running" : "ready")
        XCTAssertEqual(scheduled?.first?.finished, false)
        XCTAssertNil(scheduled?.first?.blockerHandling)
        XCTAssertNil(scheduled?.first?.detail)
        XCTAssertEqual(scheduled?.first?.sourceMessage?.content, narrow ? nil : "Validate the order")
        XCTAssertEqual(scheduled?.first?.sourceMessage?.senderKind, narrow ? nil : .human)
        var sibling = makeRequest("b", source: next, project: project, original: "Check the server")
        sibling.work = prior.work
        try await store.saveDirectTaskRequest(sibling)
        _ = try await store.publishDirectProgress(sibling, version: 1, status: "running-v1",
                                                   content: "**Server check · 开始执行**")
        try await finish(next)
        _ = try await store.publishDirectTaskResult(prior, status: "succeeded", version: 5, content: "**Check · 已完成**")
        if lateAck {
            // Even a duplicate ack carrying another instruction must not rewrite
            // the current continuation or bring the completed graph back to ready.
            for version: UInt64 in [2, 3] {
                try await store.recordDirectTaskPublication(ownerUserID: "alice", graphID: prior.graphID,
                    status: "retry_scheduled", version: version, finished: false, continuationID: first.triggerMessageID,
                    continuationNote: "Outdated instruction")
            }
        }
        let delivery = try await store.claimNextDelivery(ownerUserID: "alice", agentID: agent.id, nowUnixMs: 3)
        let wake = try LocalAgentChatRunContext(ownerUserID: "alice", projectID: room.projectID, roomID: room.id,
            agentID: agent.id, deliveryID: XCTUnwrap(delivery?.id), triggerMessageID: first.triggerMessageID,
            rootMessageID: first.rootMessageID, runID: UUID().uuidString, hopCount: 0, selectedProjects: initial)
        let result = try await store.directTaskResult(wake)
        XCTAssertEqual(result?.status, "succeeded")
        XCTAssertEqual(result?.finished, true)
        XCTAssertEqual(result?.otherPending, 1)
        XCTAssertEqual(result?.acceptanceCriteria, ["Order received"])
        XCTAssertEqual(result?.previousAgentReport?.state, narrow ? nil : .inProgress)
        let handoff = try await store.taskHandoff(wake, project: project, remote: nil)
        guard case let .object(fields)? = handoff?.value else { return XCTFail("No prior execution snapshot") }
        XCTAssertEqual(fields["status_scope"], .string("task_execution"))
        XCTAssertEqual(fields["previous_agent_report"] == nil, narrow)
        XCTAssertNil(fields["tool_options"])
        let other = try await store.taskHandoff(wake, project: initial[1], remote: nil)
        XCTAssertNil(other)
        let changed = try await store.taskHandoff(wake, project: project, remote: .init(id: "unrelated", version: 1))
        XCTAssertNil(changed)
        XCTAssertEqual(result?.taskVersion, 5)
        XCTAssertEqual(result?.environment, "18362")
        XCTAssertEqual(result?.latestInstruction, "Use the existing entry")
        XCTAssertEqual(result?.continuationRequest, "Continue and check the server")
        let inbox = try await store.directTaskInbox(wake, result: result)
        XCTAssertEqual(inbox?.first?.sameRequest, true)
        XCTAssertEqual(inbox?.map(\.taskRef), [sibling.graphID])
        XCTAssertEqual(inbox?.first?.finished, false)
        let receiptID = try XCTUnwrap(result?.receiptID)
        XCTAssertFalse(String(decoding: try JSONEncoder().encode(result), as: UTF8.self).contains(receiptID))
        let page = try await store.directTaskPage(wake, before: nil)
        guard case let .array(items) = page["tasks"] else { return XCTFail("Missing related tasks") }
        XCTAssertEqual(items.count, 2)
        for case let .object(task) in items { XCTAssertEqual(task["same_request"], .bool(true)) }
        XCTAssertFalse(String(decoding: try JSONEncoder().encode(result), as: UTF8.self).contains(next.triggerMessageID))
        let control = try await store.isDirectControlTurn(wake)
        XCTAssertFalse(control)
        // A task result cannot supersede siblings. Listing them as retained
        // must describe the same follow-up as omitting the list altogether.
        let base: [String: Any] = ["title": "Follow up", "objective": "Check migration"]
        var retained = base
        retained["keep_task_refs"] = [sibling.graphID]
        let effective = try DirectTaskDecisions.resultArguments(retained)
        XCTAssertTrue(try DirectTaskDecisions(effective).keep.isEmpty)
        XCTAssertEqual(try DirectTaskDecisions(retained).keep, [sibling.graphID])
        func signature(_ args: [String: Any]) throws -> String {
            let bytes = try JSONSerialization.data(withJSONObject: args)
            let call = AgentToolCall(id: UUID().uuidString, name: LocalAgentTaskTools.startTaskName,
                                     arguments: String(decoding: bytes, as: UTF8.self))
            return try AgentTaskCallIdentity(context: wake, project: project, call: call, arguments: args).signature
        }
        XCTAssertEqual(try signature(effective), try signature(base))
        retained["replaces"] = [["task_ref": prior.graphID, "version": 5]]
        XCTAssertThrowsError(try DirectTaskDecisions.resultArguments(retained))
        XCTAssertThrowsError(try DirectTaskDecisions.resultArguments(["keep_task_refs": [sibling.graphID, sibling.graphID]]))
        try await store.recordDirectTaskPublication(ownerUserID: "alice", graphID: sibling.graphID,
            status: "blocked", version: 2, finished: true)
        let checked = try await store.directTaskResult(wake)
        XCTAssertEqual(checked?.otherPending, 0)
        XCTAssertEqual(checked?.otherUnresolved, 1)
        XCTAssertEqual(checked?.unresolvedTaskRefs, [sibling.graphID])
        try await finish(wake, state: .needsInput)
        let reports = try await store.previousRequestReports(wake, messageIDs: [first.triggerMessageID, next.triggerMessageID])
        XCTAssertEqual(reports[first.triggerMessageID]?.state, .blocked)
        XCTAssertEqual(reports[next.triggerMessageID]?.state, narrow ? nil : .needsInput)
        if let work = prior.work {
            let later = try await send("Continue", selection: initial)
            let delivery = try await store.delivery(ownerUserID: "alice", deliveryID: later.deliveryID)
            let message = try await store.message(ownerUserID: "alice", roomID: room.id, messageID: later.triggerMessageID)
            let resolved = try await store.resolveWork(later, delivery: XCTUnwrap(delivery), trigger: XCTUnwrap(message),
                                                       previous: prior.graphID, separate: nil, predecessor: nil)
            XCTAssertEqual(resolved, work)
            let snapshot = try await store.workContext(resolved, context: later, project: project, remote: nil)
            guard case let .object(fields) = snapshot, case let .object(last)? = fields["last_assessment"],
                  case let .object(report)? = last["report"], case let .object(original)? = fields["original_message"]
            else { return XCTFail("The original message or prior assessment was lost on a new turn") }
            XCTAssertEqual(report["state"], .string("needs_input"))
            XCTAssertEqual(original["content"], .string("Validate the order"))
            let otherTarget = try await store.workContext(resolved, context: later, project: project,
                                                          remote: .init(id: "another", version: 1))
            guard case let .object(other) = otherTarget else { return XCTFail("Expected work context") }
            XCTAssertNil(other["last_assessment"])
        }
    }

    func testResultDuringInferenceRefreshesOnlyUnsentReplyInProcessAndInWorker() async throws {
        try await exerciseLiveResult(runtime: AgentRuntime(), group: true)
        guard let worker = ProcessInfo.processInfo.environment["CHATOS_TEST_AGENT_WORKER_PATH"] else {
            throw XCTSkip("Requires ChatOSAgentWorker")
        }
        try await exerciseLiveResult(runtime: AgentWorkerProcessClient(executableURL: URL(fileURLWithPath: worker)), group: false)
    }

    private func exerciseLiveResult(runtime: any AgentRuntimeExecuting, group: Bool) async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("live-result-\(UUID())")
        let suite = "live-result-\(UUID())"
        defer {
            try? FileManager.default.removeItem(at: folder)
            UserDefaults.standard.removePersistentDomain(forName: suite)
        }
        let service = NativeAgentGroupChatService(databaseURL: folder.appendingPathComponent("chat.db"))
        let store = try await service.store()
        let agent = try await store.createAgent(ownerUserID: "alice",
            draft: .init(name: "Agent", rolePrompt: "Review", modelConfigID: "test"))
        let room = if group {
            try await store.createGroupChat(ownerUserID: "alice", name: "Test", agentIDs: [agent.id])
        } else {
            try await store.openHumanAgentDirect(ownerUserID: "alice", agentID: agent.id)
        }
        let project = ProjectAgentMessageProject(id: "alpha", name: "Alpha")
        let post = try await store.postMessage(ownerUserID: "alice", roomID: room.id, draft: .init(
            senderKind: .human, senderID: "alice", content: "Check", mentionedAgentIDs: [agent.id], selectedProjects: [project]
        ))
        let id = try XCTUnwrap(post.deliveries.first?.id)
        let model = LiveResultModel {
            let run = try await store.run(ownerUserID: "alice", deliveryID: id)
            let source = try XCTUnwrap(run?.context)
            for (letter, status, label) in [("a", "succeeded", "已完成"), ("b", "blocked", "执行受阻")] {
                let hash = String(repeating: letter, count: 64)
                let request = LocalAgentDirectTaskRequest(
                    graphID: "agent-direct-graph-" + hash, source: source, project: project,
                    computerFileReadWrite: false, signature: "fixture", command: .object([
                        "tasks": .array([.object([
                            "task_id": .string("agent-direct-task-" + hash),
                            "input": .object(["source_user_message": .string("Check"),
                                "tool_options": .object(["enabled_builtin_kinds": .array([.string("CodeMaintainerRead")])])])
                        ])])
                    ])
                )
                try await store.saveDirectTaskRequest(request)
                _ = try await store.publishDirectTaskResult(request, status: status, version: 2,
                    content: "**\(letter) · \(label)**\n\nlive-evidence-\(letter)")
            }
        }
        let scheduler = LocalAgentGroupChatScheduler(service: service, services: LiveResultServices(model: model),
            settings: AgentSettingsStore(suiteName: suite), runtime: runtime, progressiveCommunication: true)
        let receipts = try await scheduler.drainCommunications(ownerUserID: "alice", maximumRuns: 1)
        XCTAssertEqual(receipts.first?.outcome, .completed, receipts.first?.detail ?? "")
        let messages = try await store.listMessages(ownerUserID: "alice", roomID: room.id)
        XCTAssertEqual(messages.filter { $0.senderKind == .agent && DirectTaskNotice($0) == nil }.map(\.content), ["Updated"])
        let run = try await store.run(ownerUserID: "alice", deliveryID: id)
        let saved = try XCTUnwrap(run)
        XCTAssertEqual(saved.events.filter { $0.kind == "live_context_changed" }.count, 1)
        XCTAssertNil(saved.checkpoint.receipts["stale"])
        XCTAssertFalse(saved.checkpoint.messages.contains { $0.content.contains("live-evidence-") })
        let pending = try await store.claimNextDelivery(ownerUserID: "alice", agentID: agent.id, nowUnixMs: 200)
        let remaining = try XCTUnwrap(pending)
        XCTAssertEqual(remaining.deduplicationKey, "direct-task-result:agent-direct-graph-" + String(repeating: "b", count: 64) + ":2")
        _ = try await store.failDelivery(ownerUserID: "alice", deliveryID: remaining.id, error: "fixture", nowUnixMs: 201)
        let unhandled = try await store.hasPendingDeliveries(ownerUserID: "alice")
        XCTAssertFalse(unhandled)
    }

    func testResultSurvivesRestartReadsExactTaskAndCanFinishSilentlyOrReply() async throws {
        try await exerciseRestart(runtime: AgentRuntime())
    }

    func testWorkerReceivesTheResultBeforeItsFirstModelRequest() async throws {
        guard let worker = ProcessInfo.processInfo.environment["CHATOS_TEST_AGENT_WORKER_PATH"] else {
            throw XCTSkip("Requires ChatOSAgentWorker")
        }
        try await exerciseRestart(runtime: AgentWorkerProcessClient(executableURL: URL(fileURLWithPath: worker)))
    }

    private func exerciseRestart(runtime: any AgentRuntimeExecuting) async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("direct-result-\(UUID())")
        let suite = "direct-result-\(UUID())"
        defer {
            try? FileManager.default.removeItem(at: folder)
            UserDefaults.standard.removePersistentDomain(forName: suite)
        }
        let url = folder.appendingPathComponent("chat.db")
        let service = NativeAgentGroupChatService(databaseURL: url)
        let store = try await service.store()
        let agent = try await store.createAgent(
            ownerUserID: "alice", draft: .init(name: "Agent", rolePrompt: "Review", modelConfigID: "test")
        )
        let room = try await store.openHumanAgentDirect(ownerUserID: "alice", agentID: agent.id)
        let project = ProjectAgentMessageProject(id: "alpha", name: "Alpha")
        let other = ProjectAgentMessageProject(id: "beta", name: "Beta")
        func post(_ content: String, _ selection: [ProjectAgentMessageProject]) async throws -> AgentGroupChatPostResult {
            try await store.postMessage(ownerUserID: "alice", roomID: room.id, draft: .init(
                senderKind: .human, senderID: "alice", content: content, selectedProjects: selection
            ))
        }
        let original = try await post("Check Alpha", [project])
        let first = try await store.claimNextDelivery(ownerUserID: "alice", agentID: agent.id, nowUnixMs: 1)
        let context = try LocalAgentChatRunContext(
            ownerUserID: "alice", projectID: room.projectID, roomID: room.id, agentID: agent.id,
            deliveryID: XCTUnwrap(first?.id), triggerMessageID: original.message.id,
            rootMessageID: original.message.id, runID: UUID().uuidString, hopCount: 0, selectedProjects: [project]
        )
        func request(_ letter: String) async throws -> LocalAgentDirectTaskRequest {
            let req = makeRequest(letter, source: context, project: project, original: original.message.content)
            try await store.saveDirectTaskRequest(req)
            return req
        }
        let cancelled = try await request("e")
        _ = try await store.publishDirectTaskResult(cancelled, status: "cancelled", version: 1, content: "**e · 已取消**")
        let pending = try await store.hasPendingDeliveries(ownerUserID: "alice")
        XCTAssertFalse(pending)
        var expected = Set<String>()
        for name in ["a", "b", "c", "d"] {
            let req = try await request(name)
            expected.insert(req.graphID)
            if name == "a" {
                // Simulate a queue write failure after the message insert.
                try await store.execute("""
                    ALTER TABLE project_agent_deliveries ADD CONSTRAINT reject_result_for_test
                    CHECK (trigger_kind <> 'direct_task_result')
                    """)
                do {
                    _ = try await store.publishDirectTaskResult(
                        req, status: "blocked", version: 2, content: "**a · 执行受阻**"
                    )
                    XCTFail("A partial result must roll back")
                } catch AgentGroupChatError.storage {}
                try await store.execute("ALTER TABLE project_agent_deliveries DROP CONSTRAINT reject_result_for_test")
                let rolledBack = try await store.listMessages(ownerUserID: "alice", roomID: room.id)
                XCTAssertFalse(rolledBack.contains { $0.content.contains("执行受阻") })
                let unpublished = try await store.pendingDirectTasks(ownerUserID: "alice")
                XCTAssertEqual(unpublished.map(\.request.graphID), [req.graphID])
                _ = try await store.publishDirectTaskResult(req, status: "blocked", version: 2, content: "**a · 执行受阻**")
                try await store.recordDirectTaskPublication(
                    ownerUserID: "alice", graphID: req.graphID, status: "retry_scheduled", version: 3, finished: false
                )
                let stale = try await store.publishDirectTaskResult(req, status: "blocked", version: 2, content: "**a · 执行受阻**")
                XCTAssertFalse(stale)
            }
            let status = name == "d" ? "failed" : "succeeded"
            let label = name == "d" ? "执行失败" : "已完成"
            let content = "**\(name) · \(label)**\n\nresult-\(name)"
            for accepted in [true, false] {
                let result = try await store.publishDirectTaskResult(req, status: status, version: 4, content: content)
                XCTAssertEqual(result, accepted)
            }
        }
        let archive = try await store.directTaskArchive(ownerUserID: "alice", agentID: agent.id)
        XCTAssertEqual(archive.count, 5)
        let slice = try await store.directTaskArchivePage(ownerUserID: "alice", agentID: agent.id, offset: 2, limit: 2)
        XCTAssertEqual(slice.total, 5)
        XCTAssertEqual(slice.items, Array(archive[2..<4]))
        let foreign = try await store.directTaskArchivePage(ownerUserID: "bob", agentID: agent.id, offset: 0, limit: 10)
        XCTAssertEqual(foreign.total, 0)
        let firstID = try XCTUnwrap(archive.first(where: { $0.id.hasSuffix("a") })?.id)
        let report = try await store.directTaskReport(ownerUserID: "alice", agentID: agent.id, roomID: room.id, graphID: firstID)
        XCTAssertEqual(report.map(\.kind), [.blocked, .succeeded])
        XCTAssertEqual(report.last?.text, "result-a")
        do {
            _ = try await store.directTaskReport(ownerUserID: "alice", agentID: "another", roomID: room.id, graphID: firstID)
            XCTFail("Report must remain scoped")
        } catch AgentGroupChatError.notFound {}
        let page = try await store.pageRecentMessages(ownerUserID: "alice", roomID: room.id, limit: 1, excludingTaskReceipts: true)
        XCTAssertFalse(page.hasMore)
        XCTAssertEqual(page.messages.map(\.id), [original.message.id])
        let next = try await post("Please keep the report local", [project])
        let unrelated = try await post("Beta-only message", [other])
        let occupied = try await store.claimNextDelivery(ownerUserID: "alice", agentID: agent.id, nowUnixMs: 2)
        XCTAssertNil(occupied)
        _ = try await store.completeManagerCycleDelivery(
            ownerUserID: "alice", deliveryID: context.deliveryID, agentID: agent.id,
            readThroughMessageIDsByRoom: [room.id: original.message.id], nowUnixMs: 3
        )

        let restarted = NativeAgentGroupChatService(databaseURL: url)
        let scheduler = LocalAgentGroupChatScheduler(
            service: restarted, services: ResultServices(), settings: AgentSettingsStore(suiteName: suite),
            runtime: runtime, progressiveCommunication: true
        )
        let runs = try await scheduler.drainCommunications(ownerUserID: "alice", maximumRuns: 4)
        XCTAssertEqual(runs.count, 4)
        for (index, receipt) in runs.enumerated() {
            XCTAssertEqual(receipt.outcome, .completed, receipt.detail ?? "")
            XCTAssertEqual(receipt.agentID, agent.id)
            let delivery = try await store.delivery(ownerUserID: "alice", deliveryID: receipt.deliveryID)
            XCTAssertEqual(delivery?.triggerKind, .directTaskResult)
            XCTAssertEqual(delivery?.messageID, original.message.id)
            let run = try await store.run(ownerUserID: "alice", deliveryID: receipt.deliveryID)
            let checkpoint = try XCTUnwrap(run?.checkpoint)
            XCTAssertEqual(run?.context.selectedProjects, [project])
            XCTAssertTrue(checkpoint.messages.contains { $0.role == .system && $0.content.contains("task_result") })
            let reads = checkpoint.messages.flatMap(\.toolCalls).filter { $0.name == "chat_read_inbox" }
            XCTAssertEqual(reads.count, 1)
            let events = try XCTUnwrap(run?.events)
            let firstRead = try XCTUnwrap(events.firstIndex { $0.kind == "tool_started" && $0.detail == "chat_read_inbox" })
            let firstRequest = try XCTUnwrap(events.firstIndex { $0.kind == "model_request" })
            XCTAssertLessThan(firstRead, firstRequest)
            XCTAssertEqual(checkpoint.modelCalls, index == 0 ? 2 : 1)
            let restored = try await LocalAgentRelayMCPServer(service: restarted).connect(
                context: XCTUnwrap(run?.context), progressiveCommunication: true
            )
            try await restored.restoreManagerInbox(from: checkpoint)
            let restoredInbox = await restored.managerInboxSession.completionReceipt()
            XCTAssertEqual(restoredInbox.readThrough, [room.id: original.message.id])
            XCTAssertEqual(run?.requestReport?.state, .blocked)
            XCTAssertEqual(run?.requestReport?.constraintOrigin, .agentChoice)
            XCTAssertEqual(run?.requestReport?.alternative, "Use existing deployment")
            XCTAssertFalse(events.contains { $0.detail.contains("业务完成") })
            let data = try XCTUnwrap(checkpoint.receipts[try XCTUnwrap(reads.first?.id)]?.content)
            XCTAssertFalse(data.contains("Beta-only message"))
            let inbox = try JSONDecoder().decode(LocalAgentChatToolProvider.InboxResponse.self, from: Data(data.utf8))
            XCTAssertEqual(inbox.messageCount, 0)
            XCTAssertTrue(inbox.conversations.isEmpty)
            let wake = try XCTUnwrap(inbox.wakeContext)
            XCTAssertEqual(wake.trigger.content, "Check Alpha")
            XCTAssertTrue(wake.recentHistory.contains { $0.content == "Please keep the report local" })
            let prior = wake.recentHistory.filter { $0.priorReplyToRequest == true }
            XCTAssertEqual(prior.map(\.content), index == 0 ? [] : ["Report saved locally"])
            XCTAssertNil(wake.omittedPriorReplies)
            XCTAssertFalse(wake.recentHistory.contains { $0.content.contains("result-") })
            let task = try XCTUnwrap(wake.taskResult)
            XCTAssertFalse(wake.recentTasks?.contains { $0.taskRef == task.taskRef } == true)
            XCTAssertEqual(task.otherPending, 0)
            XCTAssertEqual(task.statusScope, "task_execution")
            XCTAssertEqual(task.assignmentOrigin, "agent")
            XCTAssertEqual(task.taskVersion, 4)
            XCTAssertEqual(task.previousAgentReport?.state, index == 0 ? nil : .blocked)
            XCTAssertFalse(wake.recentTasks?.contains { $0.previousAgentReport != nil } == true)
            XCTAssertEqual(task.sameRequest, true)
            XCTAssertNotNil(expected.remove(task.taskRef))
            XCTAssertEqual(task.detail, "result-" + String(task.taskRef.suffix(1)))
            XCTAssertEqual(task.status, task.taskRef.hasSuffix("d") ? "failed" : "succeeded")
        }
        XCTAssertTrue(expected.isEmpty)
        for later in [next, unrelated] {
            let id = try XCTUnwrap(later.deliveries.first?.id)
            let delivery = try await store.delivery(ownerUserID: "alice", deliveryID: id)
            XCTAssertEqual(delivery?.status, .pending)
        }
        let transcript = try await store.listMessages(ownerUserID: "alice", roomID: room.id)
        let replies = transcript.filter { $0.senderKind == .agent && DirectTaskNotice($0) == nil }
        XCTAssertEqual(replies.map(\.content), ["Report saved locally"])
        XCTAssertEqual(replies.first?.replyToMessageID, original.message.id)
        XCTAssertEqual(transcript.compactMap(DirectTaskNotice.init).count, 6)
        let more = try await scheduler.drainCommunications(ownerUserID: "alice")
        XCTAssertEqual(Set(more.map(\.deliveryID)), Set((next.deliveries + unrelated.deliveries).map(\.id)))
        for receipt in more {
            let ordinary = try await store.run(ownerUserID: "alice", deliveryID: receipt.deliveryID)
            XCTAssertNil(ordinary?.requestReport)
            XCTAssertEqual(ordinary?.handledBackgroundTask, false)
            XCTAssertNotNil(ordinary?.checkpoint.receipts["read"])
        }
    }

    func testOptionalReportKeepsOnlyRecognizedAndShareableFields() throws {
        XCTAssertNil(AgentRequestReport.read(["state": "succeeded"]))
        XCTAssertNil(AgentRequestReport.read(["evidence": "done"]))
        let report = try XCTUnwrap(AgentRequestReport.read([
            "state": "needs_input", "evidence": "Bearer example", "constraint_origin": "other",
            "alternative": " test ", "next_step": "Inspect " + String(repeating: "x", count: 500) + " end"
        ]))
        XCTAssertNil(report.evidence)
        XCTAssertNil(report.constraintOrigin)
        XCTAssertEqual(report.alternative, "test")
        XCTAssertEqual(report.nextStep?.count, 400)
        XCTAssertTrue(report.nextStep?.hasSuffix(" end") == true)
        try AgentSchemaValidator.validate(arguments: "{}", schema: AgentRequestReport.receiptSchema)
        try AgentSchemaValidator.validate(arguments: #"{"request_report":{"state":"unrecognized"}}"#,
                                          schema: AgentRequestReport.receiptSchema)
    }

    func testResultWakePreservesDecisionAndSignalsHiddenRepliesWithoutExposingThem() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("prior-reply-\(UUID())")
        defer { try? FileManager.default.removeItem(at: folder) }
        let service = NativeAgentGroupChatService(databaseURL: folder.appendingPathComponent("chat.db"))
        let store = try await service.store()
        let agent = try await store.createAgent(
            ownerUserID: "alice", draft: .init(name: "Agent", rolePrompt: "Review", modelConfigID: "test")
        )
        let room = try await store.openHumanAgentDirect(ownerUserID: "alice", agentID: agent.id)
        let alpha = ProjectAgentMessageProject(id: "a", name: "Alpha")
        let beta = ProjectAgentMessageProject(id: "b", name: "Beta")
        let original = try await store.postMessage(ownerUserID: "alice", roomID: room.id, draft: .init(
            senderKind: .human, senderID: "alice", content: "Check changes", selectedProjects: [alpha]
        ))
        func claim() async throws -> LocalAgentChatRunContext {
            let delivery = try await store.claimNextDelivery(ownerUserID: "alice", agentID: agent.id, nowUnixMs: 1)
            return try LocalAgentChatRunContext(
                ownerUserID: "alice", projectID: room.projectID, roomID: room.id, agentID: agent.id,
                deliveryID: XCTUnwrap(delivery?.id), triggerMessageID: original.message.id,
                rootMessageID: original.message.id, runID: UUID().uuidString, hopCount: 0, selectedProjects: [alpha]
            )
        }
        let source = try await claim()
        let request = makeRequest("a", source: source, project: alpha, original: original.message.content)
        try await store.saveDirectTaskRequest(request)
        let longText = "Checked the backup. " + String(repeating: "details ", count: 110) + "May I restart?"
        func reply(_ text: String, project: ProjectAgentMessageProject, from sender: LocalAgentChatRunContext) async throws {
            _ = try await store.postMessage(ownerUserID: "alice", roomID: room.id, draft: .init(
                senderKind: .agent, senderID: agent.id, content: text, replyToMessageID: original.message.id,
                sourceRunID: sender.runID, causationID: sender.deliveryID, rootMessageID: original.message.id,
                selectedProjects: [project]
            ))
        }
        try await reply(longText, project: alpha, from: source)
        try await reply("Beta-only answer", project: beta, from: source)
        _ = try await store.publishDirectTaskResult(
            request, status: "succeeded", version: 1, content: "**Review · 已完成**\n\n" + longText
        )
        _ = try await store.completeManagerCycleDelivery(
            ownerUserID: "alice", deliveryID: source.deliveryID, agentID: agent.id,
            readThroughMessageIDsByRoom: [room.id: original.message.id], nowUnixMs: 2
        )
        let resultRun = try await claim()
        let provider = try await LocalAgentRelayMCPServer(service: service).connect(
            context: resultRun, progressiveCommunication: true
        )
        await provider.managerInboxSession.useDeviceHistory()
        func read(_ id: String) async throws -> LocalAgentChatToolProvider.InboxWakeContext {
            let result = try await provider.execute(.init(id: id, name: "chat_read_inbox", arguments: "{}"))
            XCTAssertFalse(result.isError, result.content)
            XCTAssertFalse(result.content.contains("Beta-only"))
            XCTAssertFalse(result.content.contains("withheld"))
            let page = try JSONDecoder().decode(LocalAgentChatToolProvider.InboxResponse.self, from: Data(result.content.utf8))
            XCTAssertEqual(page.messageCount, 0)
            return try XCTUnwrap(page.wakeContext)
        }
        // Later messages must not crowd out the last answer or get acknowledged by this wake.
        for index in 1...9 {
            _ = try await store.postMessage(ownerUserID: "alice", roomID: room.id, draft: .init(
                senderKind: .human, senderID: "alice", content: "Correction \(index)", selectedProjects: [alpha]
            ))
        }
        let wake = try await read("read")
        XCTAssertEqual(wake.recentHistory.last?.content, "Correction 9")
        let previous = wake.recentHistory.filter { $0.priorReplyToRequest == true }
        XCTAssertEqual(previous.count, 1)
        let excerpt = try XCTUnwrap(previous.first?.content)
        XCTAssertEqual(excerpt.count, 600)
        XCTAssertTrue(excerpt.hasPrefix("Checked the backup."))
        XCTAssertTrue(excerpt.hasSuffix("May I restart?"))
        XCTAssertEqual(wake.taskResult?.detail, longText)
        XCTAssertEqual(wake.taskResult?.detailTruncated, false)
        XCTAssertTrue(wake.taskResult?.detail?.hasSuffix("May I restart?") == true)
        XCTAssertNil(wake.omittedPriorReplies)
        try await reply("withheld " + longText + " Bearer example", project: alpha, from: resultRun)
        let refreshed = try await read("refresh")
        XCTAssertEqual(refreshed.omittedPriorReplies, 1)
        XCTAssertFalse(refreshed.recentHistory.contains { $0.priorReplyToRequest == true })
        let longReceipt = "Begin " + String(repeating: "x", count: 4000) + " decision"
        let message = ProjectAgentMessage(id: "long", ownerUserID: "alice", roomID: room.id,
            draft: request.receipt(status: "succeeded-v3", content: "**Review · 已完成**\n\n" + longReceipt),
            rootMessageID: original.message.id, createdAtUnixMs: 100)
        let item = DirectTaskInboxItem(try XCTUnwrap(DirectTaskNotice(message)), detailLimit: 3200)
        XCTAssertEqual(item.detailTruncated, true)
        XCTAssertEqual(item.detail?.count, 3200)
        XCTAssertTrue(item.detail?.hasPrefix("Begin") == true)
        XCTAssertTrue(item.detail?.hasSuffix("decision") == true)
    }
}

private struct ResultServices: AgentServiceProviding {
    let registry = SchedulerTestMemoryRegistry()
    func makeAgentModel(configID: String, policy: AgentRunPolicy) async throws -> any AgentModelClient { ResultModel() }
    func makeAgentMemory(scope: AgentMemoryScope) async throws -> any AgentMemoryServicing {
        await registry.memory(for: scope)
    }
}

private actor ResultModel: MemoryCapableTestModel {
    func complete(messages: [AgentMessage], tools: [AgentToolDefinition], timeout: TimeInterval) throws -> AgentMessage {
        let calls = messages.flatMap(\.toolCalls)
        if !calls.contains(where: { $0.name == "chat_read_inbox" }) {
            return .init(role: .assistant, toolCalls: [.init(id: "read", name: "chat_read_inbox", arguments: "{}")])
        }
        if !calls.contains(where: { $0.id == "reply" }),
           let output = messages.last(where: { $0.role == .tool }),
           let inbox = try? JSONDecoder().decode(LocalAgentChatToolProvider.InboxResponse.self, from: Data(output.content.utf8)),
           let wake = inbox.wakeContext, wake.taskResult != nil,
           !wake.recentHistory.contains(where: { $0.priorReplyToRequest == true }) {
            return .init(role: .assistant, toolCalls: [.init(
                id: "reply", name: "chat_send_message", arguments: #"{"content":"Report saved locally"}"#
            )])
        }
        let resultWake = calls.contains { $0.id.hasPrefix("inbox_") }
        let assessment = #"{"request_report":{"state":"blocked","constraint_origin":"agent_choice","constraint":"Separate service","alternative":"Use existing deployment","evidence":"Preflight only","next_step":"Verify"}} "#
        return .init(role: .assistant, toolCalls: [.init(id: "done", name: "agent_cycle_complete",
                                                        arguments: resultWake ? assessment : "{}")])
    }
}

private struct LiveResultServices: AgentServiceProviding {
    let model: LiveResultModel
    let registry = SchedulerTestMemoryRegistry()
    func makeAgentModel(configID: String, policy: AgentRunPolicy) async throws -> any AgentModelClient { model }
    func makeAgentMemory(scope: AgentMemoryScope) async throws -> any AgentMemoryServicing {
        await registry.memory(for: scope)
    }
}

private actor LiveResultModel: MemoryCapableTestModel {
    let publish: @Sendable () async throws -> Void
    var step = 0
    init(publish: @escaping @Sendable () async throws -> Void) { self.publish = publish }

    func complete(messages: [AgentMessage], tools: [AgentToolDefinition], timeout: TimeInterval) async throws -> AgentMessage {
        step += 1
        switch step {
        case 1:
            return .init(role: .assistant, toolCalls: [.init(id: "read", name: "chat_read_inbox", arguments: "{}")])
        case 2:
            try await publish()
            return .init(role: .assistant, toolCalls: [.init(id: "stale", name: "chat_send_message",
                                                             arguments: #"{"content":"Still running"}"#)])
        case 3:
            XCTAssertTrue(messages.last?.content.contains("live-evidence-a") == true)
            XCTAssertTrue(messages.last?.content.contains("live-evidence-b") == true)
            return .init(role: .assistant, toolCalls: [.init(id: "current", name: "chat_send_message",
                                                             arguments: #"{"content":"Updated"}"#)])
        default:
            return .init(role: .assistant, toolCalls: [.init(id: "done", name: "agent_cycle_complete", arguments: "{}")])
        }
    }
}
