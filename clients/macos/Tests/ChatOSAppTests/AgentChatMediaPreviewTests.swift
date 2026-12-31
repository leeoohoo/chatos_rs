import ChatOSCore
import CryptoKit
import SwiftUI
import WebKit
import XCTest
@testable import ChatOSApp

@MainActor
final class AgentChatMediaPreviewTests: XCTestCase {
    func testScrollingPastPreviewSkipsLoadingButReturningLoadsIt() async throws {
        let attachment = ProjectAgentMessageAttachment(
            id: "page", name: "page.html", mimeType: AgentChatMediaFormat.html.rawValue,
            size: 1, kind: .file, origin: .file
        )
        var loads = 0
        var appeared = false
        let row = AnyView(AgentChatInlineMedia(attachment: attachment, format: .html, load: {
            loads += 1
            throw AgentAttachmentPresentationError.notFound
        }, save: {}).onAppear { appeared = true })
        let hosting = NSHostingView(rootView: row)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 600),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = hosting
        defer { window.close() }
        hosting.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(20))
        XCTAssertTrue(appeared)
        hosting.rootView = AnyView(EmptyView())
        hosting.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(250))
        XCTAssertEqual(loads, 0)

        hosting.rootView = row
        hosting.layoutSubtreeIfNeeded()
        for _ in 0..<50 where loads == 0 { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertEqual(loads, 1)
    }

    func testInlinePageExecutesLocallyInAnOpaqueFrameAndBlocksFetch() async throws {
        let coordinator = AgentChatWebPreview.Coordinator { XCTFail("Could not load standalone HTML") }
        let web = AgentChatWebPreview.makeWebView(coordinator: coordinator)
        defer { AgentChatWebPreview.dismantleNSView(web, coordinator: coordinator) }
        XCTAssertFalse(web.configuration.websiteDataStore.isPersistent)
        web.configuration.userContentController.addUserScript(.init(
            source: "window.addEventListener('message', e => document.title = e.origin + ':' + e.data)",
            injectionTime: .atDocumentStart, forMainFrameOnly: true
        ))
        let source = """
        <!doctype html><button id="try" onclick="this.textContent='done'">Go</button>
        <script>
        document.getElementById('try').click();
        const label = document.getElementById('try').textContent;
        fetch('data:text/plain,unexpected').then(() => parent.postMessage('bad','*'))
          .catch(() => parent.postMessage(label,'*'));
        </script>
        """
        web.loadHTMLString(AgentChatWebPage.html(source), baseURL: nil)
        for _ in 0..<100 where web.title != "null:done" { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertEqual(web.title, "null:done")
        let frames = try await web.evaluateJavaScript("document.querySelectorAll('iframe').length")
        XCTAssertEqual(frames as? Int, 1)
    }

    func testSVGUsesNonExecutableImageMode() async throws {
        let coordinator = AgentChatWebPreview.Coordinator { XCTFail("SVG failed") }
        let web = AgentChatWebPreview.makeWebView(coordinator: coordinator)
        defer { AgentChatWebPreview.dismantleNSView(web, coordinator: coordinator) }
        let source = #"<svg width="123" height="20"><script>document.title='bad'</script><rect width="123" height="20"/></svg>"#
        web.loadHTMLString(AgentChatWebPage.svg(Data(source.utf8)), baseURL: nil)
        for _ in 0..<100 {
            try await Task.sleep(for: .milliseconds(50))
            let width = try? await web.evaluateJavaScript("document.images[0]?.naturalWidth || 0")
            if width as? Int == 123 { return }
        }
        XCTFail("Image not decoded")
    }

    func testDiagramIsVerifiedBeforeRenderingAndTamperingIsRejected() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        let source = "flowchart LR\n A-->B"
        let bytes = Data(source.utf8)
        try bytes.write(to: url)
        let payload = ProjectAgentMessageAttachmentPayload(
            attachment: .init(id: "id", name: "chart.mmd", mimeType: AgentChatMediaFormat.mermaid.rawValue,
                              size: bytes.count, kind: .file, origin: .file,
                              sha256: SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()),
            localFileURL: url
        )
        let markdown = try await AgentChatMediaLoader.document(payload, format: .mermaid)
        XCTAssertEqual(MarkdownBlockParser.parse(markdown), [.mermaid(source)])
        try Data(repeating: 0x41, count: bytes.count).write(to: url)
        do {
            _ = try await AgentChatMediaLoader.document(payload, format: .mermaid)
            XCTFail("A modified diagram must not be rendered")
        } catch AgentAttachmentPresentationError.invalidSize {}
    }
}
