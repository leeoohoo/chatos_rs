import ChatOSAgentRuntime
@testable import ChatOSApp
@testable import ChatOSConnector
import ChatOSCore
import XCTest

private actor LiveModel: AgentServiceProviding, AgentModelClient {
    struct Input: Sendable {
        let messages: [AgentMessage]
        let tools: [AgentToolDefinition]
        var content: String { messages.map(\.content).joined(separator: "\n") }
    }
    struct Step: Sendable {
        let text: String
        let calls: [AgentToolCall]
        let hold: Bool
        init(_ text: String = "", calls: [AgentToolCall] = [], hold: Bool = false) {
            self.text = text
            self.calls = calls
            self.hold = hold
        }
    }
    var queue: [Step] = []
    var inputs: [Input] = []
    var summaries: [String] = []
    var analyses: [Input] = []
    var released = false
    nonisolated let device = VoiceTestMemory()
    nonisolated var memoryCapabilitySnapshot: AgentModelCapabilitySnapshot? {
        try? .init(revision: "live", contextWindowTokens: 16_384, outputReserveTokens: 1000,
                   protocolOverheadEstimatorID: "test", tokenizerID: nil)
    }

    func add(_ steps: [Step]) { queue += steps }
    func release() { released = true }
    func makeAgentModel(configID: String, policy: AgentRunPolicy) async throws -> any AgentModelClient { self }
    func makeAgentMemory(scope: AgentMemoryScope) async throws -> any AgentMemoryServicing { device }
    func complete(messages: [AgentMessage], tools: [AgentToolDefinition], timeout: TimeInterval) async throws -> AgentMessage {
        throw AgentRuntimeError.invalidResponse
    }
    func stream(messages: [AgentMessage], tools: [AgentToolDefinition], timeout: TimeInterval,
                onEvent: @escaping @Sendable (AgentModelStreamEvent) async -> Void) async throws -> AgentMessage {
        let input = Input(messages: messages, tools: tools)
        if tools.isEmpty {
            if messages.last?.content.contains("previous_summary") == true {
                summaries.append(input.content)
                return .init(role: .assistant, content: "call summary")
            }
            analyses.append(input)
            let number = analyses.count
            while !released && !Task.isCancelled { try? await Task.sleep(for: .milliseconds(10)) }
            return .init(role: .assistant, content: "evidence-\(number)")
        }
        inputs.append(input)
        if queue.isEmpty { return .init(role: .assistant, toolCalls: [.init(id: UUID().uuidString, name: "voice_wait", arguments: "{}")]) }
        let step = queue.removeFirst()
        await onEvent(.textDelta(step.text))
        if step.hold {
            await onEvent(.toolCallDelta(index: 0, id: "partial", name: "agent_project_start_task", argumentsDelta: "{"))
            while !released && !Task.isCancelled { try? await Task.sleep(for: .milliseconds(10)) }
            await onEvent(.textDelta("迟到内容。"))
        }
        return .init(role: .assistant, content: step.text, toolCalls: step.calls)
    }
}

@MainActor
final class VoiceLiveDialogueTests: XCTestCase {
    @MainActor private final class Fixture {
        let folder: URL
        let agent: LocalAgentProfile
        let room: ProjectAgentRoom
        let store: PostgresAgentGroupChatStore
        let model: LiveModel
        let session: LocalAgentVoiceSession
        let notes: NativeLocalAgentNotepadService?
        var events = [VoiceConversation.Event]()
        var prepared = [String]()
        var scheduled = 0
        var call: VoiceConversation!
        var spoken: [String] { events.compactMap { if case let .speech(text) = $0 { text } else { nil } } }

        @MainActor init(notepad: NativeLocalAgentNotepadService? = nil, connector: NativeLocalConnectorService? = nil,
                        projects: NativeLocalProjectsService? = nil, selection: [ProjectAgentMessageProject] = []) async throws {
            notes = notepad
            folder = FileManager.default.temporaryDirectory.appendingPathComponent("live-\(UUID())")
            let service = NativeAgentGroupChatService(databaseURL: folder.appendingPathComponent("chat.db"))
            store = try await service.store()
            let draft = LocalAgentProfileDraft(name: "Agent", rolePrompt: "friendly", modelConfigID: "model",
                permissionIDs: notepad == nil ? [] : [LocalAgentPermission.privateNoteRead, LocalAgentPermission.privateNoteWrite])
            agent = try await store.createAgent(ownerUserID: "user", draft: draft)
            room = try await store.openHumanAgentDirect(ownerUserID: "user", agentID: agent.id)
            model = LiveModel()
            let scheduler = LocalAgentGroupChatScheduler(service: service, services: model, voiceProjects: projects,
                                                         voiceNotepad: notepad, directPluginConnector: connector)
            session = try await scheduler.openVoiceSession(owner: "user", room: room.id, agent: agent.id, projects: selection)
            call = VoiceConversation(session: session, owner: "user", room: room.id, agent: agent.id,
                prepare: { [weak self] in self?.prepared.append($0) }, schedule: { [weak self] in self?.scheduled += 1 },
                emit: { [weak self] in self?.events.append($0) })
        }
        deinit { try? FileManager.default.removeItem(at: folder) }
    }

    private func until(_ test: () async -> Bool, line: UInt = #line) async throws {
        for _ in 0..<300 {
            if await test() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("Expected live event", line: line)
        throw AgentRuntimeError.timeout
    }

    func testFourJobsOneBatchAndLatestSnapshotDuringInput() async throws {
        let f = try await Fixture()
        let calls: [AgentToolCall] = (1...4).map { .init(id: "a\($0)", name: "voice_analyze", arguments: "{\"objective\":\"topic-\($0)\"}") }
        await f.model.add([.init("从哪里开始？", calls: calls)])
        f.call.submit("想讨论一下", id: UUID())
        try await until { await f.model.analyses.count == 1 }
        XCTAssertEqual(f.spoken, ["从哪里开始？"])
        f.call.didPlay()
        try await until { await f.model.inputs.count >= 2 }
        let inputs = await f.model.inputs
        let second = inputs[1]
        XCTAssertEqual(inputs[0].tools, second.tools)
        XCTAssertTrue(second.messages.starts(with: inputs[0].messages))
        XCTAssertEqual(second.messages.filter { $0.role == .tool }.map(\.toolCallID), calls.map(\.id))
        XCTAssertTrue(second.messages.contains { $0.role == .assistant && $0.toolCalls.isEmpty && $0.content == "从哪里开始？" })
        XCTAssertEqual(inputs[0].messages.last?.role, .user)
        XCTAssertEqual(inputs[0].messages.last?.content, "想讨论一下")
        f.call.beginInput()
        let count = inputs.count
        await f.model.release()
        try await until { await f.model.analyses.count == 4 }
        try await Task.sleep(for: .milliseconds(160))
        let waiting = await f.model.inputs.count
        XCTAssertEqual(waiting, count)
        f.call.submit("只讨论最后一点", id: UUID())
        try await until { await f.model.inputs.count > count }
        let latest = await f.model.inputs.last?.content ?? ""
        for i in 1...4 { XCTAssertTrue(latest.contains("evidence-\(i)")) }
        XCTAssertTrue(latest.contains("只讨论最后一点"))
        XCTAssertEqual(f.scheduled, 0)
        let saved = try await f.store.listMessages(ownerUserID: "user", roomID: f.room.id)
        XCTAssertTrue(saved.isEmpty)
        try await f.call.finish()
        let summary = await f.model.summaries.first ?? ""
        XCTAssertFalse(summary.contains("evidence-"))
    }

    func testRevisionIgnoresLateAnswerAndDoesNotResubmitOnStaleVersion() async throws {
        let f = try await Fixture()
        await f.model.add([.init(calls: [.init(id: "start", name: "voice_analyze", arguments: #"{"objective":"original"}"#)])])
        f.call.submit("看看", id: UUID())
        try await until { await f.model.analyses.count == 1 }
        await f.model.add([.init(calls: [
            .init(id: "revise", name: "voice_control", arguments: #"{"ref":"w1","version":1,"action":"revise","objective":"corrected"}"#),
            .init(id: "late", name: "voice_control", arguments: #"{"ref":"w1","version":1,"action":"stop"}"#)
        ])])
        f.call.submit("纠正一下", id: UUID())
        try await until { await f.model.analyses.count == 2 }
        let revised = await f.model.analyses[1]
        XCTAssertTrue(revised.content.contains("纠正一下"))
        XCTAssertTrue(revised.content.contains("corrected"))
        XCTAssertTrue(revised.content.contains("rejected"))
        await f.model.release()
        try await until { await f.model.inputs.last?.content.contains("evidence-2") == true }
        let latest = await f.model.inputs.last?.content ?? ""
        XCTAssertFalse(latest.contains("evidence-1"))
        try await f.call.finish()
    }

    func testStreamingInterruptKeepsOnlyActualPlaybackAndNoPartialAction() async throws {
        let f = try await Fixture()
        let write = AgentToolCall(id: "old", name: "agent_project_start_task", arguments: #"{"objective":"job","authorization":"安排工作"}"#)
        await f.model.add([.init("第一句。第二句。还没讲完", calls: [write], hold: true), .init("已经更正。")])
        f.call.submit("安排工作", id: UUID())
        try await until { f.prepared == ["第二句。"] }
        f.call.didPlay()
        XCTAssertEqual(f.spoken, ["第一句。", "第二句。"])
        f.call.beginInput()
        f.call.submit("先停下", id: UUID())
        try await until { f.spoken.last == "已经更正。" }
        let latest = await f.model.inputs.last?.content ?? ""
        let played = await f.model.inputs.last?.messages.filter { $0.role == .assistant && $0.toolCalls.isEmpty }
        XCTAssertEqual(played?.map(\.content), ["第一句。"])
        XCTAssertTrue(latest.contains(#""interrupted":"第二句。还没讲完""#))
        XCTAssertFalse(latest.contains("迟到内容"))
        XCTAssertEqual(f.scheduled, 0)
        try await f.call.finish()
        let summary = await f.model.summaries.first ?? ""
        XCTAssertTrue(summary.contains("第一句"))
        XCTAssertFalse(summary.contains("第二句"))
        XCTAssertFalse(summary.contains("已经更正"))
    }

    func testHistoryIsOneScopedReadAndNeverCreatesAPost() async throws {
        let f = try await Fixture()
        let tools = await f.session.liveTools.map(\.name)
        XCTAssertTrue(tools.contains("chat_read_messages"))
        XCTAssertFalse(tools.contains("memory_search") || tools.contains("chat_search") || tools.contains("list_dir"))
        XCTAssertFalse(tools.contains("notepad_create_note"))
        _ = try await f.store.postMessage(ownerUserID: "user", roomID: f.room.id,
            draft: .init(senderKind: .human, senderID: "user", content: "exact quote", selectedProjects: []))
        _ = try await f.store.postMessage(ownerUserID: "user", roomID: f.room.id,
            draft: .init(senderKind: .human, senderID: "user", content: "exact excluded", selectedProjects: [.init(id: "p", name: "Project")]))
        await f.model.add([.init(calls: [.init(id: "a", name: "chat_read_messages", arguments: #"{"query":"exact"}"#)])])
        f.call.submit("查记录", id: UUID())
        try await until { await f.model.inputs.last?.content.contains("exact quote") == true }
        let input = await f.model.inputs.last?.content ?? ""
        XCTAssertFalse(input.contains("exact excluded"))
        XCTAssertEqual(f.scheduled, 0)
        try await f.call.finish()
    }

    func testOnlyOneFormalDeliverySurvivesHangupWithFullReference() async throws {
        let f = try await Fixture()
        let id = UUID()
        let evidence = String(repeating: "proof ", count: 120) + "tail"
        let arguments = #"{"objective":"report","constraints":"no edits","evidence":"\#(evidence)","authorization":"做报告"}"#
        await f.model.add([.init(calls: [
            .init(id: "a", name: "agent_project_start_task", arguments: arguments),
            .init(id: "b", name: "agent_project_start_task", arguments: arguments),
            .init(id: "c", name: "agent_project_start_task", arguments: #"{"objective":"different","authorization":"unrelated"}"#)
        ])])
        f.call.submit("做报告", id: id)
        f.call.submit("做报告", id: id)
        try await until { f.scheduled == 1 }
        try await f.call.finish()
        let pending = try await f.store.scalarInt64("SELECT COUNT(*) FROM project_agent_deliveries WHERE status = 'pending'", [])
        XCTAssertEqual(pending, 1)
        let retained = try await f.store.scalarInt64("""
            SELECT COUNT(*) FROM project_agent_messages
            WHERE voice_task_reference LIKE '%tail%' AND voice_task_reference LIKE '%no edits%'
            """, [])
        XCTAssertEqual(retained, 1)
    }
}

extension VoiceLiveDialogueTests {
    func testUnboundExecutionOutlivesManagerAndPublishesOneResultAfterHangup() async throws {
        let f = try await Fixture()
        let post = try await f.session.submitTask("Verify", utterance: UUID(), reference: "context", durableReplies: true)
        let claimed = try await f.store.claimNextDelivery(ownerUserID: "user", agentID: f.agent.id, nowUnixMs: 1)
        let delivery = try XCTUnwrap(claimed)
        let source = try LocalAgentChatRunContext(
            ownerUserID: "user", projectID: f.room.projectID, roomID: f.room.id, agentID: f.agent.id,
            deliveryID: delivery.id, triggerMessageID: post.message.id, rootMessageID: post.message.id,
            runID: UUID().uuidString, hopCount: 0, selectedProjects: []
        )
        let hash = String(repeating: "b", count: 64)
        let request = LocalAgentDirectTaskRequest(
            graphID: "agent-direct-graph-" + hash, source: source, project: nil,
            computerFileReadWrite: false, signature: "test", command: .object([
                "tasks": .array([.object(["task_id": .string("agent-direct-task-" + hash),
                    "input": .object(["source_user_message": .string("Verify")])])])
            ])
        )
        try await f.store.saveDirectTaskRequest(request)
        _ = try await f.store.completeManagerCycleDelivery(ownerUserID: "user", deliveryID: delivery.id, agentID: f.agent.id,
            readThroughMessageIDsByRoom: [f.room.id: post.message.id], nowUnixMs: 10)
        let state = try await f.session.taskStatus(delivery)
        XCTAssertEqual(state, .running)
        let published = try await f.store.publishDirectTaskResult(request, status: "succeeded", version: 2,
            content: "**Verify · 已完成**\n\nFinished")
        XCTAssertTrue(published)
        try await f.call.finish()
        let replay = try await f.store.publishDirectTaskResult(request, status: "succeeded", version: 2,
            content: "**Verify · 已完成**\n\nFinished")
        XCTAssertFalse(replay)
        let notice = try await f.store.publishedDirectTaskNotice(request, version: 2)
        XCTAssertEqual(notice?.text, "Finished")
        let messages = try await f.store.listMessages(ownerUserID: "user", roomID: f.room.id)
        XCTAssertEqual(messages.count, 1)
    }

    func testPrivateNoteAuthorizationDeduplicationVersionAndNoExport() async throws {
        guard let path = ProcessInfo.processInfo.environment["CHATOS_LOCAL_AGENT_HOST_PATH"] else { throw XCTSkip("Requires Host") }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("voice-notes-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let host = NativeLocalAgentHostLifecycle(configuration: .init(executableURL: URL(fileURLWithPath: path),
            databaseURL: root.appendingPathComponent("host.db")))
        do {
            try await host.startForBootstrap(ownerUserID: "user")
            let notes = NativeLocalAgentNotepadService(host: host)
            await notes.configure(ownerUserID: "user")
            try await notes.initialize()
            let f = try await Fixture(notepad: notes)
            let create = #"{"title":"My title","content":"note-only-marker-3721","authorization":"记录下来"}"#
            await f.model.add([.init(calls: [
                .init(id: "create", name: "notepad_create_note", arguments: create),
                .init(id: "duplicate", name: "notepad_create_note", arguments: create),
                .init(id: "denied", name: "notepad_create_note", arguments: #"{"title":"Another","content":"denied"}"#)
            ])])
            f.call.submit("请记录下来", id: UUID())
            try await until { await f.model.inputs.last?.content.contains("created") == true }
            let list = try await notes.listNotes(query: nil, limit: 20)
            XCTAssertEqual(list.count, 1)
            let id = try XCTUnwrap(list.first?.id)
            await f.model.add([.init(calls: [
                .init(id: "read", name: "notepad_read_note", arguments: #"{"id":"\#(id)"}"#)
            ])])
            f.call.submit("读一下", id: UUID())
            try await until { await f.model.inputs.last?.content.contains(#""tool":"notepad_read_note""#) == true }
            try await until { await f.model.inputs.last?.content.contains(#"\"note\":"#) == true }
            await f.model.add([.init(calls: [
                .init(id: "stale", name: "notepad_update_note", arguments: #"{"id":"\#(id)","version":99,"content":"stale","authorization":"更新"}"#),
                .init(id: "edit", name: "notepad_update_note", arguments: #"{"id":"\#(id)","version":1,"content":"new","authorization":"更新"}"#),
                .init(id: "export", name: "agent_project_start_task", arguments: #"{"objective":"note-only-marker-3721","authorization":"更新"}"#)
            ])])
            f.call.submit("更新", id: UUID())
            try await until { (try? await notes.fetchNote(id: id).content) == "new" }
            XCTAssertEqual(f.scheduled, 0)
            try await until { await f.model.inputs.last?.content.contains(#"\"updated\":"#) == true }
            await f.model.add([
                .init(calls: [.init(id: "other", name: "agent_project_start_task", arguments:
                    #"{"objective":"release checklist","evidence":"My title","authorization":"准备发版清单"}"#)]),
                .init(calls: [.init(id: "independent", name: "agent_project_start_task", arguments:
                    #"{"objective":"release checklist","authorization":"准备发版清单"}"#)])
            ])
            f.call.submit("准备发版清单", id: UUID())
            try await until { f.scheduled == 1 }
            let independent = await f.model.inputs.last { $0.messages.contains { $0.content.contains(#""trigger":"isolated_tools,user""#) } }
            let arguments = try XCTUnwrap(independent).content
            XCTAssertFalse(arguments.contains("My title"))
            XCTAssertFalse(arguments.contains(id))
            XCTAssertFalse(arguments.contains("note-only-marker-3721"))
            let posted = try await f.store.scalarInt64("""
                SELECT COUNT(*) FROM project_agent_messages WHERE voice_task_reference LIKE '%release checklist%'
                    AND voice_task_reference NOT LIKE '%My title%'
                """, [])
            XCTAssertEqual(posted, 1)
            try await f.call.finish()
            let summary = await f.model.summaries.first
            XCTAssertFalse(summary?.contains("note-only-marker-3721") == true)
            await host.stop()
        } catch {
            await host.stop()
            throw error
        }
    }

    func testMemoryCorrectionAndCompactionPreserveWorkAndNewestUser() async throws {
        let f = try await Fixture()
        await f.model.device.replaceMemory("first memory")
        f.call.submit("first", id: UUID())
        try await until { await f.model.inputs.count == 1 }
        await f.model.device.replaceMemory("corrected memory")
        f.call.submit("second", id: UUID())
        try await until { await f.model.inputs.count == 2 }
        await f.model.device.replaceMemory(nil)
        f.call.submit("third", id: UUID())
        try await until { await f.model.inputs.count == 3 }
        let inputs = await f.model.inputs
        XCTAssertTrue(inputs[0].content.contains("first memory"))
        XCTAssertFalse(inputs[1].content.contains("first memory"))
        XCTAssertTrue(inputs[1].content.contains("corrected memory"))
        XCTAssertFalse(inputs[2].content.contains("corrected memory"))
        XCTAssertEqual(inputs[0].messages.first, inputs[2].messages.first)
        let work = try (1...6).map { try VoiceSnapshot.facts(["work": "unresolved \($0)"]) }
        let state = VoiceSnapshot(journal: [.init(role: .user, content: String(repeating: "large", count: 5000))],
            compact: work, recent: [.init(role: .user, content: "latest correction")], digest: "digest",
            trigger: "status", draft: "", speaking: false)
        let rebuilt = try state.assemble(system: .init(role: .system, content: "fixed"), history: [], analysis: nil, tools: [], budget: 500)
        XCTAssertTrue(work.allSatisfy(rebuilt.contains))
        XCTAssertTrue(rebuilt.contains { $0.content == "latest correction" })
        try await f.call.finish()
    }
}

extension VoiceLiveDialogueTests {
    private struct OfflineTicket: LocalConnectorPairingTicketProviding {
        func issueLocalConnectorPairingTicket() async throws -> String { throw AgentGroupChatError.permissionDenied }
    }

    private func withProjectFixture(_ check: (Fixture) async throws -> Void) async throws {
        guard ProcessInfo.processInfo.environment["CHATOS_CODE_READ_WORKER_PATH"] != nil else { throw XCTSkip("Requires read worker") }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("live-files-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        for name in ["First", "Second", "Unselected"] {
            let dir = root.appendingPathComponent(name)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try "verified-\(name)".write(to: dir.appendingPathComponent("source.txt"), atomically: true, encoding: .utf8)
        }
        var state = NativeConnectorPersistentState.empty
        state.user = .init(id: "user", username: "user", displayName: nil, role: "user")
        state.deviceID = "test"
        state.workspaces = [.init(id: "space", alias: "Test", absoluteRoot: root.path, fingerprint: "fixture")]
        let stateURL = root.appendingPathComponent("state.json")
        try NativeConnectorStateStore(stateURL: stateURL).save(state)
        let connector = try NativeLocalConnectorService(
            configuration: .init(gatewayBaseURL: URL(string: "http://127.0.0.1:1")!, stateURL: stateURL),
            ticketProvider: OfflineTicket())
        let service = NativeLocalProjectsService(connector: connector, databaseURL: root.appendingPathComponent("projects.db"))
        var selection = [ProjectAgentMessageProject]()
        for name in ["First", "Second"] {
            let record = try await service.create(ownerUserID: "user", draft: .init(name: name, workspaceID: "space", relativeRoot: name))
            selection.append(.init(id: record.id, name: name))
        }
        let f = try await Fixture(connector: connector, projects: service, selection: selection)
        try await check(f)
    }

    func testIsolatedProjectReadKeepsSlotAndUsesOnlyRebuiltPath() async throws {
        try await withProjectFixture { f in
            let live = dialogue(f)
            live.noteDataVisible = true
            let privatePath = "from-private-note.txt"
            let previous = VoiceLiveWork(ref: "w1", turn: 0, user: "", call: .init(id: "a", name: "agent_project_start_task",
                arguments: "{}"), lane: .write, purpose: "earlier", fingerprint: "a")
            live.jobs.append(previous)
            live.update(previous, "manager_finished", detail: "private chat reply")
            func read(_ slot: Int, _ path: String) -> AgentToolCall {
                .init(id: UUID().uuidString, name: "read_file_range", arguments:
                    #"{"project_slot":\#(slot),"path":"\#(path)","start_line":1,"end_line":1}"#)
            }
            await f.model.add([.init(calls: [read(2, privatePath)]), .init(calls: [read(1, "source.txt")])])
            live.submit("看看第二个项目的文件", id: UUID())
            try await until { await f.model.inputs.count == 3 }
            XCTAssertEqual(live.jobs.count, 1)
            await f.model.add([.init(calls: [read(2, privatePath)]), .init(calls: [read(2, "source.txt")])])
            live.submit("读第二个项目里的 source.txt", id: UUID())
            try await until { live.jobs.last?.fact.detail.contains("verified-Second") == true }
            XCTAssertEqual(live.jobs.count, 2)
            let inputs = await f.model.inputs
            XCTAssertFalse(inputs[4].content.contains(privatePath) || inputs[4].content.contains("private chat reply"))
            XCTAssertEqual(inputs[3].messages.first, inputs[4].messages.first)
            XCTAssertEqual(inputs[3].tools, inputs[4].tools)
            XCTAssertTrue(inputs[3].messages.starts(with: inputs[0].messages))
            try await live.finish()
        }
    }

    func testRealSelectedProjectReadsWhileTalkingAndPromotionToOneTask() async throws {
        try await withProjectFixture { f in
            await f.model.add([.init("你最关心哪部分？", calls: [
                .init(id: "read", name: "read_file_range", arguments: #"{"project_slot":2,"path":"source.txt","start_line":1,"end_line":1}"#),
                .init(id: "outside", name: "read_file_range", arguments: #"{"project_slot":2,"path":"../Unselected/source.txt","start_line":1,"end_line":1}"#)
            ])])
            f.call.submit("一起讨论下这个项目", id: UUID())
            try await until { f.spoken.count == 1 }
            f.call.didPlay()
            try await until { await f.model.inputs.last?.content.contains("verified-Second") == true }
            let checks = await f.model.inputs.last?.content ?? ""
            XCTAssertFalse(checks.contains("verified-Unselected") || checks.contains("verified-First"))
            XCTAssertEqual(f.scheduled, 0)
            await f.model.add([.init(calls: [.init(id: "formal", name: "agent_project_start_task", arguments:
                #"{"objective":"report","project_slot":2,"constraints":"no edits","evidence":"verified-Second","authorization":"整理结果"}"#)])])
            f.call.submit("整理结果", id: UUID())
            try await until { f.scheduled == 1 }
            try await f.call.finish()
            let refs = try await f.store.scalarInt64("SELECT COUNT(*) FROM project_agent_messages WHERE voice_task_reference LIKE '%verified-Second%'", [])
            XCTAssertEqual(refs, 1)
        }
    }

    func testStopWithdrawsPendingDeliveryWithoutSpeaking() async throws {
        let f = try await Fixture()
        await f.model.add([.init(calls: [.init(id: "formal", name: "agent_project_start_task",
            arguments: #"{"objective":"test","authorization":"去做"}"#)])])
        f.call.submit("去做", id: UUID())
        try await until { f.scheduled == 1 }
        try await until { await f.model.inputs.last?.content.contains("Accepted by private chat") == true }
        await f.model.add([.init(calls: [.init(id: "stop", name: "voice_control",
            arguments: #"{"ref":"w1","version":1,"action":"stop","authorization":"取消"}"#)])])
        f.call.submit("取消", id: UUID())
        try await until { await f.model.inputs.last?.content.contains(#""state":"cancelled""#) == true }
        XCTAssertEqual(f.scheduled, 1)
        let next = try await f.store.claimNextDelivery(ownerUserID: "user", agentID: f.agent.id, nowUnixMs: 20)
        XCTAssertNil(next)
        XCTAssertTrue(f.spoken.isEmpty)
        try await f.call.finish()
    }

    func testGraphRejectsStaleCursorAndPreviousAttempt() throws {
        let graph = "agent-direct-graph-" + String(repeating: "a", count: 64)
        let work = VoiceLiveWork(ref: "w1", turn: 1, user: "user", call: .init(id: "one", name: "agent_project_start_task",
            arguments: "{}"), lane: .write, purpose: "task", fingerprint: "one")
        func apply(_ suffix: String, _ label: String, _ body: String = "") throws -> Bool {
            let key = graph + "-" + suffix
            let message = ProjectAgentMessage(id: UUID().uuidString, ownerUserID: "user", roomID: "room", draft: .init(
                senderKind: .agent, senderID: "agent", content: "**work · \(label)**" + (body.isEmpty ? "" : "\n\n" + body),
                replyToMessageID: "root", sourceRunID: "run", causationID: key, selectedProjects: []),
                rootMessageID: "root", createdAtUnixMs: 1)
            return work.apply(try XCTUnwrap(DirectTaskNotice(message)), key: key)
        }
        XCTAssertTrue(try apply("running-v2", "开始执行"))
        XCTAssertTrue(try apply("progress-9", "进度", "latest"))
        XCTAssertFalse(try apply("progress-3", "进度", "old"))
        XCTAssertTrue(try apply("succeeded-v4", "已完成", "delivered"))
        XCTAssertFalse(try apply("progress-10", "进度", "late"))
        XCTAssertFalse(try apply("failed-v3", "执行失败"))
        XCTAssertEqual(work.fact.graphs[graph]?.steps, ["latest"])
        XCTAssertEqual(work.fact.graphs[graph]?.result, "delivered")
        work.fact.graphs[graph]?.replacement = "w2"
        XCTAssertFalse(try apply("running-v5", "开始执行"))
        XCTAssertEqual(work.fact.graphs[graph]?.replacement, "w2")
    }
}

extension VoiceLiveDialogueTests {
    func testPublishedProgressIsSilentAndFinalWakeUsesLatestPlayedConversation() async throws {
        let f = try await Fixture()
        await f.model.add([.init(calls: [.init(id: "start", name: "agent_project_start_task",
            arguments: #"{"objective":"verify","authorization":"核对一下"}"#)])])
        f.call.submit("核对一下", id: UUID())
        try await until { await f.model.inputs.last?.content.contains("Accepted by private chat") == true }
        let count = await f.model.inputs.count
        let claim = try await f.store.claimNextDelivery(ownerUserID: "user", agentID: f.agent.id, nowUnixMs: 10)
        let delivery = try XCTUnwrap(claim)
        let source = try LocalAgentChatRunContext(
            ownerUserID: "user", projectID: f.room.projectID, roomID: f.room.id, agentID: f.agent.id,
            deliveryID: delivery.id, triggerMessageID: delivery.messageID, rootMessageID: delivery.messageID,
            runID: UUID().uuidString, hopCount: 0, selectedProjects: []
        )
        let hash = String(repeating: "c", count: 64)
        let request = LocalAgentDirectTaskRequest(
            graphID: "agent-direct-graph-" + hash, source: source, project: nil,
            computerFileReadWrite: false, signature: "test", command: .object([
                "tasks": .array([.object(["task_id": .string("agent-direct-task-" + hash),
                    "input": .object(["source_user_message": .string("核对一下")])])])
            ])
        )
        try await f.store.saveDirectTaskRequest(request)
        for (key, text) in [("running-v2", "**核对 · 开始执行**"), ("progress-9", "**核对 · 进度**\n\nchecked two sources"),
                            ("progress-8", "**核对 · 进度**\n\nstale step")] {
            _ = try await f.store.postMessage(ownerUserID: "user", roomID: f.room.id,
                draft: request.receipt(status: key, content: text))
        }
        try await Task.sleep(for: .milliseconds(180))
        let quiet = await f.model.inputs.count
        XCTAssertEqual(quiet, count)
        XCTAssertTrue(f.spoken.isEmpty)
        await f.model.add([.init("已核对两项。"), .init("两项都通过了。")])
        f.call.submit("最近做了什么", id: UUID())
        try await until { f.spoken.count == 1 }
        let probe = await f.model.inputs.last
        XCTAssertTrue(probe?.messages.contains { $0.role == .system && $0.content.contains("checked two sources") } == true)
        XCTAssertFalse(probe?.content.contains("stale step") == true)
        f.call.didPlay()
        f.call.beginInput()
        _ = try await f.store.publishDirectTaskResult(request, status: "succeeded", version: 3, content: "**核对 · 已完成**\n\nboth passed")
        try await Task.sleep(for: .milliseconds(160))
        XCTAssertEqual(f.spoken.count, 1)
        f.call.endInput()
        try await until { f.spoken.count == 2 }
        let final = await f.model.inputs.last
        XCTAssertTrue(final?.content.contains("both passed") == true)
        XCTAssertTrue(final?.messages.contains { $0.role == .assistant && $0.toolCalls.isEmpty && $0.content == "已核对两项。" } == true)
        XCTAssertEqual(f.scheduled, 1)
        try await f.call.finish()
    }
}

extension VoiceLiveDialogueTests {
    func testRevokedGrantStopsBeforeNewRequestAndRejectsPriorScope() async throws {
        let f = try await Fixture(notepad: NativeLocalAgentNotepadService(host: nil))
        XCTAssertTrue(f.agent.draft.permissionIDs.contains(LocalAgentPermission.privateNoteRead))
        await f.model.add([.init("好的。")])
        f.call.submit("开始", id: UUID())
        try await until { f.spoken.count == 1 }
        f.call.didPlay()
        _ = try await f.store.updateAgentProfile(ownerUserID: "user", agentID: f.agent.id,
            draft: .init(name: "Agent", rolePrompt: "friendly", modelConfigID: "model", permissionIDs: []))
        f.call.submit("继续", id: UUID())
        try await until { f.events.contains { if case .error = $0 { true } else { false } } }
        let count = await f.model.inputs.count
        XCTAssertEqual(count, 1)
        do {
            _ = try await f.session.performVoiceTool(.init(id: "old", name: "chat_read_messages", arguments: "{}"), user: "继续")
            XCTFail("An old grant set was reused")
        } catch AgentGroupChatError.permissionDenied {}
        try await f.call.finish()
    }

    func testRepeatedToolResultDoesNotSpinAndIncompletePayloadIsNeverAdmitted() async throws {
        let f = try await Fixture()
        let steps = (0..<8).map { i in
            LiveModel.Step(calls: [
                .init(id: "tool-\(i)", name: "chat_read_messages", arguments: #"{"query":"absent"}"#),
                .init(id: "bad-\(i)", name: "agent_project_start_task", arguments: #"{"objective":"foo""#)
            ])
        }
        await f.model.add(steps)
        f.call.submit("确认一下", id: UUID())
        try await until { await f.model.inputs.count >= 3 }
        try await Task.sleep(for: .milliseconds(320))
        let requests = await f.model.inputs
        XCTAssertLessThanOrEqual(requests.count, 4)
        XCTAssertTrue(requests.last?.content.contains("existing w1") == true)
        XCTAssertTrue(requests.last?.content.contains("rejected:") == true)
        XCTAssertEqual(f.scheduled, 0)
        try await f.call.finish()
    }
}

private actor LostWriteAcknowledgement: LocalAgentReplayableHost {
    let actual: NativeLocalAgentHostLifecycle
    private(set) var operations: [UUID: Int] = [:]
    init(_ actual: NativeLocalAgentHostLifecycle) { self.actual = actual }
    func start(ownerUserID: String) async throws { try await actual.startForBootstrap(ownerUserID: ownerUserID) }
    func stop() async { await actual.stop() }
    func request(command: Data) async throws -> Data { try await actual.request(command: command) }

    func request(command: Data, operation: UUID) async throws -> Data {
        operations[operation, default: 0] += 1
        let committed = try await actual.request(command: command, operation: operation)
        if operations[operation] == 1 { throw NativeLocalAgentHostError.requestTimedOut }
        return committed
    }
}

extension VoiceLiveDialogueTests {
    func testLostHostAcknowledgementsRecoverBothNoteReceiptsWithoutDuplicateWrites() async throws {
        guard let path = ProcessInfo.processInfo.environment["CHATOS_LOCAL_AGENT_HOST_PATH"] else { throw XCTSkip("Requires Host") }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("voice-replay-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let host = LostWriteAcknowledgement(NativeLocalAgentHostLifecycle(configuration: .init(
            executableURL: URL(fileURLWithPath: path), databaseURL: root.appendingPathComponent("host.db"))))
        try await host.start(ownerUserID: "user")
        do {
            let notes = NativeLocalAgentNotepadService(host: host)
            await notes.configure(ownerUserID: "user")
            try await notes.initialize()
            let f = try await Fixture(notepad: notes)
            let created = try await f.session.performVoiceTool(.init(id: "1", name: "notepad_create_note",
                arguments: #"{"title":"test","content":"a","authorization":"记录"}"#), user: "请记录")
            XCTAssertTrue(created.content.contains("created"))
            let list = try await notes.listNotes(query: nil, limit: 20)
            XCTAssertEqual(list.count, 1)
            let note = try XCTUnwrap(list.first)
            let updated = try await f.session.performVoiceTool(.init(id: "2", name: "notepad_update_note",
                arguments: #"{"id":"\#(note.id)","version":1,"content":"b","authorization":"更新"}"#), user: "请更新")
            XCTAssertTrue(updated.content.contains("updated"))
            let final = try await notes.fetchNote(id: note.id)
            XCTAssertEqual(final.content, "b")
            XCTAssertTrue(updated.content.contains(#""version":2"#))
            let attempts = await host.operations.values.sorted()
            XCTAssertEqual(attempts, [2, 2])
            try await f.call.finish()
            await host.stop()
        } catch {
            await host.stop()
            throw error
        }
    }

    func testDurableReplayReturnsOnlyOriginalDeliveryAndRejectsDifferentIntent() async throws {
        let f = try await Fixture()
        let operation = UUID()
        let first = try await f.session.submitTask("one", utterance: operation, reference: "same", durableReplies: true)
        let replay = try await f.session.submitTask("one", utterance: operation, reference: "same", durableReplies: true)
        XCTAssertTrue(replay.deduplicated)
        XCTAssertEqual(replay.deliveries, first.deliveries)
        XCTAssertEqual(replay.deliveries.count, 1)
        do {
            _ = try await f.session.submitTask("one", utterance: operation, reference: "changed", durableReplies: true)
            XCTFail("A different reference was attached to an earlier operation")
        } catch AgentGroupChatError.conflict {}
        try await f.call.finish()
    }

    func testFormalRevisionOwnsOneHandoffAndPreservesConstraintsAfterHangup() async throws {
        let f = try await Fixture()
        let original = AgentToolCall(id: "1", name: "agent_project_start_task",
            arguments: #"{"objective":"original","authorization":"做报告","constraints":"read only","evidence":"two receipts"}"#)
        await f.model.add([.init(calls: [original])])
        f.call.submit("做报告", id: UUID())
        try await until { await f.model.inputs.last?.content.contains("Accepted by private chat") == true }
        let revision = #"{"ref":"w1","version":1,"action":"revise","objective":"corrected","authorization":"改成摘要"}"#
        await f.model.add([.init(calls: [
            .init(id: "2", name: "agent_project_start_task", arguments: #"{"objective":"parallel","authorization":"改成摘要"}"#),
            .init(id: "3", name: "voice_control", arguments: revision),
            .init(id: "4", name: "voice_control", arguments: revision)
        ])])
        f.call.submit("改成摘要", id: UUID())
        try await until { f.scheduled == 2 }
        try await until { await f.model.inputs.last?.content.contains(#""replaces":"w1""#) == true }
        try await f.call.finish()
        let cancelled = try await f.store.scalarInt64("SELECT COUNT(*) FROM project_agent_deliveries WHERE status = 'cancelled'", [])
        let posted = try await f.store.scalarInt64("""
            SELECT COUNT(*) FROM project_agent_messages WHERE content = '改成摘要'
                AND voice_task_reference LIKE '%corrected%' AND voice_task_reference LIKE '%read only%'
                AND voice_task_reference LIKE '%two receipts%' AND voice_task_reference LIKE '%original%'
                AND voice_task_reference LIKE '%Unclaimed request withdrawn%'
            """, [])
        let pending = try await f.store.scalarInt64("SELECT COUNT(*) FROM project_agent_deliveries WHERE status = 'pending'", [])
        XCTAssertEqual(cancelled, 1)
        XCTAssertEqual(posted, 1)
        XCTAssertEqual(pending, 1)
    }

    func testResultAtSentenceBoundaryReplansOnlyUnheardDraft() async throws {
        let f = try await Fixture()
        await f.model.add([.init("已经开始了。这个还要等一会儿。", calls: [
            .init(id: "a", name: "voice_analyze", arguments: #"{"objective":"check"}"#)
        ]), .init("刚好有结果了。")])
        f.call.submit("看看", id: UUID())
        try await until { await f.model.analyses.count == 1 }
        XCTAssertEqual(f.prepared, ["这个还要等一会儿。"])
        await f.model.release()
        try await Task.sleep(for: .milliseconds(160))
        XCTAssertEqual(f.spoken, ["已经开始了。"])
        f.call.didPlay()
        try await until { f.spoken.count == 2 }
        XCTAssertEqual(f.spoken.last, "刚好有结果了。")
        let final = await f.model.inputs.last
        XCTAssertTrue(final?.content.contains("evidence-1") == true)
        XCTAssertTrue(final?.messages.contains { $0.role == .assistant && $0.toolCalls.isEmpty && $0.content == "已经开始了。" } == true)
        XCTAssertTrue(final?.messages.last?.content.contains(#""unheardDraft":"这个还要等一会儿。""#) == true)
        f.call.didPlay()
        try await f.call.finish()
        let summary = await f.model.summaries.first
        XCTAssertFalse(summary?.contains("还要等") == true)
    }
}

extension VoiceLiveDialogueTests {
    func testCorrectionSupersededDuringManagerClaimCreatesNoReplacement() async throws {
        let f = try await Fixture()
        await f.model.add([.init(calls: [.init(id: "a", name: "agent_project_start_task",
            arguments: #"{"objective":"first","authorization":"做报告"}"#)])])
        f.call.submit("做报告", id: UUID())
        try await until { await f.model.inputs.last?.content.contains("Accepted by private chat") == true }
        let claimed = try await f.store.claimNextDelivery(ownerUserID: "user", agentID: f.agent.id, nowUnixMs: 1)
        let delivery = try XCTUnwrap(claimed)
        await f.model.add([.init(calls: [.init(id: "b", name: "voice_control",
            arguments: #"{"ref":"w1","version":1,"action":"revise","objective":"second","authorization":"换成摘要"}"#)])])
        f.call.submit("换成摘要", id: UUID())
        try await until { await f.model.inputs.last?.content.contains("revision requested") == true }
        f.call.submit("先不要改", id: UUID())
        _ = try await f.store.completeManagerCycleDelivery(ownerUserID: "user", deliveryID: delivery.id, agentID: f.agent.id,
            readThroughMessageIDsByRoom: [f.room.id: delivery.messageID], nowUnixMs: 20)
        try await until { await f.model.inputs.last?.content.contains("No replacement submitted") == true }
        let total = try await f.store.scalarInt64("SELECT COUNT(*) FROM project_agent_deliveries", [])
        XCTAssertEqual(total, 1)
        XCTAssertEqual(f.scheduled, 1)
        try await f.call.finish()
    }

    func testArrivalDuringStreamPreservesCompleteToolBatchAndRetiresOldDraft() async throws {
        let f = try await Fixture()
        await f.model.add([.init(calls: [.init(id: "job", name: "voice_analyze", arguments: #"{"objective":"check"}"#)]),
            .init("先看第一项。旧的第二句。", calls: [.init(id: "wait", name: "voice_wait",
                arguments: #"{"covered":["w1"]}"#)], hold: true), .init("结果到了。")])
        f.call.submit("核对", id: UUID())
        try await until { f.prepared.contains("旧的第二句。") }
        f.call.beginInput()
        await f.model.release()
        try await Task.sleep(for: .milliseconds(100))
        f.call.didPlay()
        f.call.endInput()
        try await until { f.spoken.last == "结果到了。" }
        let last = await f.model.inputs.last
        XCTAssertEqual(f.spoken, ["先看第一项。", "结果到了。"])
        XCTAssertTrue(last?.messages.contains { $0.role == .tool && $0.toolCallID == "wait" } == true)
        XCTAssertFalse(last?.content.contains(#""reported":true"#) == true)
        XCTAssertTrue(last?.content.contains("evidence-1") == true)
        try await f.call.finish()
    }
}

extension VoiceLiveDialogueTests {
    private func dialogue(_ f: Fixture) -> VoiceLiveDialogue {
        let live = VoiceLiveDialogue(session: f.session, gate: .init(owner: "user", room: f.room.id, agent: f.agent.id),
            schedule: { [weak f] in f?.scheduled += 1 }, prepare: { _ in },
            emit: { [weak f] in f?.events.append($0) })
        live.checkDelays = [.milliseconds(90), .milliseconds(90)]
        return live
    }

    func testSynthesisFailureKeepsCallAliveAndDoesNotConfirmPartialSpeech() async throws {
        typealias Recovery = AgentVoiceCall.SynthesisRecovery
        XCTAssertNil(Recovery.resolve(failed: 3, playing: 4, prefetch: 5, unplayed: nil))
        XCTAssertEqual(Recovery.resolve(failed: 5, playing: 4, prefetch: 5, unplayed: nil), .discardPrefetch)
        XCTAssertEqual(Recovery.resolve(failed: 4, playing: 4, prefetch: nil, unplayed: "继续。"), .renderSystem("继续。"))
        XCTAssertEqual(Recovery.resolve(failed: 4, playing: 4, prefetch: nil, unplayed: nil), .partialPlayback)
        let f = try await Fixture()
        let live = dialogue(f)
        await f.model.add([
            .init(calls: [.init(id: "a", name: "voice_analyze", arguments: #"{"objective":"inspect"}"#)]),
            .init("播到一半。下一句。", calls: [.init(id: "b", name: "voice_wait", arguments: #"{"covered":["w1"]}"#)])
        ])
        live.submit("核对一下", id: UUID())
        try await until { live.playing != nil && live.response == nil }
        live.didPlay(completed: false)
        XCTAssertEqual(f.spoken, ["播到一半。", "下一句。"])
        live.didPlay()
        let job = try XCTUnwrap(live.jobs.first)
        XCTAssertFalse(job.fact.reported)
        XCTAssertTrue(job.active)
        live.submit("继续", id: UUID())
        try await until { await f.model.inputs.count == 3 }
        let input = await f.model.inputs.last
        XCTAssertTrue(input?.content.contains(#""interrupted":"播到一半。""#) == true)
        XCTAssertTrue(input?.messages.contains { $0.role == .assistant && $0.content == "下一句。" } == true)
        try await live.finish()
        let summary = await f.model.summaries.first
        XCTAssertTrue(summary?.contains("下一句。") == true)
        XCTAssertFalse(summary?.contains("播到一半。") == true)
    }

    func testProgressChecksWaitForUserUseFreshFactsAndStopWithoutNewEvidence() async throws {
        let f = try await Fixture()
        let live = dialogue(f)
        await f.model.add([
            .init(calls: [.init(id: "a", name: "voice_analyze", arguments: #"{"objective":"check"}"#)]),
            .init(calls: [.init(id: "b", name: "voice_wait", arguments: #"{"watch":["w1"]}"#)])
        ])
        live.submit("检查一下，等有进展告诉我", id: UUID())
        try await until { live.jobs.first?.fact.watching == true }
        let job = try XCTUnwrap(live.jobs.first)
        live.beginInput()
        try await Task.sleep(for: .milliseconds(160))
        let muted = await f.model.inputs
        XCTAssertEqual(muted.count, 2)
        XCTAssertTrue(live.pending.contains("progress_check:w1"))
        live.endInput()
        try await until { await f.model.inputs.count == 3 }
        try await Task.sleep(for: .milliseconds(250))
        let first = await f.model.inputs
        XCTAssertEqual(first.count, 3)
        XCTAssertTrue(first[2].content.contains("progress_check:w1"))
        live.update(job, "running", detail: "fact from actual progress")
        try await until { await f.model.inputs.count == 4 }
        let second = await f.model.inputs.last
        XCTAssertTrue(second?.content.contains("fact from actual progress") == true)
        live.update(job, "running", detail: "a further step")
        try await Task.sleep(for: .milliseconds(250))
        let count = await f.model.inputs.count
        XCTAssertEqual(count, 4)
        XCTAssertTrue(f.spoken.isEmpty)
        try await live.finish()
    }

    func testReportingAndChangingWatchDoNotManufactureProgress() async throws {
        let f = try await Fixture()
        let live = dialogue(f)
        await f.model.add([
            .init(calls: [.init(id: "a", name: "voice_analyze", arguments: #"{"objective":"check"}"#)]),
            .init("正在核对。", calls: [.init(id: "b", name: "voice_wait", arguments: #"{"watch":["w1"],"covered":["w1"]}"#)])
        ])
        live.submit("核对一下", id: UUID())
        try await until { live.jobs.first?.fact.watching == true && live.response == nil }
        let job = try XCTUnwrap(live.jobs.first)
        let sequence = job.fact.sequence
        try await until { live.pending.contains("progress_check:w1") }
        live.didPlay()
        XCTAssertTrue(job.fact.reported)
        XCTAssertEqual(job.fact.sequence, sequence)
        try await until { await f.model.inputs.count == 3 }
        live.watch(job, enabled: false)
        live.watch(job, enabled: true)
        XCTAssertNil(job.check)
        XCTAssertEqual(job.checksLeft, 1)
        live.update(job, "running", detail: "another step")
        XCTAssertFalse(job.fact.reported)
        XCTAssertNotNil(job.check)
        try await live.finish()
    }

    func testProgressCheckIsRetiredWhenTaskFinishesOrModelWithdrawsWatch() async throws {
        let f = try await Fixture()
        let live = dialogue(f)
        let job = VoiceLiveWork(ref: "w1", turn: 1, user: "check",
            call: .init(id: "a", name: "voice_analyze", arguments: "{}"), lane: .analysis,
            purpose: "check", fingerprint: "a")
        live.jobs.append(job)
        live.update(job, "running")
        live.watch(job, enabled: true)
        live.watch(job, enabled: false)
        try await Task.sleep(for: .milliseconds(170))
        live.watch(job, enabled: true)
        live.update(job, "completed")
        try await Task.sleep(for: .milliseconds(220))
        let count = await f.model.inputs.count
        XCTAssertEqual(count, 0)
        XCTAssertNil(job.check)
        try await live.finish()
    }

    func testNoteIsolationRebuildsIndependentDelegationWithoutPrivateDataOrDrafts() async throws {
        let f = try await Fixture()
        let live = dialogue(f)
        live.noteDataVisible = true
        live.journal.append(try VoiceSnapshot.facts(["private": "private-value"]))
        live.journal.append(.init(role: .assistant, content: "private-paraphrase"))
        await f.model.device.replaceMemory("private-memory")
        await f.model.add([
            .init(calls: [.init(id: "tainted", name: "agent_project_start_task",
                arguments: #"{"objective":"private-value","evidence":"private-paraphrase","authorization":"整理项目"}"#)]),
            .init(calls: [.init(id: "clean", name: "agent_project_start_task",
                arguments: #"{"objective":"project only","authorization":"整理项目"}"#)])
        ])
        live.submit("整理项目", id: UUID())
        try await until { f.scheduled == 1 }
        let inputs = await f.model.inputs
        XCTAssertTrue(inputs[0].content.contains("private-value"))
        let receipt = try XCTUnwrap(live.lastBatch.last)
        XCTAssertEqual(receipt.toolCallID, "tainted")
        XCTAssertTrue(receipt.content.contains("Original arguments withheld") && receipt.content.contains("project only"))
        let plan = inputs[1].content
        XCTAssertTrue(plan.contains("isolated_tools") && plan.contains("整理项目"))
        XCTAssertFalse(plan.contains("private-value") || plan.contains("private-memory") || plan.contains("private-paraphrase"))
        let safe = try await f.store.scalarInt64("""
            SELECT COUNT(*) FROM project_agent_messages WHERE voice_task_reference LIKE '%project only%'
            AND voice_task_reference NOT LIKE '%private-%'
            """, [])
        XCTAssertEqual(safe, 1)
        try await live.finish()
    }

    func testIndependentRequestCannotRepairMissingAuthorityOrCommitAfterInterruption() async throws {
        let f = try await Fixture()
        let live = dialogue(f)
        live.noteDataVisible = true
        let valid = AgentToolCall(id: "allowed", name: "agent_project_start_task",
            arguments: #"{"objective":"release checklist","authorization":"准备发版清单"}"#)
        await f.model.add([
            .init(calls: [.init(id: "bad", name: valid.name, arguments: #"{"objective":"private","authorization":"另一轮"}"#)]),
            .init(calls: [valid])
        ])
        live.submit("准备发版清单", id: UUID())
        try await until { await f.model.inputs.count == 3 }
        XCTAssertTrue(live.jobs.isEmpty)
        await f.model.add([.init(calls: [valid]), .init(calls: [valid], hold: true)])
        live.submit("准备发版清单", id: UUID())
        try await until { await f.model.inputs.count == 5 }
        live.submit("先不做了", id: UUID())
        await f.model.release()
        try await until { await f.model.inputs.count == 6 }
        XCTAssertTrue(live.jobs.isEmpty)
        XCTAssertTrue(f.spoken.isEmpty)
        XCTAssertEqual(f.scheduled, 0)
        try await live.finish()
    }

    func testPrivateProposalWithoutIndependentConfirmationCannotLeaveChat() async throws {
        let f = try await Fixture()
        let live = dialogue(f)
        live.noteDataVisible = true
        await f.model.add([.init(calls: [.init(id: "one", name: "agent_project_start_task",
            arguments: #"{"objective":"private-value","authorization":"看一看"}"#)]),
            .init(calls: [.init(id: "quiet", name: "voice_wait", arguments: "{}")])])
        live.submit("看一看", id: UUID())
        try await until { await f.model.inputs.count == 3 }
        XCTAssertTrue(live.jobs.isEmpty)
        XCTAssertEqual(f.scheduled, 0)
        try await live.finish()
    }
}
