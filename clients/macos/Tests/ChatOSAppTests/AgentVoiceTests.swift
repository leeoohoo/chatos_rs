import AVFoundation
import ChatOSCore
import XCTest
@testable import ChatOSApp

final class AgentVoiceTests: XCTestCase {
    private func reply(_ id: String, from: String = "bot", owner: String = "user", room: String = "room",
                       root: String = "question", parent: String? = nil) -> ProjectAgentMessage {
        ProjectAgentMessage(id: id, ownerUserID: owner, roomID: room,
            draft: .init(senderKind: .agent, senderID: from, content: "reply \(id)", replyToMessageID: parent),
            rootMessageID: root, createdAtUnixMs: 1)
    }

    func testOnlyAdmittedRepliesAreSpokenOnceEvenAfterHistoryReload() {
        var gate = VoiceReplyGate(owner: "user", room: "room", agent: "bot")
        let all = [reply("old", root: "prior"), reply("other", from: "stranger"),
                   reply("b", room: "other"), reply("c", owner: "other"), reply("a")]
        XCTAssertEqual(gate.replies(all), [])
        gate.admit("question")
        XCTAssertEqual(gate.replies(all), ["reply a"])
        XCTAssertEqual(gate.replies(all + [reply("done", root: "background", parent: "question")]), ["reply done"])
        XCTAssertEqual(gate.replies(all), [])
        var next = VoiceReplyGate(owner: "user", room: "room", agent: "bot")
        XCTAssertEqual(next.replies(all), [])
    }

    func testReviewAndReadout() {
        for text in ["删除测试文件", "先别改代码", "发送邮件", "允许执行", "发布到线上", "端口 8080"] {
            XCTAssertTrue(VoicePolicy.needsReview(text))
        }
        XCTAssertFalse(VoicePolicy.needsReview("现在进度怎么样"))
        XCTAssertEqual(VoicePolicy.spoken("**还没完成。**"), "还没完成。")
        for text in ["```sh\nrm file\n```", "secret key", "https://example.invalid", "密码很短", "Bearer xyz"] {
            XCTAssertFalse(VoicePolicy.spoken(text).contains(text))
        }
        XCTAssertEqual(VoicePolicy.spoken("没有成功。" + String(repeating: "详情", count: 100)).prefix(5), "没有成功。")
    }

    func testProfileSeparatesOwnerAndAgent() {
        let account = AgentVoiceProfile(owner: "ab", agent: "c").account
        XCTAssertNotEqual(account, AgentVoiceProfile(owner: "a", agent: "bc").account)
        XCTAssertNotEqual(account, AgentVoiceProfile(owner: "ab", agent: "d").account)
        XCTAssertEqual(account, AgentVoiceProfile(owner: "ab", agent: "c").account)
    }

    func testVoicePreferencesPreserveExistingClonesAndIsolateAgentOverrides() throws {
        let suite = "voice-tests-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let owner = UUID().uuidString
        let account = AgentVoiceProfile(owner: owner)
        let agent = AgentVoiceProfile(owner: owner, agent: "assistant")
        let other = AgentVoiceProfile(owner: "other")
        XCTAssertNotEqual(account.account, agent.account)
        XCTAssertEqual(account.selection(hasCustom: false, defaults: defaults), .female)
        XCTAssertEqual(agent.selection(hasCustom: true, defaults: defaults), .custom)
        XCTAssertEqual(agent.selection(hasCustom: false, defaults: defaults), .followDefault)
        account.select(.male, defaults: defaults)
        agent.select(.followDefault, defaults: defaults)
        XCTAssertEqual(try agent.resolved(defaults: defaults).choice, .male)
        XCTAssertEqual(other.selection(hasCustom: false, defaults: defaults), .female)
        agent.select(.female, defaults: defaults)
        XCTAssertEqual(try agent.resolved(defaults: defaults).choice, .female)
        XCTAssertEqual(try account.resolved(defaults: defaults).choice, .male)
        agent.select(.custom, defaults: defaults)
        XCTAssertEqual(agent.selection(hasCustom: false, defaults: defaults), .followDefault)
        XCTAssertEqual(agent.selection(hasCustom: true, defaults: defaults), .custom)
    }

    func testModelIntegrityRejectsSameSizedChanges() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        let asset = VoiceModels.Asset(name: "file", pack: "test", sha256: "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad", bytes: 3, url: url)
        try Data("abc".utf8).write(to: url)
        XCTAssertTrue(try asset.verified(at: url))
        try Data("xyz".utf8).write(to: url)
        XCTAssertFalse(try asset.verified(at: url))
    }

    @MainActor
    func testDuplexFormatUsesOneVoiceChannelAtTheInputRate() throws {
        let layout = try XCTUnwrap(AVAudioChannelLayout(layoutTag: kAudioChannelLayoutTag_DiscreteInOrder | 9))
        for rate in [48_000.0, 44_100.0, 16_000.0] {
            let input = AVAudioFormat(standardFormatWithSampleRate: rate, channelLayout: layout)
            let format = try VoiceAudio.duplexFormat(for: input)
            XCTAssertEqual(format.sampleRate, rate)
            XCTAssertEqual(format.channelCount, 1)
            XCTAssertEqual(format.commonFormat, .pcmFormatFloat32)
            XCTAssertFalse(format.isInterleaved)
        }
    }

    #if DEBUG
    @MainActor
    func testVoiceProcessingMatchesDeviceFormatsAndRetriesOnAFreshEngine() throws {
        guard ProcessInfo.processInfo.environment["CHATOS_TEST_PREPARE_AUDIO_GRAPH"] == "1" else {
            throw XCTSkip("Requires a Mac with voice processing. Prepares the graph without starting capture.")
        }
        let cases = [
            (pause: false, failStart: false, expected: [true]),
            (pause: false, failStart: true, expected: [true, false]),
            (pause: true, failStart: false, expected: [false])
        ]
        for scenario in cases {
            var attempts: [Bool] = []
            let device = try VoiceAudio.open(
                captureRate: 16_000, pauseDuringPlayback: scenario.pause,
                samples: { _, _ in XCTFail("Capture should not start") }, failed: {},
                startEngine: { engine in
                    XCTAssertFalse(engine.isRunning)
                    let processing = engine.inputNode.isVoiceProcessingEnabled
                    attempts.append(processing)
                    if processing {
                        let input = engine.inputNode.outputFormat(forBus: 0)
                        XCTAssertEqual(input, engine.outputNode.inputFormat(forBus: 0))
                        XCTAssertEqual(input.channelCount, 1)
                        if scenario.failStart {
                            throw NSError(domain: "com.apple.coreaudio.avfaudio", code: -10875)
                        }
                    }
                }
            )
            defer { device.close() }
            XCTAssertEqual(attempts, scenario.expected)
            XCTAssertEqual(device.echoCancellation, scenario.expected.last)
        }
    }

    @MainActor
    func testBothDefaultVoicesRenderToPCMWithoutPlaying() async throws {
        guard ProcessInfo.processInfo.environment["CHATOS_TEST_VOICE_BINARY"] != nil else {
            throw XCTSkip("The system speech synthesizer test is opt-in.")
        }
        let female = VoiceAudio.utterance(AgentVoiceCall.previewText, choice: .female)
        let male = VoiceAudio.utterance(AgentVoiceCall.previewText, choice: .male)
        XCTAssertNotEqual(female.voice?.identifier, male.voice?.identifier)
        try await checkRendering(female)
        try await checkRendering(male)
    }

    @MainActor
    private func checkRendering(_ line: AVSpeechUtterance) async throws {
        var done = false
        var bytes = 0
        var hasSignal = false
        let renderer = SystemSpeechRenderer { buffer in
            if let buffer {
                bytes += buffer.count
                if buffer.contains(where: { $0 != 0 }) { hasSignal = true }
            } else { done = true }
        }
        let speech = AVSpeechSynthesizer()
        speech.write(line, toBufferCallback: renderer.receive)
        for _ in 0..<150 where !done { try await Task.sleep(for: .milliseconds(100)) }
        XCTAssertTrue(done)
        XCTAssertTrue(hasSignal, line.voice?.identifier ?? "unknown voice")
        XCTAssertGreaterThan(bytes, 48_000)
        withExtendedLifetime(speech) {}
    }

    @MainActor
    func testOfflinePackInstallsAndRepairsInTemporaryDirectory() async throws {
        guard let folder = ProcessInfo.processInfo.environment["CHATOS_TEST_VOICE_MODELS"] else {
            throw XCTSkip("The offline voice fixture is opt-in.")
        }
        let manifest = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("../../../voice_worker/models.json").standardizedFileURL
        let files = try JSONDecoder().decode([VoiceModels.Asset].self, from: Data(contentsOf: manifest))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        var progress = 0.0
        let source = URL(fileURLWithPath: folder)
        try await VoiceModels.install(files, in: directory, from: source) { progress = $0 }
        XCTAssertEqual(progress, 1)
        XCTAssertTrue(files.allSatisfy { $0.complete(at: directory.appending(path: $0.name)) })
        let asset = try XCTUnwrap(files.min { $0.bytes < $1.bytes })
        let target = directory.appending(path: asset.name)
        try Data(repeating: 0, count: Int(asset.bytes)).write(to: target)
        try await VoiceModels.install([asset], in: directory, from: source) { _ in }
        XCTAssertTrue(try asset.verified(at: target))
    }

    @MainActor
    func testWorkerThroughApplicationPipe() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let binary = env["CHATOS_TEST_VOICE_BINARY"], let assets = env["CHATOS_TEST_VOICE_MODELS"],
              let sample = env["CHATOS_TEST_VOICE_REFERENCE"] else {
            throw XCTSkip("The offline voice fixture is opt-in.")
        }
        let reference = try VoiceAudio.reference(at: URL(fileURLWithPath: sample))
        let worker = VoiceWorker(testExecutable: URL(fileURLWithPath: binary), models: URL(fileURLWithPath: assets))
        defer { worker.close() }
        var condition: [Int] = []
        var audio = Data()
        var done = false
        try worker.launch(listen: true, codes: [], reference: reference) { event in
            switch event.kind {
            case "codes":
                condition = (try? JSONDecoder().decode([Int].self, from: Data(event.value.utf8))) ?? []
            case "ready":
                worker.command("speak", id: 1, value: "好的，马上告诉你结果。")
            case "pcm":
                if let bytes = Data(base64Encoded: event.value) { audio.append(bytes) }
            case "end": done = true
            default:
                XCTFail("Unexpected worker event \(event.kind) for \(event.id) after \(audio.count / 4) PCM samples")
                done = true
            }
        }
        for _ in 0..<450 where !done { try await Task.sleep(for: .milliseconds(100)) }
        XCTAssertTrue(done)
        XCTAssertGreaterThan(condition.count, 511)
        XCTAssertGreaterThan(audio.count, 48_000)
    }
    #endif
}
