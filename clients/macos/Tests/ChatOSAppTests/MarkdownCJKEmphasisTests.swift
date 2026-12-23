import AppKit
import XCTest
@testable import ChatOSApp

final class MarkdownCJKEmphasisTests: XCTestCase {
    func testOnlyTheMarkedPartsAreBoldEvenWhenAnotherSpanFollows() {
        let cache = MarkdownRenderCache()
        let source = "**建议：**先试试看，**再检查。**确认结果。**这样就好。**"
        let rendered = cache.attributedInline(for: source)
        XCTAssertEqual(String(rendered.characters), "建议：先试试看，再检查。确认结果。这样就好。")
        XCTAssertEqual(boldRuns(rendered), ["建议：", "再检查。", "这样就好。"])
        XCTAssertEqual(cache.attributedInline(for: source), rendered)
        XCTAssertEqual(cache.metrics().inlineHits, 1)
    }

    func testQuotedPhrasesAndAdjacentEmphasisDoNotBoldInterveningText() {
        let source = "选**“甲”**或**「乙」**都行。**注意：**不要**重复**。"
        let rendered = MarkdownRenderCache().attributedInline(for: source)
        XCTAssertEqual(String(rendered.characters), "选“甲”或「乙」都行。注意：不要重复。")
        XCTAssertEqual(boldRuns(rendered), ["“甲”", "「乙」", "注意：", "重复"])
    }

    func testLiteralMarkdownAndExistingStylesSurviveInTheSameParagraph() {
        let source = #"**说明：**文字 `**示例：**文字` ``a`**保留。**文字`` \*\*原样。\*\*文字 [文档](https://example.org/a) *斜体* **未完"#
        let rendered = MarkdownRenderCache().attributedInline(for: source)
        XCTAssertEqual(String(rendered.characters), "说明：文字 **示例：**文字 a`**保留。**文字 **原样。**文字 文档 斜体 **未完")
        XCTAssertEqual(boldRuns(rendered), ["说明："])
        XCTAssertEqual(rendered.runs.compactMap(\.link).first?.absoluteString, "https://example.org/a")
        XCTAssertTrue(rendered.runs.contains { $0.inlinePresentationIntent?.contains(.emphasized) == true })
        XCTAssertTrue(rendered.runs.contains { $0.inlinePresentationIntent?.contains(.code) == true })
    }

    func testStreamingCompletionKeepsEarlierPartialTextAndLinkDestinationIntact() throws {
        let cache = MarkdownRenderCache()
        let partial = "**说明："
        XCTAssertEqual(String(cache.attributedInline(for: partial).characters), partial)
        let url = "https://example.org/docs(a)/?x=1&y=2"
        let rendered = cache.attributedInline(for: partial + "**见[**步骤：**第一步](\(url))。**总计：**20")
        XCTAssertEqual(String(rendered.characters), "说明：见步骤：第一步。总计：20")
        // Foundation applies a single link style across the label on macOS.
        let label = rendered.runs.filter { $0.link != nil }.map { String(rendered.characters[$0.range]) }.joined()
        XCTAssertEqual(label, "步骤：第一步")
        XCTAssertEqual(Set(rendered.runs.compactMap(\.link)), [try XCTUnwrap(URL(string: url))])
        XCTAssertEqual(boldRuns(rendered, excludingLinks: true), ["说明：", "总计："])
        XCTAssertEqual(String(cache.attributedInline(for: partial).characters), partial)
    }

    func testUnrelatedInputMatchesNativeMarkdown() throws {
        for source in [
            "**正常**加粗。**正常。** 说明：**正确**（已有格式）", "写**好**文章",
            "**bold:**next a**(word)**b", "***重点*** 和 ~~删除~~", "未完成的**说明：",
            #"`**说明：**文字` 与 \*\*说明：\*\*文字"#, "**说明：** 文字", "2 ** 3 与 **/*.swift",
            "[原文](https://example.org/**说明：**文字)", "<https://example.org/**说明：**文字>",
        ] {
            let native = try AttributedString(
                markdown: source, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)
            )
            XCTAssertEqual(MarkdownRenderCache().attributedInline(for: source), native, source)
        }
    }

    @MainActor
    func testChatParagraphAndListUseBoldFontsButFencedCodeStaysLiteral() throws {
        let blocks = MarkdownBlockParser.parse("**第一句。**接着说。\n\n- **提示：**下一步\n\n```\n**代码：**示例\n```")
        let rendered = MarkdownAttributedRenderer.render(blocks)
        XCTAssertEqual(rendered.string, "第一句。接着说。\n\n• 提示：下一步\n\n**代码：**示例\n")
        for (text, bold) in [("第一句。", true), ("接着说", false), ("提示：", true), ("下一步", false)] {
            let index = (rendered.string as NSString).range(of: text).location
            guard index != NSNotFound else { return XCTFail("Missing \(text)") }
            let font = try XCTUnwrap(rendered.attribute(.font, at: index, effectiveRange: nil) as? NSFont)
            XCTAssertEqual(font.fontDescriptor.symbolicTraits.contains(.bold), bold, text)
        }
    }

    private func boldRuns(_ text: AttributedString, excludingLinks: Bool = false) -> [String] {
        text.runs.compactMap { run in
            if excludingLinks && run.link != nil { return nil }
            guard run.inlinePresentationIntent?.contains(.stronglyEmphasized) == true else { return nil }
            return String(text.characters[run.range])
        }
    }
}
