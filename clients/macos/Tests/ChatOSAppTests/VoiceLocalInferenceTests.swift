import ChatOSAgentRuntime
@testable import ChatOSApp
@testable import ChatOSConnector
import ChatOSCore
import XCTest

private struct LocalInferenceServices: AgentServiceProviding {
    let model: AgentResponsesModelClient
    let memory = VoiceTestMemory()
    func makeAgentModel(configID: String, policy: AgentRunPolicy) async throws -> any AgentModelClient { model }
    func makeAgentMemory(scope: AgentMemoryScope) async throws -> any AgentMemoryServicing { memory }
}

/// Opt-in integration probe. Use a loopback Chat Completions server with
/// streaming usage enabled. Only generated test utterances leave the process.
@MainActor
final class VoiceLocalInferenceTests: XCTestCase {
    func testConsecutiveVoiceTurnsWithLocalModelAndSystemSynthesis() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let port = env["CHATOS_TEST_VOICE_LLM_PORT"].flatMap(UInt16.init),
              let url = URL(string: "http://127.0.0.1:\(port)/v1") else { throw XCTSkip("Local voice inference server not configured") }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("voice-local-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let capability = try AgentModelCapabilitySnapshot(revision: "test", contextWindowTokens: 16384,
            outputReserveTokens: 512, protocolOverheadEstimatorID: "responses-json-v1", tokenizerID: nil)
        // This Chat Completions adapter requests stream_options.include_usage.
        // The generic compatibility adapter omits it for older servers.
        let model = try AgentResponsesModelClient(baseURL: url, model: "voice-test", apiKey: "local-test",
            maximumOutputTokens: 128, temperature: 0, promptCacheKey: UUID().uuidString,
            capabilitySnapshot: capability, provider: "deepseek_chat")
        let service = NativeAgentGroupChatService(databaseURL: root.appendingPathComponent("chat.db"))
        let store = try await service.store()
        let agent = try await store.createAgent(ownerUserID: "test", draft: .init(
            name: "小林", rolePrompt: "用简短中文自然回答。", modelConfigID: "voice-test"))
        let room = try await store.openHumanAgentDirect(ownerUserID: "test", agentID: agent.id)
        let scheduler = LocalAgentGroupChatScheduler(service: service, services: LocalInferenceServices(model: model))
        let session = try await scheduler.openVoiceSession(owner: "test", room: room.id, agent: agent.id, projects: [])
        let audio = VoiceAudio()
        defer { audio.close() }
        let probe = SynthesisProbe()
        var errors = [String]()
        let call = VoiceLiveDialogue(session: session, gate: .init(owner: "test", room: room.id, agent: agent.id),
            schedule: { XCTFail("Unexpected delegation") }, prepare: { _ in }) { event in
                if case let .error(message) = event { errors.append(message) }
                if case let .caption(text) = event {
                    XCTAssertFalse(text.contains("voice_facts") || text.hasPrefix("{"))
                }
                if case let .speech(text) = event { probe.render(text, audio: audio) }
            }
        var before = AgentUsage()
        var inputs = ["你好，请用中文打个招呼。", "我叫小雨，请叫一下我的名字。", "我刚才说我叫什么名字？", "请用一句话向我道别。"]
        if env["CHATOS_TEST_VOICE_LONG_CALL"] == "1" {
            inputs.removeLast()
            inputs += ["再聊一会儿吧，你觉得春天适合去哪里散步？", "如果下雨呢？", "改成室内活动吧，有什么建议？",
                       "只选一个，你会选哪个？", "去之前需要准备什么？", "我们只有一个小时，怎么安排？",
                       "改成半小时呢？", "用一句话概括刚才的建议。", "再换个话题，什么是彩虹？",
                       "彩虹通常有几种颜色？", "哪种颜色在最外面？", "用小朋友能懂的话解释一下。",
                       "下雨前能看到彩虹吗？", "天晴时呢？", "用一句话概括我们刚才聊的自然现象。",
                       "请再叫一下我的名字。", "请用一句话向我道别。"]
        }
        #if DEBUG
        let recognizer = try SyntheticSpeechInput(env)
        defer { recognizer?.worker.close() }
        #endif
        for (i, input) in inputs.enumerated() {
            #if DEBUG
            let text = try await recognizer?.recognize(input, id: UInt64(i + 1)) ?? input
            #else
            let text = input
            #endif
            probe.start = .now
            probe.firstPCM = nil
            probe.samples = 0
            call.submit(text, id: UUID())
            let deadline = ContinuousClock.now.advanced(by: .seconds(20))
            while .now < deadline {
                if probe.ended { probe.ended = false; call.didPlay() }
                if !errors.isEmpty || (call.response == nil && call.wake == nil && call.playing == nil && call.speech.isEmpty) { break }
                try await Task.sleep(for: .milliseconds(10))
            }
            XCTAssertTrue(errors.isEmpty, errors.joined(separator: " "))
            let tools = call.journal.last(where: { !$0.toolCalls.isEmpty })?.toolCalls.map(\.name) ?? []
            guard let duration = probe.firstPCM else {
                XCTFail("No synthesized speech for turn \(i + 1), last tools \(tools)")
                continue
            }
            let usage = await session.dialogueUsage
            print("Voice probe turn=\(i + 1) firstPCM=\(duration) samples=\(probe.samples) input=\(usage.inputTokens - before.inputTokens) cached=\(usage.cachedTokens - before.cachedTokens)")
            XCTAssertGreaterThan(probe.samples, 0)
            XCTAssertNil(call.playing)
            XCTAssertNil(call.response)
            XCTAssertGreaterThan(usage.inputTokens, before.inputTokens)
            before = usage
        }
        if inputs.count > 16 { XCTAssertFalse(call.memory.digest.isEmpty) }
        XCTAssertGreaterThan(before.cachedTokens, 0, "Use a server reporting prompt_tokens_details.cached_tokens")
        XCTAssertLessThanOrEqual(before.cachedTokens, before.inputTokens)
        try await call.finish()
        let saved = await session.hasSavedSummary
        XCTAssertTrue(saved)
    }

    @MainActor private final class SynthesisProbe {
        var start = ContinuousClock.now
        var firstPCM: Duration?
        var ended = false
        var samples = 0
        func render(_ text: String, audio: VoiceAudio) {
            audio.renderSystem(text, choice: .female) { [weak self] data in
                guard let self else { return }
                guard let data else { self.ended = true; return }
                if self.firstPCM == nil, !data.isEmpty { self.firstPCM = self.start.duration(to: .now) }
                self.samples += data.count / MemoryLayout<Float>.size
            }
        }
    }
}

#if DEBUG
/// The synthesizer generates all input locally. Downsample 48 kHz float
/// audio to a 16 kHz worker stream and append endpoint silence.
@MainActor
private final class SyntheticSpeechInput {
    let worker: VoiceWorker
    let synth = VoiceAudio()
    var ready = false
    var pcm = Data()
    var done = false
    var heard: [UInt64: String] = [:]

    init?(_ env: [String: String]) throws {
        guard env["CHATOS_TEST_VOICE_ASR"] == "1" else { return nil }
        let executable = try XCTUnwrap(env["CHATOS_TEST_VOICE_BINARY"])
        let models = try XCTUnwrap(env["CHATOS_TEST_VOICE_MODELS"])
        worker = VoiceWorker(testExecutable: URL(fileURLWithPath: executable), models: URL(fileURLWithPath: models))
        try worker.launch(listen: true, codes: []) { [weak self] event in
            if event.kind == "ready" { self?.ready = true }
            if event.kind == "final" { self?.heard[event.id] = event.value }
            if event.kind == "failed" || event.kind == "disconnected" { XCTFail("Offline recognition failed") }
        }
    }

    func recognize(_ input: String, id: UInt64) async throws -> String {
        done = false
        pcm.removeAll()
        synth.renderSystem(input, choice: .female) { [weak self] data in
            if let data { self?.pcm.append(data) } else { self?.done = true }
        }
        let deadline = ContinuousClock.now.advanced(by: .seconds(20))
        while !ready || !done {
            guard ContinuousClock.now < deadline else { throw AgentRuntimeError.timeout }
            try await Task.sleep(for: .milliseconds(10))
        }
        worker.command("reset", id: id)
        var audio: [Float] = pcm.withUnsafeBytes { raw in
            let f = raw.bindMemory(to: Float.self)
            return stride(from: 0, to: f.count - 2, by: 3).map { (f[$0] + f[$0+1] + f[$0+2]) / 3 }
        }
        audio += [Float](repeating: 0, count: 24_000)
        for i in stride(from: 0, to: audio.count, by: 1024) {
            let data = audio[i..<min(i + 1024, audio.count)].withUnsafeBytes { Data($0) }
            worker.command("audio", id: id, value: data.base64EncodedString())
            try await Task.sleep(for: .milliseconds(6))
            if heard[id] != nil { break }
        }
        while heard[id] == nil {
            guard ContinuousClock.now < deadline else { throw AgentRuntimeError.timeout }
            try await Task.sleep(for: .milliseconds(10))
        }
        let result = try XCTUnwrap(heard.removeValue(forKey: id))
        XCTAssertFalse(result.isEmpty)
        return result
    }
}
#endif
