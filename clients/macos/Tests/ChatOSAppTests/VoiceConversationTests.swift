import ChatOSAgentRuntime
@testable import ChatOSApp
@testable import ChatOSConnector
import ChatOSCore
import XCTest

@MainActor
final class VoiceConversationTests: XCTestCase {
    private final class Log {
        var events = [VoiceConversation.Event]()
        var scheduled = 0
    }

    private struct Fixture {
        let folder: URL
        let room: ProjectAgentRoom
        let agent: LocalAgentProfile
        let store: SQLiteAgentGroupChatStore
        let service: NativeAgentGroupChatService
        let model: VoiceModel
        let session: LocalAgentVoiceSession
        let call: VoiceConversation
        let log: Log
    }

    private func fixture() async throws -> Fixture {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let service = NativeAgentGroupChatService(databaseURL: folder.appendingPathComponent("chat.db"))
        let store = try await service.store()
        let agent = try await store.createAgent(
            ownerUserID: "user", draft: .init(name: "Test", rolePrompt: "friendly", modelConfigID: "model", thinkingLevel: "high")
        )
        let room = try await store.openHumanAgentDirect(ownerUserID: "user", agentID: agent.id)
        let model = VoiceModel()
        let scheduler = LocalAgentGroupChatScheduler(service: service, services: model)
        let session = try await scheduler.openVoiceSession(owner: "user", room: room.id, agent: agent.id, projects: [])
        let log = Log()
        let call = VoiceConversation(session: session, owner: "user", room: room.id, agent: agent.id,
                                     schedule: { log.scheduled += 1 }, emit: { log.events.append($0) })
        return Fixture(folder: folder, room: room, agent: agent, store: store, service: service, model: model, session: session, call: call, log: log)
    }

    private func waitFor(_ condition: () -> Bool) async throws {
        for _ in 0..<200 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("Missing voice event")
    }

    func testSingleRequestSpeaksFirstSentenceBeforeCompletionAndOnlySavesOneSummary() async throws {
        let f = try await fixture()
        defer { try? FileManager.default.removeItem(at: f.folder) }
        f.call.submit("你好", id: UUID())
        try await waitFor { f.log.events.contains(.speech("你好。")) }
        XCTAssertFalse(f.log.events.contains(.speech("很高兴见到你。")))
        let inCall = try await f.store.pageRecentMessages(ownerUserID: "user", roomID: f.room.id)
        XCTAssertTrue(inCall.messages.isEmpty)
        let first = await f.model.requests
        XCTAssertEqual(first.count, 1)
        XCTAssertEqual(first[0].last?.content, "你好")
        XCTAssertTrue(first[0].first?.content.contains("friendly") == true)
        await f.model.resume()
        try await waitFor { f.log.events.last == .thinking(false) }
        XCTAssertEqual(f.log.events.filter { if case .speech = $0 { true } else { false } },
                       [.speech("你好。"), .speech("很高兴见到你。")])
        f.call.submit("为什么天是蓝色的", id: UUID())
        try await waitFor { f.log.events.last == .thinking(false) }
        let before = try await f.store.listMessages(ownerUserID: "user", roomID: f.room.id)
        XCTAssertEqual(before, [])
        let stored = try await f.store.scalarInt64("SELECT COUNT(*) FROM project_agent_messages", [])
        XCTAssertEqual(stored, 0, "Casual voice turns must never be stored, even as hidden messages")
        try await f.call.finish()
        try await f.call.finish()
        let requests = await f.model.requests
        XCTAssertEqual(requests.count, 3)
        XCTAssertEqual(requests[1].dropFirst().map(\.content), ["你好", "你好。很高兴见到你。", "为什么天是蓝色的"])
        XCTAssertTrue(requests[2].last?.content.contains("为什么天是蓝色的") == true)
        XCTAssertTrue(requests[2].last?.content.contains("光的散射") == true)
        XCTAssertEqual(f.log.scheduled, 0)
        let after = try await f.store.pageRecentMessages(ownerUserID: "user", roomID: f.room.id)
        XCTAssertEqual(after.messages.count, 1)
        let summary = try XCTUnwrap(after.messages.first)
        XCTAssertEqual(summary.senderID, f.agent.id)
        XCTAssertEqual(summary.senderKind, .agent)
        XCTAssertEqual(summary.selectedProjects, [])
        XCTAssertTrue(summary.content.hasSuffix("聊了天空的颜色。"))
        let outstanding = try await f.store.hasOutstandingDeliveries(ownerUserID: "user")
        XCTAssertFalse(outstanding)
        let profile = try await f.store.voiceProfile(owner: "user", room: f.room.id, agent: f.agent.id)
        XCTAssertEqual(profile.draft.thinkingLevel, "high")
    }

    func testInterruptionIgnoresLateDeltasAndCancelledReplyInSummary() async throws {
        let f = try await fixture()
        defer { try? FileManager.default.removeItem(at: f.folder) }
        f.call.submit("你好", id: UUID())
        try await waitFor { f.log.events.contains(.speech("你好。")) }
        f.call.interrupt()
        await f.model.resume()
        try await f.call.finish()
        let requests = await f.model.requests
        XCTAssertEqual(requests.count, 2)
        XCTAssertFalse(requests.last?.last?.content.contains("很高兴") == true)
        XCTAssertFalse(f.log.events.contains(.speech("很高兴见到你。")))
    }

    func testEmptyCallAndSummaryRetry() async throws {
        let empty = try await fixture()
        defer { try? FileManager.default.removeItem(at: empty.folder) }
        try await empty.call.finish()
        let count = await empty.model.requests.count
        XCTAssertEqual(count, 0)
        let f = try await fixture()
        defer { try? FileManager.default.removeItem(at: f.folder) }
        await f.model.failSummaryOnce()
        f.call.submit("天空是什么颜色", id: UUID())
        try await waitFor { f.log.events.last == .thinking(false) }
        do {
            try await f.call.finish()
            XCTFail("Expected a failed summary")
        } catch AgentRuntimeError.timeout {}
        let before = try await f.store.listMessages(ownerUserID: "user", roomID: f.room.id)
        XCTAssertTrue(before.isEmpty)
        try await f.call.finish()
        let messages = try await f.store.listMessages(ownerUserID: "user", roomID: f.room.id)
        XCTAssertEqual(messages.count, 1)
    }

    func testTaskAndEscalationUseDurableScopedDeliveryWithoutFillingHistory() async throws {
        for text in ["检查一下项目进度", "现在怎么样"] {
            let f = try await fixture()
            defer { try? FileManager.default.removeItem(at: f.folder) }
            let id = UUID()
            f.call.submit(text, id: id)
            try await waitFor { f.log.scheduled == 1 }
            let requests = await f.model.requests
            XCTAssertEqual(requests.count, text == "现在怎么样" ? 1 : 0)
            XCTAssertFalse(f.log.events.contains(.speech("<AGENT>")))
            let replay = try await f.session.submitTask(text, utterance: id)
            XCTAssertTrue(replay.deduplicated)
            XCTAssertTrue(replay.deliveries.isEmpty)
            let delivery = try await f.store.claimNextDelivery(ownerUserID: "user", agentID: f.agent.id, nowUnixMs: 100)
            XCTAssertEqual(delivery?.messageID, replay.message.id)
            let root = replay.message.id
            let context = try LocalAgentChatRunContext(
                ownerUserID: "user", projectID: f.room.projectID, roomID: f.room.id, agentID: f.agent.id,
                deliveryID: XCTUnwrap(delivery?.id), triggerMessageID: root, rootMessageID: root,
                runID: "voice", hopCount: 0, selectedProjects: []
            )
            let service = NativeAgentGroupChatService(databaseURL: f.folder.appendingPathComponent("chat.db"))
            let other = try await service.store()
            let trigger = try await other.message(ownerUserID: "user", roomID: f.room.id, messageID: root)
            XCTAssertEqual(trigger?.content, text)
            let relay = try await LocalAgentRelayMCPServer(service: f.service).connect(
                context: context, progressiveCommunication: true
            )
            let inbox = try await relay.execute(.init(id: "read", name: "chat_read_inbox", arguments: "{}"))
            XCTAssertTrue(inbox.content.contains(text))
            let reply = try await relay.execute(.init(
                id: "reply", name: "chat_send_message", arguments: #"{"content":"还在处理。"}"#
            ))
            XCTAssertFalse(reply.isError)
            try await waitFor { f.log.events.contains(.speech("还在处理。")) }
            let done = try await relay.execute(.init(id: "done", name: "agent_cycle_complete", arguments: "{}"))
            XCTAssertFalse(done.isError)
            let hidden = try await f.store.pageRecentMessages(ownerUserID: "user", roomID: f.room.id, limit: 1)
            let forward = try await other.pageMessages(ownerUserID: "user", roomID: f.room.id)
            let history = try await f.store.agentHistory(context: context, roomID: f.room.id, limit: 10)
            let snapshot = try await f.store.activeConversationListSnapshot(ownerUserID: "user")
            XCTAssertTrue(hidden.messages.isEmpty && forward.messages.isEmpty && history.isEmpty)
            XCTAssertNil(snapshot.latestMessageByRoomID[f.room.id])
            try await f.call.finish()
            let summary = await f.model.requests.last?.last?.content
            XCTAssertTrue(summary?.contains("还在处理。") == true)
            _ = try await f.store.postMessage(ownerUserID: "user", roomID: f.room.id, draft: .init(
                senderKind: .agent, senderID: f.agent.id, content: "任务完成。", replyToMessageID: root,
                rootMessageID: root, selectedProjects: []
            ))
            let final = try await other.listMessages(ownerUserID: "user", roomID: f.room.id)
            XCTAssertEqual(final.count, 2)
            XCTAssertTrue(final.contains { $0.content == "任务完成。" })
            XCTAssertFalse(f.log.events.contains(.speech("任务完成。")))
        }
    }

    func testLongCallKeepsEarlierAndLaterTurnsInOneSummary() async throws {
        let f = try await fixture()
        defer { try? FileManager.default.removeItem(at: f.folder) }
        try await f.call.finish()
        let turns = [
            AgentMessage(role: .user, content: "开头" + String(repeating: "长句", count: 6_350)),
            AgentMessage(role: .assistant, content: "结尾")
        ]
        let first = try await f.session.summarize(turns, title: "摘要")
        let second = try await f.session.summarize(turns, title: "摘要")
        XCTAssertEqual(first?.id, second?.id)
        let requests = await f.model.requests
        XCTAssertEqual(requests.count, 2)
        XCTAssertTrue(requests.first?.last?.content.contains("开头") == true)
        XCTAssertTrue(requests.last?.last?.content.contains("结尾") == true)
        XCTAssertTrue(requests.last?.last?.content.contains("聊了天空的颜色。") == true)
        let saved = try await f.store.listMessages(ownerUserID: "user", roomID: f.room.id)
        XCTAssertEqual(saved.count, 1)
    }

    func testRoutingAndSafeReadout() {
        for text in ["你好呀", "你叫什么名字", "十二乘三等于几", "为什么天是蓝色的"] {
            XCTAssertFalse(VoicePolicy.requiresAgent(text), text)
        }
        for text in ["今天的天气", "打开文档", "帮我发布", "项目到哪了", "请批准", "看看最近的工作", "执行一下"] {
            XCTAssertTrue(VoicePolicy.requiresAgent(text), text)
        }
        for text in ["<AGENT>", "密码是秘密。", "https://example.invalid。", "sk-dont-speak。", "```代码。"] {
            var output = VoiceReadout()
            XCTAssertNil(output.receive(text))
        }
        var output = VoiceReadout()
        XCTAssertNil(output.receive("第一"))
        XCTAssertEqual(output.receive("句。第二"), "第一句。")
        XCTAssertNil(output.receive("句。"))
        XCTAssertEqual(output.finish("第一句。第二句。"), "第二句。")
        XCTAssertNil(output.finish("第一句。"))
    }
}

private actor VoiceModel: AgentServiceProviding, AgentModelClient {
    private(set) var requests = [[AgentMessage]]()
    private var failOnce = false
    private var paused = true

    func resume() { paused = false }
    func failSummaryOnce() { failOnce = true }

    func makeAgentModel(configID: String, policy: AgentRunPolicy, thinkingLevel: String?) async throws -> any AgentModelClient {
        XCTAssertEqual(configID, "model")
        XCTAssertEqual(thinkingLevel, "low")
        return self
    }

    func makeAgentModel(configID: String, policy: AgentRunPolicy) async throws -> any AgentModelClient {
        throw AgentRuntimeError.invalidPolicy
    }

    func makeAgentMemory(scope: AgentMemoryScope) async throws -> any AgentMemoryServicing {
        throw AgentRuntimeError.invalidPolicy
    }

    func complete(messages: [AgentMessage], tools: [AgentToolDefinition], timeout: TimeInterval) async throws -> AgentMessage {
        throw AgentRuntimeError.invalidResponse
    }

    func stream(messages: [AgentMessage], tools: [AgentToolDefinition], timeout: TimeInterval,
                onEvent: @escaping @Sendable (AgentModelStreamEvent) async -> Void) async throws -> AgentMessage {
        XCTAssertTrue(tools.isEmpty)
        requests.append(messages)
        if messages.first?.content.contains("整理简短摘要") == true {
            if failOnce { failOnce = false; throw AgentRuntimeError.timeout }
            return .init(role: .assistant, content: "聊了天空的颜色。")
        }
        if messages.last?.content == "现在怎么样" {
            await onEvent(.textDelta("<AGENT>"))
            return .init(role: .assistant, content: "<AGENT>")
        }
        if messages.last?.content == "你好" {
            await onEvent(.textDelta("你"))
            await onEvent(.textDelta("好。"))
            while paused && !Task.isCancelled { try? await Task.sleep(for: .milliseconds(5)) }
            await onEvent(.textDelta("很高兴见到你。"))
            return .init(role: .assistant, content: "你好。很高兴见到你。")
        }
        return .init(role: .assistant, content: "因为光的散射。")
    }
}
