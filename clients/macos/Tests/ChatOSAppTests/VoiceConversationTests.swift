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
        weak var playback: VoiceConversation?
    }

    private struct Fixture {
        let folder: URL
        let room: ProjectAgentRoom
        let agent: LocalAgentProfile
        let store: PostgresAgentGroupChatStore
        let service: NativeAgentGroupChatService
        let model: VoiceModel
        let session: LocalAgentVoiceSession
        let call: VoiceConversation
        let log: Log
    }

    private func fixture(autoPlay: Bool = true) async throws -> Fixture {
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
        let call = VoiceConversation(session: session, owner: "user", room: room.id, agent: agent.id, mode: .legacy,
                                     schedule: { log.scheduled += 1 }, emit: { event in
            log.events.append(event)
            if case .speech = event { log.playback?.didPlay() }
        })
        if autoPlay { log.playback = call }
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
        let profile = try await f.store.activeDirectProfile(owner: "user", room: f.room.id, agent: f.agent.id)
        XCTAssertEqual(profile.draft.thinkingLevel, "high")
    }

    func testNewCallAfterRestartReceivesOlderLessonAndRecentTextButKeepsRecallAndSummaryLocal() async throws {
        let f = try await fixture()
        defer { try? FileManager.default.removeItem(at: f.folder) }
        let project = ProjectAgentMessageProject(id: "p", name: "原名")
        let scheduler = LocalAgentGroupChatScheduler(service: f.service, services: f.model)
        let first = try await scheduler.openVoiceSession(owner: "user", room: f.room.id, agent: f.agent.id, projects: [project])
        await first.close()
        await f.model.setSummary("已练习 I slept all day。约好用慢速英语，听不懂时用中文解释。")
        _ = try await first.summarize([.init(role: .user, content: "不应跨通话的逐字字幕")], title: "Voice Call Summary")
        let second = try await scheduler.openVoiceSession(owner: "user", room: f.room.id, agent: f.agent.id, projects: [project])
        await second.close()
        await f.model.setSummary("本次没有练习，用户希望下次接着上课。")
        _ = try await second.summarize([.init(role: .user, content: "下次继续")], title: "语音通话摘要")
        _ = try await f.store.postMessage(ownerUserID: "user", roomID: f.room.id, draft: .init(
            senderKind: .human, senderID: "user", content: "下次练习点餐", selectedProjects: [project]
        ))
        let reopened = NativeAgentGroupChatService(databaseURL: f.folder.appendingPathComponent("chat.db"))
        let next = LocalAgentGroupChatScheduler(service: reopened, services: f.model)
        let call = try await next.openVoiceSession(
            owner: "user", room: f.room.id, agent: f.agent.id, projects: [.init(id: "p", name: "新名")]
        )
        XCTAssertEqual(call.initialMemoryCount, 3)
        let log = Log()
        let conversation = VoiceConversation(session: call, owner: "user", room: f.room.id, agent: f.agent.id, mode: .legacy,
                                             schedule: { log.scheduled += 1 }, emit: { log.events.append($0) })
        conversation.submit("我们上次说好的英语课呢？", id: UUID())
        try await waitFor { log.events.last == .thinking(false) }
        let requests = await f.model.requests
        XCTAssertEqual(requests.count, 3, "Opening the call should not invoke a model")
        let input = try XCTUnwrap(requests.last)
        XCTAssertEqual(input.last?.content, "我们上次说好的英语课呢？")
        XCTAssertEqual(input.map(\.role), [.system, .user, .user])
        let context = input.dropFirst().first?.content ?? ""
        for text in ["call_context", "I slept all day", "慢速英语", "本次没有练习", "下次练习点餐"] {
            XCTAssertTrue(context.contains(text), text)
        }
        XCTAssertFalse(context.contains("不应跨通话的逐字字幕"))
        XCTAssertEqual(log.scheduled, 0)
        conversation.submit("你上一句说了什么", id: UUID())
        XCTAssertEqual(log.events.last, .speech("这次通话里还没说到那一句。"))
        await f.model.setSummary("今天只是询问课程。")
        try await conversation.finish()
        let summaryInput = await f.model.requests.last?.last?.content ?? ""
        XCTAssertTrue(summaryInput.contains("我们上次说好的英语课呢"))
        XCTAssertFalse(summaryInput.contains("I slept all day"))
        XCTAssertFalse(summaryInput.contains("下次练习点餐"))
        await f.session.close()
    }

    func testVoiceHistoryStaysSeparateFromLiveNotesAndWorkOnFollowUp() async throws {
        let f = try await fixture()
        defer { try? FileManager.default.removeItem(at: f.folder) }
        XCTAssertEqual(f.session.initialMemoryCount, 0)
        await f.session.close()
        _ = try await f.store.postMessage(ownerUserID: "user", roomID: f.room.id, draft: .init(
            senderKind: .human, senderID: "user", content: "想练英语", selectedProjects: []
        ))
        let scheduler = LocalAgentGroupChatScheduler(service: f.service, services: f.model)
        let call = try await scheduler.openVoiceSession(owner: "user", room: f.room.id, agent: f.agent.id, projects: [])
        _ = try await call.answer([.init(role: .user, content: "接着练吧")]) { _ in }
        _ = try await call.answer([.init(role: .user, content: "然后呢")], digest: "本次练了点餐", work: "正在查询") { _ in }
        let requests = await f.model.requests
        XCTAssertEqual(requests.count, 2)
        for input in requests {
            let context = try XCTUnwrap(input.dropFirst().first?.content)
            XCTAssertTrue(context.contains("想练英语"))
            XCTAssertTrue(context.contains("user_text"))
        }
        let followUp = try XCTUnwrap(requests.last?.dropFirst().first?.content)
        XCTAssertTrue(followUp.contains("本次练了点餐"))
        XCTAssertTrue(followUp.contains("正在查询"))
        await call.close()
    }

    func testVoiceMemoryWithRealDeviceHostRestartAndProjectSwitch() async throws {
        guard let executable = ProcessInfo.processInfo.environment["CHATOS_LOCAL_AGENT_HOST_PATH"] else {
            throw XCTSkip("Set CHATOS_LOCAL_AGENT_HOST_PATH to a built Host")
        }
        let f = try await fixture()
        defer { try? FileManager.default.removeItem(at: f.folder) }
        await f.session.close()
        let host = NativeLocalAgentHostLifecycle(configuration: .init(
            executableURL: URL(fileURLWithPath: executable), databaseURL: f.folder.appendingPathComponent("host.db")
        ))
        await f.model.useHost(host)
        let scheduler = LocalAgentGroupChatScheduler(service: f.service, services: f.model)
        func call(_ id: String) async throws -> LocalAgentVoiceSession {
            try await scheduler.openVoiceSession(owner: "user", room: f.room.id, agent: f.agent.id,
                                                 projects: [.init(id: id, name: "Project")])
        }
        do {
            try await host.start(ownerUserID: "user")
            let first = try await call("a")
            await first.close()
            await f.model.setSummary("已学 I slept all day")
            _ = try await first.summarize([.init(role: .user, content: "临时字幕")], title: "摘要")
            await host.stop()
            try await host.start(ownerUserID: "user")
            let textScope = try AgentMemoryScope(
                tenantID: "user", agentID: f.agent.id, projectID: "a", runID: UUID(), runtimeScope: "direct-message"
            )
            let textMemory = NativeDeviceAgentMemory(host: host, scope: textScope)
            try await textMemory.ensureThread()
            let provider = AgentMemoryContextProvider(scope: textScope, service: textMemory)
            var checkpoint = AgentRunCheckpoint(scope: textScope.runtimeScope, messages: [
                .init(role: .system, content: "私聊"), .init(role: .user, content: "请处理本次私聊消息。")
            ])
            checkpoint.id = textScope.runID
            let prepared = try await provider.prepare(
                checkpoint: provider.bind(checkpoint), tools: [],
                modelCapability: XCTUnwrap(f.model.memoryCapabilitySnapshot),
                deadline: Date().addingTimeInterval(10), record: { _, _ in }
            )
            XCTAssertTrue(prepared.messages.contains { $0.content.contains("I slept all day") })
            XCTAssertFalse(prepared.messages.contains { $0.content.contains("临时字幕") })
            _ = try await f.store.postMessage(ownerUserID: "user", roomID: f.room.id, draft: .init(
                senderKind: .human, senderID: "user", content: "下次点餐", selectedProjects: [.init(id: "a", name: "Project")]
            ))
            let other = try await call("b")
            XCTAssertEqual(other.initialMemoryCount, 0)
            await other.close()
            let next = try await call("a")
            XCTAssertEqual(next.initialMemoryCount, 2)
            _ = try await next.answer([.init(role: .user, content: "继续")]) { _ in }
            let request = await f.model.requests.last
            XCTAssertTrue(request?.contains { $0.content.contains("I slept all day") } == true)
            XCTAssertTrue(request?.contains { $0.content.contains("下次点餐") } == true)
            XCTAssertFalse(request?.contains { $0.content.contains("临时字幕") } == true)
            await next.close()
            await host.stop()
        } catch {
            await host.stop()
            throw error
        }
    }

    func testCorrectionsAndForgettingApplyDuringCallWithoutReloadingChat() async throws {
        let f = try await fixture()
        defer { try? FileManager.default.removeItem(at: f.folder) }
        let device = f.model.device
        await device.replaceMemory("已更正为慢速英语")
        _ = try await f.session.answer([.init(role: .user, content: "继续练习")]) { _ in }
        let first = await f.model.requests.last
        XCTAssertTrue(first?.contains { $0.content.contains("已更正为慢速英语") } == true)
        await device.replaceMemory(nil)
        _ = try await f.session.answer([.init(role: .user, content: "还有呢")]) { _ in }
        let second = await f.model.requests.last
        XCTAssertEqual(second?.count, 2)
        let scope = await device.scope
        XCTAssertEqual(scope?.threadID, "client-agent:agent:\(f.agent.id)")
        XCTAssertNil(scope?.projectSubjectID)
        await f.session.close()
    }

    func testLostImportAcknowledgementRetriesSummaryWithoutReplayingItAfterForget() async throws {
        let f = try await fixture()
        defer { try? FileManager.default.removeItem(at: f.folder) }
        let device = f.model.device
        await device.failNextImport()
        await f.session.close()
        let turns = [AgentMessage(role: .user, content: "仅在本次通话的字幕")]
        do {
            _ = try await f.session.summarize(turns, title: "摘要")
            XCTFail("Lost acknowledgement must be retryable")
        } catch AgentRuntimeError.timeout {}
        let saved = await f.session.hasSavedSummary
        XCTAssertTrue(saved)
        _ = try await f.session.summarize(turns, title: "摘要")
        let records = await device.records
        XCTAssertEqual(records.count, 2)
        XCTAssertFalse(records.contains { $0.message.content.contains("仅在本次通话的字幕") })
        let requests = await f.model.requests
        XCTAssertEqual(requests.count, 1)
        await device.replaceMemory(nil)
        let scheduler = LocalAgentGroupChatScheduler(service: f.service, services: f.model)
        let call = try await scheduler.openVoiceSession(owner: "user", room: f.room.id, agent: f.agent.id, projects: [])
        XCTAssertEqual(call.initialMemoryCount, 0)
        let visible = try await f.store.listMessages(ownerUserID: "user", roomID: f.room.id)
        XCTAssertEqual(visible.count, 1)
        await call.close()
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

    private func post(_ text: String, to root: String, in f: Fixture) async throws {
        _ = try await f.store.postMessage(ownerUserID: "user", roomID: f.room.id, draft: .init(
            senderKind: .agent, senderID: f.agent.id, content: text, replyToMessageID: root,
            rootMessageID: root, selectedProjects: []
        ))
    }

    private func claim(_ f: Fixture) async throws -> ProjectAgentDelivery {
        let value = try await f.store.claimNextDelivery(ownerUserID: "user", agentID: f.agent.id, nowUnixMs: 100)
        return try XCTUnwrap(value)
    }

    func testRecallNeverCallsModelOrQuotesAnUnplayedAnswer() async throws {
        let f = try await fixture(autoPlay: false)
        defer { try? FileManager.default.removeItem(at: f.folder) }
        f.call.submit("我明天去上海", id: UUID())
        try await waitFor { f.log.events.last == .thinking(false) }
        f.call.submit("对去见客户", id: UUID())
        try await waitFor { f.log.events.last == .thinking(false) }
        f.call.submit("你上一句说了什么", id: UUID())
        XCTAssertEqual(f.log.events.last, .speech("这次通话里还没说到那一句。"))
        f.call.submit("我上上去说了什么", id: UUID())
        XCTAssertEqual(f.log.events.last, .speech("你说的是，对去见客户"))
        f.call.didPlay()
        let requests = await f.model.requests
        XCTAssertEqual(requests.count, 2)
        XCTAssertFalse(requests[1].contains { $0.role == .assistant })
        try await f.call.finish()
        let summary = await f.model.requests.last?.last?.content ?? ""
        XCTAssertFalse(summary.contains("光的散射"))
        XCTAssertTrue(summary.contains("你说的是，对去见客户"))
        XCTAssertEqual(f.log.scheduled, 0)
    }

    func testInterruptedVoiceRemembersOnlyFinishedFirstSentence() async throws {
        let f = try await fixture(autoPlay: false)
        defer { try? FileManager.default.removeItem(at: f.folder) }
        f.call.submit("你好", id: UUID())
        try await waitFor { f.log.events.contains(.speech("你好。")) }
        f.call.didPlay()
        await f.model.resume()
        try await waitFor { f.log.events.contains(.speech("很高兴见到你。")) }
        f.call.submit("你刚才说了什么", id: UUID())
        XCTAssertEqual(f.log.events.last, .speech("我说的是，你好。"))
        try await f.call.finish()
        let summary = await f.model.requests.last?.last?.content ?? ""
        XCTAssertFalse(summary.contains("很高兴"))
    }

    func testResultWaitsForInputAndForegroundThenUsesToolFreeReadout() async throws {
        let f = try await fixture()
        defer { try? FileManager.default.removeItem(at: f.folder) }
        f.call.submit("查一下上海天气", id: UUID())
        try await waitFor { f.log.scheduled == 1 }
        let task = try await claim(f)
        f.call.beginInput()
        try await post("上海有雨。参考 https://example.invalid", to: task.messageID, in: f)
        try await Task.sleep(for: .milliseconds(60))
        XCTAssertFalse(f.log.events.contains { if case .speech = $0 { true } else { false } })
        f.call.submit("你好", id: UUID())
        try await waitFor { f.log.events.contains(.speech("你好。")) }
        XCTAssertFalse(f.log.events.contains(.speech("上海有雨，记得带伞。")))
        await f.model.resume()
        try await waitFor { f.log.events.contains(.speech("上海有雨，记得带伞。")) }
        let spoken = f.log.events.compactMap { event -> String? in
            if case let .speech(text) = event { return text }
            return nil
        }
        XCTAssertEqual(spoken, ["你好。", "很高兴见到你。", "上海有雨，记得带伞。"])
        let requests = await f.model.requests
        XCTAssertFalse(requests.contains { $0.last?.content.contains("example.invalid") == true })
        try await f.call.finish()
    }

    func testCorrectionKeepsOriginalQueryForInboxAndIgnoresStaleResult() async throws {
        let f = try await fixture()
        defer { try? FileManager.default.removeItem(at: f.folder) }
        f.call.submit("帮我查明天上海天气", id: UUID())
        try await waitFor { f.log.scheduled == 1 }
        let first = try await claim(f)
        f.call.beginInput()
        try await post("上海阴天。", to: first.messageID, in: f)
        await Task.yield()
        f.call.submit("换成杭州", id: UUID())
        try await waitFor { f.log.scheduled == 2 }
        // The manager processes one delivery at a time. A delayed reply
        // from delegated work on the first root can arrive after this cycle.
        _ = try await f.store.completeManagerCycleDelivery(
            ownerUserID: "user", deliveryID: first.id, agentID: f.agent.id,
            readThroughMessageIDsByRoom: [f.room.id: first.messageID], nowUnixMs: 200
        )
        let second = try await claim(f)
        let context = try LocalAgentChatRunContext(
            ownerUserID: "user", projectID: f.room.projectID, roomID: f.room.id, agentID: f.agent.id,
            deliveryID: second.id, triggerMessageID: second.messageID, rootMessageID: second.messageID,
            runID: "voice", hopCount: 0, selectedProjects: []
        )
        let relay = try await LocalAgentRelayMCPServer(service: f.service).connect(context: context, progressiveCommunication: true)
        let inbox = try await relay.execute(.init(id: "read", name: "chat_read_inbox", arguments: "{}"))
        XCTAssertTrue(inbox.content.contains("换成杭州"))
        XCTAssertTrue(inbox.content.contains("voice_context"))
        XCTAssertTrue(inbox.content.contains("帮我查明天上海天气"))
        try await post("上海有雨。", to: first.messageID, in: f)
        try await post("杭州晴。", to: second.messageID, in: f)
        try await waitFor { f.log.events.contains(.speech("杭州晴。")) }
        XCTAssertFalse(f.log.events.contains(.speech("上海有雨。")))
        XCTAssertFalse(f.log.events.contains(.speech("上海阴天。")))
        try await f.call.finish()
        let summary = await f.model.requests.last?.last?.content ?? ""
        XCTAssertFalse(summary.contains("上海有雨。"))
        XCTAssertTrue(summary.contains("杭州晴。"))
    }

    func testStatusAndCancellationNeverDuplicateOrStopUnrelatedWork() async throws {
        let f = try await fixture()
        defer { try? FileManager.default.removeItem(at: f.folder) }
        let other = LocalAgentGroupChatScheduler(service: f.service, services: f.model)
        let separate = try await other.openVoiceSession(owner: "user", room: f.room.id, agent: f.agent.id, projects: [])
        let post = try await separate.submitTask("另一通电话", utterance: UUID())
        let unrelated = try XCTUnwrap(post.deliveries.first)
        do {
            _ = try await f.session.taskStatus(unrelated, cancelPending: true)
            XCTFail("An unrelated call must not control a delivery")
        } catch AgentGroupChatError.permissionDenied {}
        f.call.submit("查一下上海天气", id: UUID())
        try await waitFor { f.log.scheduled == 1 }
        f.call.submit("好了没", id: UUID())
        try await waitFor { f.log.events.contains(.speech("还在排队，有结果我就告诉你。")) }
        f.call.submit("取消刚才的任务", id: UUID())
        try await waitFor { f.log.events.contains(.speech("已经取消了。")) }
        XCTAssertEqual(f.log.scheduled, 1)
        let remaining = try await claim(f)
        XCTAssertEqual(remaining.id, unrelated.id)
        let status = try await separate.taskStatus(remaining, cancelPending: true)
        XCTAssertEqual(status, .running)
        let pending = try await f.store.hasPendingDeliveries(ownerUserID: "user")
        XCTAssertFalse(pending)
        await separate.close()
        try await f.call.finish()
    }

    func testStatusPollingRecoversWithoutSubmittingAnotherRequest() async throws {
        let f = try await fixture()
        defer { try? FileManager.default.removeItem(at: f.folder) }
        let post = try await f.session.submitTask("查天气", utterance: UUID())
        let delivery = try await claim(f)
        XCTAssertEqual(delivery.messageID, post.message.id)
        let work = VoiceWork(delivery: delivery, question: "查天气", reference: nil, turn: 1)
        var delays = [Duration]()
        let result = try await work.pollStatus(read: {
            if delays.count < 2 { throw AgentGroupChatError.storage("busy") }
            return try await f.session.taskStatus(delivery)
        }, wait: { delay in
            XCTAssertTrue(work.context.contains("暂时无法确认"))
            delays.append(delay)
        })
        XCTAssertEqual(delays, [.milliseconds(500), .seconds(1)])
        XCTAssertEqual(result, .running)
        XCTAssertFalse(work.statusUnavailable)
        let count = try await f.store.scalarInt64("SELECT COUNT(*) FROM project_agent_deliveries", [])
        XCTAssertEqual(count, 1)
        await f.session.close()
    }

    func testStatusPollingStopsAfterBoundedRetriesOrLossOfAccess() async throws {
        let f = try await fixture()
        defer { try? FileManager.default.removeItem(at: f.folder) }
        _ = try await f.session.submitTask("查天气", utterance: UUID())
        let delivery = try await claim(f)
        let work = VoiceWork(delivery: delivery, question: "查天气", reference: nil, turn: 1)
        var delays = [Duration]()
        do {
            _ = try await work.pollStatus(read: { throw AgentGroupChatError.storage("busy") },
                                          wait: { delays.append($0) })
            XCTFail("Persistent failures must stop polling")
        } catch AgentGroupChatError.storage {}
        XCTAssertEqual(delays, [.milliseconds(500), .seconds(1), .seconds(2)])
        XCTAssertTrue(work.statusUnavailable)
        do {
            _ = try await work.pollStatus(read: { throw AgentGroupChatError.permissionDenied },
                                          wait: { _ in XCTFail("Do not retry a revoked route") })
            XCTFail("Access loss must stop polling")
        } catch AgentGroupChatError.permissionDenied {}
        var reads = 0
        do {
            _ = try await work.pollStatus(read: {
                reads += 1
                throw AgentGroupChatError.storage("busy")
            }, wait: { _ in work.stop() })
            XCTFail("Call ended during retry")
        } catch is CancellationError {}
        XCTAssertEqual(reads, 1)
        await f.session.close()
    }

    func testSlowTaskHasOneNoticeAndDoesNotPolluteRecall() async throws {
        let f = try await fixture()
        defer { try? FileManager.default.removeItem(at: f.folder) }
        f.call.submit("检查一下项目进度", id: UUID())
        try await waitFor { f.log.scheduled == 1 }
        let task = try await claim(f)
        try await waitFor { f.log.events.contains(.speech("我在看进度，咱们可以接着聊。")) }
        f.call.submit("你上一句说了什么", id: UUID())
        XCTAssertEqual(f.log.events.last, .speech("这次通话里还没说到那一句。"))
        _ = try await f.store.failDelivery(ownerUserID: "user", deliveryID: task.id, error: "token xyz", nowUnixMs: 110)
        f.call.submit("查到了吗", id: UUID())
        try await waitFor { f.log.events.contains(.speech("刚才的请求没能完成。")) }
        XCTAssertEqual(f.log.scheduled, 1)
        try await f.call.finish()
        let summary = await f.model.requests.last?.last?.content ?? ""
        XCTAssertFalse(summary.contains("咱们可以接着聊"))
        XCTAssertFalse(summary.contains("token"))
    }

    func testFollowUpKeepsContextAndSeveralRequestsNeedClarification() async throws {
        let f = try await fixture()
        defer { try? FileManager.default.removeItem(at: f.folder) }
        f.call.submit("查一下上海天气", id: UUID())
        try await waitFor { f.log.scheduled == 1 }
        f.call.submit("杭州呢", id: UUID())
        try await waitFor { f.log.scheduled == 2 }
        f.call.submit("取消", id: UUID())
        try await waitFor { f.log.events.contains(.speech("有几件事在处理，你指的是哪一个？")) }
        let count = try await f.store.scalarInt64("SELECT COUNT(*) FROM project_agent_deliveries WHERE status = 'pending'", [])
        XCTAssertEqual(count, 2)
        f.call.submit("第一个", id: UUID())
        try await waitFor { f.log.events.contains(.speech("已经取消了。")) }
        let second = try await claim(f)
        let message = try await f.store.message(ownerUserID: "user", roomID: f.room.id, messageID: second.messageID)
        XCTAssertEqual(message?.content, "杭州呢")
        XCTAssertEqual(f.log.scheduled, 2)
        try await f.call.finish()
    }

    func testLongCallUpdatesEphemeralContextWithoutPostingTurns() async throws {
        let f = try await fixture()
        defer { try? FileManager.default.removeItem(at: f.folder) }
        for index in 0..<20 {
            f.call.submit("聊聊第\(index)个话题", id: UUID())
            try await waitFor { f.log.events.last == .thinking(false) }
        }
        let requests = await f.model.requests
        XCTAssertTrue(requests.contains { $0.first?.content.contains("Update the call digest") == true })
        XCTAssertTrue(requests.last?.dropFirst().first?.content.contains("call_context") == true)
        f.call.submit("我第一句说了什么", id: UUID())
        XCTAssertEqual(f.log.events.last, .speech("你说的是，聊聊第0个话题"))
        let count = try await f.store.scalarInt64("SELECT COUNT(*) FROM project_agent_messages", [])
        XCTAssertEqual(count, 0)
        try await f.call.finish()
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

extension VoiceConversationTests {
    func testOnlyOriginalTaskReferenceSurvivesReplayAndHangup() async throws {
        let f = try await fixture()
        defer { try? FileManager.default.removeItem(at: f.folder) }
        _ = try await f.session.submitTask("查一下那里", utterance: UUID(), liveContext: "私人闲聊")
        let id = UUID()
        let original = String(repeating: "查", count: 405)
        _ = try await f.session.submitTask("换成杭州", utterance: id, reference: original)
        let replay = try await f.session.submitTask("换成杭州", utterance: id, reference: "另一个任务")
        XCTAssertTrue(replay.deduplicated)
        await f.session.close()
        let count = try await f.store.scalarInt64("SELECT COUNT(voice_task_reference) FROM project_agent_messages", [])
        XCTAssertEqual(count, 1)
        let preserved = try await f.store.scalarInt64("""
            SELECT COUNT(*) FROM project_agent_messages WHERE id = ? AND voice_task_reference = ?
            """, [.text(replay.message.id), .text(String(original.prefix(400)))])
        XCTAssertEqual(preserved, 1)
    }

    func testReviewContextAfterHangup() async throws {
        let f = try await fixture()
        defer { try? FileManager.default.removeItem(at: f.folder) }
        f.call.submit("帮我查明天上海天气", id: UUID())
        try await waitFor { f.log.scheduled == 1 }
        let first = try await claim(f)
        f.call.submit("换成杭州", id: UUID())
        try await waitFor { f.log.scheduled == 2 }
        _ = try await f.store.completeManagerCycleDelivery(
            ownerUserID: "user", deliveryID: first.id, agentID: f.agent.id,
            readThroughMessageIDsByRoom: [f.room.id: first.messageID], nowUnixMs: 200
        )
        try await f.call.finish()
        let second = try await claim(f)
        let context = try LocalAgentChatRunContext(
            ownerUserID: "user", projectID: f.room.projectID, roomID: f.room.id, agentID: f.agent.id,
            deliveryID: second.id, triggerMessageID: second.messageID, rootMessageID: second.messageID,
            runID: "voice", hopCount: 0, selectedProjects: []
        )
        let reopened = NativeAgentGroupChatService(databaseURL: f.folder.appendingPathComponent("chat.db"))
        let relay = try await LocalAgentRelayMCPServer(service: reopened).connect(context: context, progressiveCommunication: true)
        let inbox = try await relay.execute(.init(id: "read", name: "chat_read_inbox", arguments: "{}"))
        XCTAssertTrue(inbox.content.contains("换成杭州"))
        XCTAssertTrue(inbox.content.contains("帮我查明天上海天气"), "lost prior query")
    }

    func testTaskStatusAndNumbersUseTheOriginalWithoutCallingTheModel() async throws {
        let f = try await fixture()
        defer { try? FileManager.default.removeItem(at: f.folder) }
        f.call.submit("查一下上海天气", id: UUID())
        try await waitFor { f.log.scheduled == 1 }
        let task = try await claim(f)
        try await post("**温度是-5度。**", to: task.messageID, in: f)
        try await waitFor { f.log.events.contains(.speech("温度是-5度。")) }
        try await post("**检查未通过。**", to: task.messageID, in: f)
        try await waitFor { f.log.events.contains(.speech("检查未通过。")) }
        let requests = await f.model.requests
        XCTAssertTrue(requests.isEmpty)
        try await f.call.finish()
    }

    func testReviewParaphrase() throws {
        let fallback = String(localized: "详细内容请看通话字幕。")
        for text in ["金额>5元", "数量为3*4", "第一项成功。" + String(repeating: "其他项未通过。", count: 20)] {
            XCTAssertEqual(VoicePolicy.spoken(text, allowExcerpt: false), fallback)
        }
        XCTAssertTrue(VoicePolicy.requiresVerbatimResult("检查Failed，请重试。"))
        for (raw, candidate) in [
            ("**检查未通过。**", "检查已经通过。"),
            ("**Not approved.**", "Approved."),
            ("**4.5%**", "45%"),
            ("**−1.25℃**", "1.25℃"),
            ("**2元**", "2天"),
            ("**温度是-5度。**", "温度是5度。"),
            ("**一项成功，另一项未通过。**", "两项都成功了。"),
        ] {
            XCTAssertNotEqual(VoicePolicy.spoken(raw), raw)
            let source = try XCTUnwrap(VoicePolicy.resultForSpeech(raw))
            XCTAssertFalse(VoicePolicy.validParaphrase(candidate, source: source), candidate)
        }
    }
}
