import AppKit
@testable import ChatOSApp
@testable import ChatOSConnector
import ChatOSCore
import XCTest

@MainActor
final class ProjectMarkdownImageTests: XCTestCase {
    func testRelativeImagesRequireProjectAccessAndShareTheRequestLimit() {
        let links = [
            "shots/signin.png", "shots/signin.png", "../图%20片.JPG", "/tmp/test.png",
            "file:///tmp/test.png", "//server/image.jpg", "https://example.test/img.png", "file.md",
        ]
        let blocks = links.map { MarkdownBlock.image(altText: "test", url: $0) }
        XCTAssertTrue(MarkdownImageLoader.requests(from: blocks).isEmpty)
        let requests = MarkdownImageLoader.requests(from: blocks, allowProjectImages: true)
        XCTAssertEqual(requests.map(\.rawValue), ["shots/signin.png", "../图%20片.JPG"])
        let remote = (0..<40).map {
            MarkdownBlock.image(altText: "remote", url: "https://example.test/api/attachments/object?token=\($0)")
        }
        XCTAssertEqual(MarkdownImageLoader.requests(
            from: blocks + remote, allowProjectImages: true
        ).count, MarkdownImageLoader.maximumImagesPerDocument)
    }

    func testProjectPreviewResolvesRelativePNGAndKeepsLinksWithinProject() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let docs = root.appendingPathComponent("project/docs")
        let shots = docs.appendingPathComponent("shots")
        try FileManager.default.createDirectory(at: shots, withIntermediateDirectories: true)
        let markdown = """
        ![外部](../../outside.png)
        ![外部软链接](shots/escape.png)
        ![缺失](missing.png)
        ![登录工作台的账号和密码输入框](shots/signin.png)
        ![同一张截图](shots/signin.png)
        """
        try Data(markdown.utf8).write(to: docs.appendingPathComponent("登录.md"))
        let png = try makePNG(width: 1440, height: 820)
        try png.write(to: shots.appendingPathComponent("signin.png"))
        let outside = root.appendingPathComponent("outside.png")
        try png.write(to: outside)
        try FileManager.default.createSymbolicLink(
            at: shots.appendingPathComponent("escape.png"), withDestinationURL: outside
        )
        let second = root.appendingPathComponent("project/other")
        try FileManager.default.createDirectory(
            at: second.appendingPathComponent("shots"), withIntermediateDirectories: true
        )
        try Data(markdown.utf8).write(to: second.appendingPathComponent("登录.md"))
        try makePNG(width: 80, height: 40).write(to: second.appendingPathComponent("shots/signin.png"))

        var state = NativeConnectorPersistentState.empty
        state.deviceID = "test"
        state.workspaces = [.init(id: "space", alias: "Test", absoluteRoot: root.path, fingerprint: "fixture")]
        let stateURL = root.appendingPathComponent("state.json")
        try NativeConnectorStateStore(stateURL: stateURL).save(state)
        let connector = try NativeLocalConnectorService(
            configuration: .init(gatewayBaseURL: URL(string: "http://127.0.0.1:1")!, stateURL: stateURL),
            ticketProvider: OfflineTicket()
        )
        let project = "local://connector/test/space/project"
        let view = MarkdownLayoutTextView()
        let blocks = MarkdownBlockParser.parse(markdown)
        let storage = try XCTUnwrap(view.textStorage)
        func preview(_ document: String, expectedSize: NSSize) async throws -> Int {
            let images = ProjectMarkdownImageLoader(
                scope: .init(root: project, document: project + document, ownerUserID: "test"),
                service: NativeProjectFilesystemService(connector: connector),
                mediaWorker: TestMediaWorkerImageNormalizer()
            )
            view.setDocument(source: markdown, blocks: blocks, projectImages: images, allowsTextSelection: true)
            for _ in 0..<200 where view.string.contains("登录工作台") {
                try await Task.sleep(for: .milliseconds(10))
            }
            var positions: [Int] = []
            let range = NSRange(location: 0, length: storage.length)
            storage.enumerateAttribute(.attachment, in: range) { value, range, _ in
                guard let attachment = value as? NSTextAttachment else { return }
                XCTAssertEqual(attachment.bounds.size, expectedSize)
                positions.append(range.location)
            }
            XCTAssertEqual(positions.count, 2)
            XCTAssertTrue(view.string.contains("🖼 外部\n"))
            XCTAssertTrue(view.string.contains("外部软链接"))
            XCTAssertTrue(view.string.contains("缺失"))
            return try XCTUnwrap(positions.first)
        }
        let index = try await preview("/docs/登录.md", expectedSize: NSSize(width: 720, height: 410))
        let link = try XCTUnwrap(storage.attribute(.link, at: index, effectiveRange: nil))
        var opened: URL?
        view.linkHandler = { opened = $0 }
        XCTAssertTrue(view.textView(view, clickedOnLink: link, at: index))
        XCTAssertEqual(opened?.relativeString, "shots/signin.png")

        _ = try await preview("/other/登录.md", expectedSize: NSSize(width: 80, height: 40))
        view.setDocument(source: markdown, blocks: blocks, allowsTextSelection: true)
        XCTAssertTrue(view.string.contains("登录工作台"))
    }

    private func makePNG(width: Int, height: Int) throws -> Data {
        let bitmap = try XCTUnwrap(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height, bitsPerSample: 8,
            samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
            bytesPerRow: 0, bitsPerPixel: 0
        ))
        return try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
    }

    private struct OfflineTicket: LocalConnectorPairingTicketProviding {
        func issueLocalConnectorPairingTicket() async throws -> String { throw URLError(.notConnectedToInternet) }
    }
}
