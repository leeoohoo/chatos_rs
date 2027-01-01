import ChatOSAgentRuntime
@testable import ChatOSConnector
import ChatOSCore
import Foundation
import XCTest

extension LocalAgentGroupChatSchedulerTests {
    func testTeamHistoryRecoversPlaceholderAndResumesOldPaginationStall() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("history-\(UUID())")
        let suite = "history-\(UUID())"
        defer {
            try? FileManager.default.removeItem(at: folder)
            UserDefaults.standard.removePersistentDomain(forName: suite)
        }
        let service = NativeAgentGroupChatService(databaseURL: folder.appendingPathComponent("chat.db"))
        let store = try await service.store()
        let agent = try await store.createAgent(ownerUserID: "alice", draft: .init(
            name: "Author", rolePrompt: "Write", modelConfigID: "test"
        ))
        let team = try await store.createRoom(ownerUserID: "alice", projectID: "books", draft: .init(name: "Novel"))
        _ = try await store.addMember(ownerUserID: "alice", roomID: team.id, agentID: agent.id, draft: .init(role: "Author"))
        let earlier = try await store.postMessage(ownerUserID: "alice", roomID: team.id, draft: .init(
            senderKind: .agent, senderID: agent.id, content: "创作方向已确认"
        ))
        // The cursor sorts by (timestamp, UUID). Keep the two messages in separate milliseconds.
        try await store.execute("UPDATE project_agent_messages SET created_at_unix_ms = ? WHERE id = ?",
                                [.integer(earlier.message.createdAtUnixMs - 1), .text(earlier.message.id)])
        let post = try await store.postMessage(ownerUserID: "alice", roomID: team.id, draft: .init(
            senderKind: .human, senderID: "alice", content: "回顾创作讨论", mentionedAgentIDs: [agent.id]
        ))
        let delivery = try XCTUnwrap(post.deliveries.first)
        var prefs = AgentRuntimePreferences()
        prefs.global.maximumNoProgressRounds = 2
        let settings = AgentSettingsStore(suiteName: suite)
        try settings.saveManaged(prefs)
        let scheduler = LocalAgentGroupChatScheduler(
            service: service, services: HistoryServices(), settings: settings,
            runtime: AgentRuntime(), progressiveCommunication: true
        )
        let first = try await scheduler.drainCommunication(ownerUserID: "alice", roomID: team.id, maximumRuns: 1)
        XCTAssertEqual(first.first?.outcome, .suspended)
        let persisted = try await store.run(ownerUserID: "alice", deliveryID: delivery.id)
        let paused = try XCTUnwrap(persisted)
        let recovered = try XCTUnwrap(paused.checkpoint.receipts["step-6"])
        XCTAssertFalse(recovered.isError, recovered.content)
        XCTAssertTrue(recovered.content.contains("创作方向已确认"), recovered.content)
        XCTAssertFalse(recovered.content.contains("回顾创作讨论"))
        let reset = try XCTUnwrap(paused.checkpoint.receipts["step-8"])
        XCTAssertTrue(reset.content.contains("pagination_reset"))
        XCTAssertTrue(reset.content.contains("创作方向已确认"))
        XCTAssertFalse(reset.content.contains("回顾创作讨论"))
        XCTAssertTrue(paused.checkpoint.receipts["step-10"]?.isError == true)
        XCTAssertTrue(paused.canRetryHistoryLookup, paused.checkpoint.stopReason ?? "")
        let rows = try await store.listRoomRunHistorySummaries(ownerUserID: "alice", roomID: team.id, limit: 1)
        XCTAssertEqual(rows.first?.stopReason, paused.historyPauseReason)
        XCTAssertTrue(paused.historyPauseReason?.contains("翻页") == true)
        var unsafe = paused
        unsafe.checkpoint.messages.insert(.init(role: .assistant, toolCalls: [
            .init(id: "sent", name: "chat_send_message", arguments: "{}")
        ]), at: 0)
        unsafe.checkpoint.receipts["sent"] = .init("sent")
        XCTAssertFalse(unsafe.canRetryHistoryLookup)
        let resumed = try await scheduler.retryInterruptedDelivery(
            ownerUserID: "alice", projectID: team.projectID, deliveryID: delivery.id
        )
        XCTAssertEqual(resumed.outcome, .completed, resumed.detail ?? "")
        let final = try await store.run(ownerUserID: "alice", deliveryID: delivery.id)
        XCTAssertEqual(final?.id, paused.id)
        XCTAssertEqual(final?.checkpoint.receipts["step-6"], recovered)
        XCTAssertEqual(final?.events.filter { $0.kind == "history_retry_authorized" }.count, 1)
        XCTAssertTrue(final?.checkpoint.receipts["step-12"]?.content.contains("创作方向已确认") == true)
        XCTAssertFalse(final?.canRetryHistoryLookup == true)
        do {
            _ = try await scheduler.retryInterruptedDelivery(
                ownerUserID: "alice", projectID: team.projectID, deliveryID: delivery.id
            )
            XCTFail("Completed runs cannot be replayed")
        } catch AgentGroupChatError.conflict {}
    }
}

private struct HistoryServices: AgentServiceProviding {
    let model = HistoryModel()
    let registry = SchedulerTestMemoryRegistry()
    func makeAgentModel(configID: String, policy: AgentRunPolicy) async throws -> any AgentModelClient { model }
    func makeAgentMemory(scope: AgentMemoryScope) async throws -> any AgentMemoryServicing {
        await registry.memory(for: scope)
    }
}

private actor HistoryModel: MemoryCapableTestModel {
    private var step = 0
    func complete(messages: [AgentMessage], tools: [AgentToolDefinition], timeout: TimeInterval) throws -> AgentMessage {
        step += 1
        let names = tools.map(\.name)
        func call(_ name: String, _ arguments: String = "{}") -> AgentMessage {
            XCTAssertTrue(names.contains(name), "\(step) \(names)")
            return .init(role: .assistant, toolCalls: [.init(id: "step-\(step)", name: name, arguments: arguments)])
        }
        switch step {
        case 1: return call("chat_read_inbox")
        case 5:
            XCTAssertFalse(names.contains("chat_read_inbox"))
            XCTAssertTrue(names.contains("todo_list"))
            return call("agent_workspace_snapshot")
        case 2: return call("agent_skill_activate", #"{"skill_ref":"product-skill:chatos-todo-planning","tool_names":["todo_list"]}"#)
        case 3: return call("todo_list")
        case 4: return call("agent_skill_activate", #"{"skill_ref":"product-skill:chatos-relay-context","tool_names":["agent_workspace_snapshot","chat_read_messages"]}"#)
        case 6:
            XCTAssertFalse(names.contains("chat_read_inbox"))
            let definition = try XCTUnwrap(tools.first { $0.name == "chat_read_messages" })
            XCTAssertFalse(String(decoding: definition.schema, as: UTF8.self).contains("before_message_ref"))
            let inbox = try XCTUnwrap(messages.first { $0.toolCallID == "step-1" })
            let page = try JSONDecoder().decode(LocalAgentChatToolProvider.InboxResponse.self, from: Data(inbox.content.utf8))
            let ref = try XCTUnwrap(page.wakeContext?.trigger.messageReference)
            return call("chat_read_messages", #"{"scope":"current","cursor":"skip","before_message_ref":"\#(ref)","query":"创作","limit":100}"#)
        case 7...10:
            XCTAssertFalse(names.contains("chat_read_inbox"))
            return call("chat_read_messages", #"{"cursor":"bad","before_message_ref":"bad","query":"方向"}"#)
        case 11:
            XCTAssertEqual(names, ["agent_workspace_snapshot"])
            return call("agent_workspace_snapshot")
        case 12: return call("chat_read_messages")
        default: return call("agent_cycle_complete")
        }
    }
}
