import AppKit
import XCTest
@testable import ChatOSApp

@MainActor
final class MarkdownMermaidTests: XCTestCase {
    func testEnlargeExceedsInlineBoundsEvenWhenFittingWouldShrink() {
        let viewport = CGSize(width: 520, height: 590)
        for size in [CGSize(width: 450, height: 1000), CGSize(width: 1500, height: 640),
                     CGSize(width: 280, height: 160)] {
            let attachment = MarkdownDiagramAttachment()
            attachment.bounds = NSRect(origin: .zero, size: size)
            let inline = attachment.attachmentBounds(
                for: nil, proposedLineFragment: NSRect(x: 0, y: 0, width: 1600, height: 2000),
                glyphPosition: .zero, characterIndex: 0
            )
            let enlarged = MarkdownMermaidZoom.enlarged.scale(image: size, viewport: viewport)
            XCTAssertGreaterThan(size.width * enlarged, inline.width)
            XCTAssertGreaterThan(size.height * enlarged, inline.height)
            let fit = MarkdownMermaidZoom.fit.scale(image: size, viewport: viewport)
            XCTAssertLessThanOrEqual(size.width * fit, viewport.width + 0.01)
            XCTAssertLessThanOrEqual(size.height * fit, viewport.height + 0.01)
        }
    }

    func testFitTracksResizingAndManualZoomStaysFixed() {
        let image = CGSize(width: 400, height: 1000)
        let small = CGSize(width: 700, height: 500)
        let large = CGSize(width: 1600, height: 1400)
        XCTAssertEqual(MarkdownMermaidZoom.fit.scale(image: image, viewport: small), 0.5)
        XCTAssertEqual(MarkdownMermaidZoom.fit.scale(image: image, viewport: large), 1.4)
        for viewport in [small, large] {
            XCTAssertEqual(MarkdownMermaidZoom.manual(2).scale(image: image, viewport: viewport), 2)
        }
    }

    func testPreviewUsesResizableFullScreenWindowAndReleasesItOnClose() throws {
        let presenter = MarkdownMermaidWindow()
        let image = NSImage(size: CGSize(width: 450, height: 1000))
        let diagram = MarkdownDiagram(image, source: "flowchart TD\nA-->B", dark: false)
        let window = presenter.window(for: diagram, locale: Locale(identifier: "zh_CN"))
        defer { presenter.window?.close() }
        XCTAssertTrue(window.collectionBehavior.contains(.fullScreenPrimary))
        XCTAssertTrue(window.styleMask.contains(.resizable))
        XCTAssertNil(window.sheetParent)
        let content = try XCTUnwrap(window.contentView)
        window.setContentSize(NSSize(width: 1000, height: 800))
        content.layoutSubtreeIfNeeded()
        XCTAssertEqual(content.frame.width, 1000, accuracy: 1)
        window.close()
        XCTAssertNil(presenter.window)
    }

    func testScalablePreviewKeepsInlineSnapshotAndDimensions() async throws {
        let renderer = MarkdownMermaidRenderer.shared
        let source = "flowchart TD\nA[检查权限] --> B{有效吗？}\nB -->|是| C[继续]\nB -->|否| D[结束]"
        let inline = try await renderer.render(source, dark: false).get()
        let vector = try await renderer.render(source, dark: false, vector: true).get()
        XCTAssertTrue(vector.representations.contains { $0 is NSPDFImageRep })
        XCTAssertEqual(vector.size, inline.size)
        let cachedInline = try await renderer.render(source, dark: false).get()
        XCTAssertTrue(cachedInline === inline)
    }

    func testOnlyClosedDiagramFencesAreRendered() {
        let partial = "```MerMaiD\nflowchart LR\nA-->B"
        XCTAssertEqual(MarkdownBlockParser.parse(partial), [.code(language: "MerMaiD", content: "flowchart LR\nA-->B")])
        XCTAssertEqual(MarkdownBlockParser.parse(partial + "\n```"), [.mermaid("flowchart LR\nA-->B")])
    }

    func testInlineReplacementSelectionWidthAndFallback() async throws {
        let source = "flowchart LR\nA[Browser] --> B[Gateway] --> C[Auth service] --> D[Database]"
        let view = MarkdownLayoutTextView()
        let storage = try XCTUnwrap(view.textStorage)
        view.setDocument(
            source: "example",
            blocks: [.mermaid(source), .paragraph("body"), .mermaid(source), .mermaid("invalid syntax")],
            allowsTextSelection: true
        )
        for _ in 0..<300 where !view.string.contains("图表解析失败") {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertTrue(view.string.contains("图表解析失败"))
        XCTAssertTrue(view.string.contains("invalid syntax"))
        XCTAssertTrue(view.string.contains("body"))
        XCTAssertFalse(view.string.contains("Browser"))
        var positions: [Int] = []
        storage.enumerateAttribute(.attachment, in: .init(location: 0, length: storage.length)) { value, range, _ in
            if value is MarkdownDiagramAttachment { positions.append(range.location) }
        }
        XCTAssertEqual(positions.count, 2)
        let position = try XCTUnwrap(positions.first)
        let attachment = storage.attributedSubstring(from: NSRange(location: position, length: 1))
        let narrow = attachment.boundingRect(with: .init(width: 240, height: 1000), options: .usesLineFragmentOrigin)
        let wide = attachment.boundingRect(with: .init(width: 800, height: 1000), options: .usesLineFragmentOrigin)
        XCTAssertLessThanOrEqual(narrow.width, 240)
        XCTAssertGreaterThan(wide.height, narrow.height)
        var preview: MarkdownDiagram?
        view.showDiagram = { preview = $0 }
        view.linkHandler = { _ in XCTFail("Internal preview must stay in ChatOS") }
        let link = try XCTUnwrap(storage.attribute(.link, at: position, effectiveRange: nil))
        XCTAssertTrue(view.textView(view, clickedOnLink: link, at: position))
        XCTAssertEqual(preview?.source, source)
        view.setDocument(source: "next", blocks: [.mermaid("flowchart TD\nA-->B")], allowsTextSelection: true)
        await Task.yield()
        view.setDocument(source: "last", blocks: [.paragraph("last")], allowsTextSelection: true)
        _ = await MarkdownMermaidRenderer.shared.render(source, dark: true)
        XCTAssertEqual(view.string, "last")
    }

    func testOfflineDiagramsAndThemeCache() async throws {
        let renderer = MarkdownMermaidRenderer.shared
        let flow = "flowchart LR\nA[浏览器] -->|登录| B[SSO]\nB -.检查.-> C[用户]"
        let image = try await renderer.render(flow, dark: false).get()
        XCTAssertGreaterThan(image.size.width, 100)
        XCTAssertLessThanOrEqual(image.size.width, 1600)
        let cached = try await renderer.render(flow, dark: false).get()
        XCTAssertTrue(image === cached)
        let dark = try await renderer.render(flow, dark: true).get()
        XCTAssertNotEqual(image.tiffRepresentation, dark.tiffRepresentation)
        let sequence = try await renderer.render("sequenceDiagram\nA->>B: 请求\nB-->>A: 返回", dark: true).get()
        XCTAssertGreaterThan(sequence.size.height, 120)
    }

    func testInvalidSyntaxAndSizeLimit() async {
        let renderer = MarkdownMermaidRenderer.shared
        let result = await renderer.render("flowchart LR\nA --[", dark: false)
        guard case .failure(.invalid(let message)) = result else { return XCTFail("Expected syntax error: \(result)") }
        XCTAssertFalse(message.isEmpty)
        let oversized = String(repeating: "x", count: MarkdownMermaidRenderer.maximumBytes + 1)
        guard case .failure(.tooLarge) = await renderer.render(oversized, dark: false) else { return XCTFail() }
    }
}
