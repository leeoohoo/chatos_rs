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

    func testModelIntegrityRejectsSameSizedChanges() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        let asset = VoiceModels.Asset(name: "file", pack: "test", sha256: "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad", bytes: 3, url: url)
        try Data("abc".utf8).write(to: url)
        XCTAssertTrue(try asset.verified(at: url))
        try Data("xyz".utf8).write(to: url)
        XCTAssertFalse(try asset.verified(at: url))
    }

    #if DEBUG
    @MainActor
    func testSystemVoiceRendersToPCMWithoutPlaying() async throws {
        guard ProcessInfo.processInfo.environment["CHATOS_TEST_VOICE_BINARY"] != nil else {
            throw XCTSkip("The system speech synthesizer test is opt-in.")
        }
        var done = false
        var bytes = 0
        let renderer = SystemSpeechRenderer { buffer in
            if let buffer { bytes += buffer.count } else { done = true }
        }
        let speech = AVSpeechSynthesizer()
        let line = AVSpeechUtterance(string: "你好，语音通话已连接。")
        line.voice = AVSpeechSynthesisVoice(language: "zh-CN")
        speech.write(line, toBufferCallback: renderer.receive)
        for _ in 0..<150 where !done { try await Task.sleep(for: .milliseconds(100)) }
        XCTAssertTrue(done)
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
            default: XCTFail(event.kind); done = true
            }
        }
        for _ in 0..<450 where !done { try await Task.sleep(for: .milliseconds(100)) }
        XCTAssertTrue(done)
        XCTAssertGreaterThan(condition.count, 511)
        XCTAssertGreaterThan(audio.count, 48_000)
    }
    #endif
}
