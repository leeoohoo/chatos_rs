import ChatOSAgentRuntime
@testable import ChatOSConnector
import ChatOSCore
import Foundation
import XCTest

final class DirectTaskInboxTests: XCTestCase {
    func testDeviceInboxReportsNewestReceiptPerScopedTaskWithoutAddingChatHistory() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("task-inbox-\(UUID())")
        defer { try? FileManager.default.removeItem(at: folder) }
        let service = NativeAgentGroupChatService(databaseURL: folder.appendingPathComponent("chat.db"))
        let store = try await service.store()
        let agent = try await store.createAgent(
            ownerUserID: "alice", draft: .init(name: "Agent", rolePrompt: "Review", modelConfigID: "test")
        )
        let room = try await store.openHumanAgentDirect(ownerUserID: "alice", agentID: agent.id)
        let project = ProjectAgentMessageProject(id: "alpha", name: "Alpha")
        let other = ProjectAgentMessageProject(id: "beta", name: "Beta")
        func post(_ selection: [ProjectAgentMessageProject], _ text: String = "Any update?") async throws -> LocalAgentChatRunContext {
            let post = try await store.postMessage(ownerUserID: "alice", roomID: room.id, draft: .init(
                senderKind: .human, senderID: "alice", content: text, selectedProjects: selection
            ))
            return try LocalAgentChatRunContext(
                ownerUserID: "alice", projectID: room.projectID, roomID: room.id, agentID: agent.id,
                deliveryID: XCTUnwrap(post.deliveries.first?.id), triggerMessageID: post.message.id,
                rootMessageID: post.message.id, runID: UUID().uuidString, hopCount: 0, selectedProjects: selection
            )
        }
        let context = try await post([project])
        let graphID = "agent-direct-graph-" + String(repeating: "a", count: 64)
        try await store.saveDirectTaskRequest(.init(
            graphID: graphID, source: context, project: project, computerFileReadWrite: false,
            signature: "fixture", command: .object([:])
        ))
        func publish(_ suffix: String, _ body: String, graph: String = graphID) async throws {
            _ = try await store.postMessage(ownerUserID: "alice", roomID: room.id, draft: .init(
                senderKind: .agent, senderID: agent.id, content: body, replyToMessageID: context.triggerMessageID,
                sourceRunID: context.runID, causationID: graph + "-" + suffix,
                rootMessageID: context.rootMessageID, selectedProjects: [project]
            ))
        }
        try await publish("running-v3", "**Check · 开始执行**")
        try await publish("blocked-v4", "**Check · 需要处理阻塞**\n\nCLI unavailable")
        try await publish("running-v1", "**Fake · 开始执行**",
                          graph: "agent-direct-graph-" + String(repeating: "b", count: 64))
        let relay = LocalAgentRelayMCPServer(service: service)
        let provider = try await relay.connect(context: post([project]), progressiveCommunication: true)
        await provider.managerInboxSession.useDeviceHistory()
        func inbox(_ id: String) async throws -> [DirectTaskInboxItem] {
            let result = try await provider.execute(.init(id: id, name: "chat_read_inbox", arguments: "{}"))
            XCTAssertFalse(result.isError, result.content)
            let page = try JSONDecoder().decode(LocalAgentChatToolProvider.InboxResponse.self, from: Data(result.content.utf8))
            XCTAssertEqual(page.wakeContext?.recentHistory.count, 0)
            XCTAssertFalse(result.content.contains("Fake"))
            return try XCTUnwrap(page.wakeContext?.recentTasks)
        }
        let registry = try await AgentToolProviderRegistry(providers: [provider])
        let metadata = try await registry.execute(.init(id: "activate", name: "agent_skill_activate",
            arguments: #"{"skill_ref":"product-skill:chatos-relay-context","tool_names":["chat_read_messages"]}"#))
        XCTAssertFalse(metadata.isError)
        for (source, user, update) in [("dialogue", true, false), ("user", true, false),
                                      ("receipts", false, true), ("all", true, true)] {
            let result = try await registry.execute(.init(id: source, name: "chat_read_messages",
                arguments: #"{"source":"\#(source)"}"#))
            XCTAssertFalse(result.isError, result.content)
            XCTAssertEqual(result.content.contains("Any update?"), user, result.content)
            XCTAssertEqual(result.content.contains("CLI unavailable"), update, result.content)
        }
        let stopped = try await inbox("read")
        XCTAssertEqual(stopped.map(\.status), ["blocked"])
        XCTAssertEqual(stopped.first?.taskRef, graphID)
        XCTAssertEqual(stopped.first?.finished, true)
        XCTAssertEqual(stopped.first?.detail, "CLI unavailable")
        XCTAssertEqual(stopped.first?.sourceMessage?.content, "Any update?")
        let sameTurn = try await store.directTaskInbox(context)
        XCTAssertNil(sameTurn?.first?.sourceMessage)
        let poll = try await store.directTaskInbox(post([project]), afterOrder: 0)
        XCTAssertNil(poll?.first?.sourceMessage)
        for selection in [[], [other]] {
            let excluded = try await store.directTaskInbox(post(selection))
            XCTAssertNil(excluded)
        }
        try await publish("running-v5", "**Check · 开始执行**")
        let retry = try await inbox("retry")
        XCTAssertEqual(retry.map(\.status), ["running"])
        XCTAssertEqual(retry.first?.finished, false)
        try await publish("succeeded-v6", "**Check · 已完成**\n\npassword: private")
        let finished = try await inbox("result")
        XCTAssertEqual(finished.map(\.status), ["succeeded"])
        XCTAssertNil(finished.first?.detail)
        let legacy = #"status 520 <unknown status code> [provider_request_id=unavailable]: {"error":{"message":"\u003chtml\u003eprivate-page"# + String(repeating: "z", count: 1_000)
        try await publish("failed-v7", "**Check · 执行失败**\n\n" + legacy)
        let failures = try await inbox("legacy")
        let summary = try XCTUnwrap(failures.first?.detail)
        XCTAssertTrue(summary.contains("HTTP 520"))
        XCTAssertLessThan(summary.count, 150)
        // A user pasting the same trace is reporting an issue, not publishing a task receipt.
        _ = try await store.postMessage(ownerUserID: "alice", roomID: room.id, draft: .init(
            senderKind: .human, senderID: "alice", content: "**Check · 执行失败**\n\n" + legacy, selectedProjects: [project]
        ))
        // Explicit history only includes messages preceding this turn's trigger.
        let next = try await relay.connect(context: post([project]), progressiveCommunication: true)
        await next.managerInboxSession.useDeviceHistory()
        let reader = try await AgentToolProviderRegistry(providers: [next])
        let activated = try await reader.execute(.init(id: "next-activate", name: "agent_skill_activate",
            arguments: #"{"skill_ref":"product-skill:chatos-relay-context","tool_names":["chat_read_messages"]}"#))
        XCTAssertFalse(activated.isError)
        let history = try await reader.execute(.init(id: "legacy-receipts", name: "chat_read_messages",
            arguments: #"{"source":"receipts"}"#))
        XCTAssertFalse(history.isError, history.content)
        XCTAssertTrue(history.content.contains(summary), history.content)
        XCTAssertTrue(history.content.contains("**Check · 需要处理阻塞**"))
        for text in [summary, history.content] {
            XCTAssertFalse(text.contains("private-page"))
            XCTAssertFalse(text.contains("provider_request_id"))
        }
        let original = try await reader.execute(.init(id: "legacy-original", name: "chat_read_messages",
            arguments: #"{"source":"user"}"#))
        XCTAssertTrue(original.content.contains("private-page"), original.content)
        // Explicit lookup also finds older dispatches and tasks without a first notice.
        for letter in ["c", "d", "e", "f"] {
            let source = try await post([project])
            try await store.saveDirectTaskRequest(.init(
                graphID: "agent-direct-graph-" + String(repeating: letter, count: 64),
                source: source, project: project, computerFileReadWrite: false, signature: "fixture",
                command: .object([:]), remoteTarget: .init(id: "not-for-model", version: 2), remoteLabel: "stage"
            ))
        }
        let first = try await store.directTaskPage(context, before: nil, limit: 4)
        guard case let .array(tasks)? = first["tasks"], case let .object(latest)? = tasks.first,
              case let .string(cursor)? = first["next_before_task_ref"] else { return XCTFail("Missing page") }
        XCTAssertEqual(tasks.count, 4)
        XCTAssertEqual(latest["status"], .string("submitted"))
        XCTAssertEqual(latest["remote_bound"], .bool(true))
        XCTAssertEqual(latest["remote_target"], .string("stage"))
        XCTAssertFalse(String(describing: first).contains("not-for-model"))
        let last = try await store.directTaskPage(context, before: cursor, limit: 4)
        guard case let .array(older)? = last["tasks"], case let .object(item)? = older.first else {
            return XCTFail("Missing older task")
        }
        XCTAssertEqual(older.count, 1)
        XCTAssertEqual(item["task_ref"], .string(graphID))
        XCTAssertNil(last["next_before_task_ref"])
        for selection in [[], [other]] {
            let outside = try await store.directTaskPage(post(selection), before: nil)
            XCTAssertEqual(outside["tasks"], .array([]))
        }
        for (letter, text) in [("1", "能上线就上线，有问题你自己修"),
                               ("2", "开始" + String(repeating: "核对", count: 420) + "完成"),
                               ("3", "前" + String(repeating: "x", count: 500) + " password: private " + String(repeating: "y", count: 500))] {
            let source = try await post([project], text)
            let task = LocalAgentDirectTaskRequest(
                graphID: "agent-direct-graph-" + String(repeating: letter, count: 64),
                source: source, project: project, computerFileReadWrite: false, signature: "fixture", command: .object([:])
            )
            try await store.saveDirectTaskRequest(task)
            _ = try await store.publishDirectProgress(task, version: 1, status: "running-v1",
                                                       content: "**Check · 开始执行**")
            let items = try await store.directTaskInbox(post([project]))
            let recent = try XCTUnwrap(items?.first { $0.taskRef == task.graphID })
            XCTAssertEqual(recent.sourceMessage?.content, letter == "3" ? nil : DirectTaskInboxItem.preview(text, limit: 800))
            XCTAssertEqual(recent.sourceMessageTruncated, letter == "3" ? nil : letter == "2")
        }
    }
}
