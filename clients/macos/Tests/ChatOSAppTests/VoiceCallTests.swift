import ChatOSAgentRuntime
@testable import ChatOSApp
import XCTest

final class VoiceCallTests: XCTestCase {
    func testOrdinalRecallUsesSpeakerAndMergesPlaybackSegments() {
        var memory = VoiceCallMemory()
        memory.user("我明天去上海")
        let first = UUID()
        memory.played("去出差吗？", reply: first)
        memory.played("还是去旅游？", reply: first)
        memory.user("对，去见客户")
        memory.played("路上小心。", reply: UUID())
        for question in ["我上上句说了什么", "我上上句呢", "我上上句话说的是什么？", "我上上去说了什么",
                         "我上赏句说了什么", "我第一句说的是什么", "你还记得我上上句说了啥吗？"] {
            XCTAssertEqual(memory.recall(question), "你说的是，我明天去上海", question)
        }
        for question in ["我上一句说了什么", "我上依据说了什么", "我刚才说了啥"] {
            XCTAssertEqual(memory.recall(question), "你说的是，对，去见客户", question)
        }
        XCTAssertEqual(memory.recall("你上上句说的是什么"), "我说的是，去出差吗？还是去旅游？")
        XCTAssertEqual(memory.recall("你刚才说了什么？"), "我说的是，路上小心。")
        XCTAssertNil(memory.recall("我想上去看看"))
        XCTAssertNil(memory.recall("我上上句说的那个项目叫什么"))
        XCTAssertNil(memory.recall("你之前说了什么项目"))
        XCTAssertEqual(VoiceCallMemory().recall("我上一句说了什么"), "这次通话里还没说到那一句。")
        memory.user("我的密码是假的")
        XCTAssertFalse(memory.recall("我刚才说了什么")?.contains("假的") == true)
    }

    func testCompactionPreservesFullTranscriptAndNewestCorrection() throws {
        var memory = VoiceCallMemory()
        memory.user("最早想到上海")
        for index in 1...42 { memory.user("闲聊\(index)") }
        let batch = try XCTUnwrap(memory.batch)
        memory.user("现在改去杭州")
        memory.apply("计划去上海", for: batch)
        XCTAssertEqual(memory.digest, "计划去上海")
        XCTAssertEqual(memory.turns.count, 44)
        XCTAssertEqual(memory.recent.last?.content, "现在改去杭州")
        XCTAssertEqual(memory.recall("我一开始说了什么"), "你说的是，最早想到上海")
        XCTAssertEqual(memory.recent.count + batch.messages.count, memory.turns.count)
        XCTAssertNil(memory.batch)
    }

    func testSpokenResultCannotDropFailureOrMakeUpNumbers() {
        XCTAssertFalse(VoicePolicy.validParaphrase("已发布。", source: "发布失败。"))
        XCTAssertFalse(VoicePolicy.validParaphrase("已经做好了。", source: "等待你确认。"))
        XCTAssertFalse(VoicePolicy.validParaphrase("杭州18度。", source: "杭州16度。"))
        XCTAssertTrue(VoicePolicy.validParaphrase("杭州16度。", source: "杭州的温度是16度。"))
        XCTAssertFalse(VoicePolicy.validParaphrase("工具密钥是 abc。", source: "可以使用工具。"))
    }

    func testPauseAndIntentBoundaries() {
        XCTAssertTrue(VoiceTurnPolicy.isBackchannel("嗯，嗯。"))
        XCTAssertFalse(VoiceTurnPolicy.isBackchannel("嗯，不对"))
        XCTAssertTrue(VoiceTurnPolicy.needsContinuation("我原来打算去上海"))
        XCTAssertTrue(VoiceTurnPolicy.needsContinuation("我想问一下"))
        XCTAssertTrue(VoicePolicy.requiresAgent("帮我删除这个文件"))
        XCTAssertFalse(VoicePolicy.requiresAgent("我记得刚才说过要删除这个文件吗"))
        XCTAssertTrue(VoiceTurnPolicy.needsContinuation("帮我查一下"))
        let joined = VoiceTurnPolicy.join("我原来打算去上海", "后来决定去杭州")
        XCTAssertEqual(joined, "我原来打算去上海后来决定去杭州")
        XCTAssertFalse(VoiceTurnPolicy.needsContinuation(joined))
        XCTAssertFalse(VoiceTurnPolicy.needsContinuation("我上上句说了什么"))
        XCTAssertFalse(VoiceTurnPolicy.needsContinuation("查一下上海天气"))
        XCTAssertTrue(VoiceTurnPolicy.stopPlayback("别说了！"))
        XCTAssertFalse(VoiceTurnPolicy.stopPlayback("取消刚才的任务"))
        for text in ["我昨天打开过这个文档", "我喜欢这样的天气", "搜索是什么", "你说的这个项目是什么意思", "我们之前聊到了哪", "我刚才提到的是几点", "你会用哪些工具"] {
            XCTAssertFalse(VoicePolicy.requiresAgent(text), text)
        }
        XCTAssertFalse(VoicePolicy.needsReview("第2个呢"))
        XCTAssertFalse(VoicePolicy.needsReview("上午9点天气"))
        XCTAssertTrue(VoicePolicy.needsReview("第2个发送给他"))
        XCTAssertTrue(VoicePolicy.needsReview("改成杭州"))
        XCTAssertTrue(VoicePolicy.needsReview("取消刚才的任务"))
        XCTAssertNil(VoicePolicy.resultForSpeech("token abc"))
        XCTAssertEqual(VoicePolicy.resultForSpeech("有雨。https://example.invalid\n|表格|"), "有雨。")
    }
}
