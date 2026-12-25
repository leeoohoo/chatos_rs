import AppKit
import ChatOSAPI
import ChatOSCore
import SwiftUI
import XCTest
@testable import ChatOSApp

@MainActor
final class AgentMemoryPresentationTests: XCTestCase {
    func testLegacyLanguagePreferenceIsAReadableSentence() {
        for name in ["中文", "英语", "法语", "English"] {
            let copy = AgentMemoryPresentation(key: "preferred_language", value: name, language: .simplifiedChinese)
            XCTAssertEqual(copy.text, "你偏好用\(name)交流。")
            XCTAssertNil(copy.heading)
        }
        let en = AgentMemoryPresentation(key: "preferredLanguage", value: "French", language: .english)
        XCTAssertEqual(en.text, "You prefer to communicate in French.")
    }

    func testFullSentencesAndCorrectionsKeepTheirMeaning() {
        for value in ["你偏好用中文交流。", "You prefer English.", "看情况，用英文写文档。", "中英双语",
                      "回答用中文\n命令行输出保持原文", "Speak English only when asked"] {
            let copy = AgentMemoryPresentation(key: "preferred_language", value: value, language: .simplifiedChinese)
            XCTAssertEqual(copy.text, value)
        }
        let unrelated = AgentMemoryPresentation(key: "programming_language", value: "中文", language: .simplifiedChinese)
        XCTAssertEqual(unrelated.text, "中文")
        XCTAssertNotNil(unrelated.heading)
    }

    func testOldProjectFactsKeepNamesAndExactPaths() {
        let name = AgentMemoryPresentation(key: "project_name", value: "Alpha One", language: .simplifiedChinese)
        XCTAssertEqual(name.text, "项目名称是「Alpha One」。")
        let path = AgentMemoryPresentation(key: "build_directory", value: "/folder/release_v1.0", language: .simplifiedChinese)
        XCTAssertEqual(path.heading, "构建目录")
        XCTAssertEqual(path.text, "/folder/release_v1.0")
        let custom = AgentMemoryPresentation(key: "release_window", value: "Friday", language: .english)
        XCTAssertEqual(custom.heading, "Release window")
        XCTAssertEqual(custom.text, "Friday")
    }

    func testSourceTimeSupportsDeviceTimestampsAndMissingData() {
        for time in ["2026-01-01T12:00:00Z", "2026-01-01T12:00:00.456789+00:00"] {
            XCTAssertNotNil(AgentMemoryPresentation.sourceDate(time, language: .simplifiedChinese))
        }
        XCTAssertNil(AgentMemoryPresentation.sourceDate("unknown", language: .english))
        XCTAssertNil(AgentMemoryPresentation.sourceDate(nil, language: .simplifiedChinese))
    }

    func testRenderingDoesNotChangeTheEditableValue() throws {
        let data = Data(#"{"fact_id":"id","fact_key":"preferred_language","state":"active","source_refs":["a","b"],"value":"中文","revision":2,"corrected":true,"pinned":true,"deprioritized":false}"#.utf8)
        let fact = try JSONDecoder().decode(MemoryReviewFact.self, from: data)
        let row = AgentMemoryFactRow(fact: fact, scopeName: "个人偏好", edit: {}, forget: {}, change: { _ in })
        let size = NSHostingView(rootView: row.frame(width: 420)).fittingSize
        XCTAssertGreaterThan(size.height, 30)
        XCTAssertLessThan(size.height, 100)
        XCTAssertEqual(fact.text, "中文")
        XCTAssertEqual(fact.revision, 2)
    }
}
