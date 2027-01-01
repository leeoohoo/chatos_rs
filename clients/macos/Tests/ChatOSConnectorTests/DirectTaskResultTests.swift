import ChatOSAgentRuntime
@testable import ChatOSConnector
import ChatOSCore
import Foundation
import XCTest

final class DirectTaskResultTests: XCTestCase {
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
        func finish(_ context: LocalAgentChatRunContext) async throws {
            _ = try await store.completeManagerCycleDelivery(ownerUserID: "alice", deliveryID: context.deliveryID,
                agentID: agent.id, readThroughMessageIDsByRoom: [room.id: context.triggerMessageID], nowUnixMs: 2)
        }
        let first = try await send("Validate the order", selection: initial)
        let hash = String(repeating: "a", count: 64)
        let prior = LocalAgentDirectTaskRequest(graphID: "agent-direct-graph-" + hash, source: first, project: project,
            computerFileReadWrite: false, signature: "fixture", command: .object([
                "tasks": .array([.object(["task_id": .string("agent-direct-task-" + hash), "input": .object([
                    "source_user_message": .string("Validate the order"), "objective": .string("Test workflow"),
                    "acceptance_criteria": .array([.string("Order received")])
                ])])])
            ]), environment: "18362")
        try await store.saveDirectTaskRequest(prior)
        try await finish(first)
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
        let sibling = makeRequest("b", source: next, project: project, original: "Check the server")
        try await store.saveDirectTaskRequest(sibling)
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
        XCTAssertEqual(result?.environment, "18362")
        XCTAssertEqual(result?.latestInstruction, "Use the existing entry")
        XCTAssertEqual(result?.continuationRequest, "Continue and check the server")
        let inbox = try await store.directTaskInbox(wake, result: result)
        XCTAssertEqual(inbox?.first?.sameRequest, true)
        let page = try await store.directTaskPage(wake, before: nil)
        guard case let .array(items) = page["tasks"] else { return XCTFail("Missing related tasks") }
        XCTAssertEqual(items.count, 2)
        for case let .object(task) in items { XCTAssertEqual(task["same_request"], .bool(true)) }
        XCTAssertFalse(String(decoding: try JSONEncoder().encode(result), as: UTF8.self).contains(next.triggerMessageID))
        let control = try await store.isDirectControlTurn(wake)
        XCTAssertFalse(control)
        try await store.recordDirectTaskPublication(ownerUserID: "alice", graphID: sibling.graphID,
            status: "blocked", version: 2, finished: true)
        let checked = try await store.directTaskResult(wake)
        XCTAssertEqual(checked?.otherPending, 0)
        XCTAssertEqual(checked?.otherUnresolved, 1)
        XCTAssertEqual(checked?.unresolvedTaskRefs, [sibling.graphID])
    }

    func testResultSurvivesRestartReadsExactTaskAndCanFinishSilentlyOrReply() async throws {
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
            runtime: AgentRuntime(), progressiveCommunication: true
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
            let data = try XCTUnwrap(checkpoint.receipts["read"]?.content)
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
            XCTAssertEqual(task.otherPending, 0)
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
        XCTAssertEqual(wake.taskResult?.detail?.count, 750)
        XCTAssertTrue(wake.taskResult?.detail?.hasSuffix("May I restart?") == true)
        XCTAssertNil(wake.omittedPriorReplies)
        try await reply("withheld " + longText + " Bearer example", project: alpha, from: resultRun)
        let refreshed = try await read("refresh")
        XCTAssertEqual(refreshed.omittedPriorReplies, 1)
        XCTAssertFalse(refreshed.recentHistory.contains { $0.priorReplyToRequest == true })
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
        if !calls.contains(where: { $0.id == "read" }) {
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
        return .init(role: .assistant, toolCalls: [.init(id: "done", name: "agent_cycle_complete", arguments: "{}")])
    }
}
