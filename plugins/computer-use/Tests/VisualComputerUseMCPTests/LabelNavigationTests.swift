import CoreGraphics
import CoreText
import Foundation
import MCP
import Testing
@testable import VisualComputerUseMCP

private let region = RectDTO(x: -800, y: -200, width: 400, height: 300)
private let screen = DisplayDTO(id: 9, isMain: false, frame: region, nativePixelWidth: 800,
    nativePixelHeight: 600, nativePixelsPerPointX: 2, nativePixelsPerPointY: 2)
private let marker = PointDTO(x: 600, y: 500)

private func metadata(
    sharing: Bool? = false, response: VisualResponse.State? = nil, cursor: PointDTO? = marker
) -> ObservationDTO {
    // Visible window in top-left pixel coordinates: (80,60) to (720,540).
    let app = ActiveApplicationDTO(name: nil, bundleIdentifier: nil, processIdentifier: 51, windowID: 72,
        windowFrame: .init(x: -760, y: -170, width: 320, height: 240), windowSharingDisabled: sharing, windowTitle: nil)
    return ObservationDTO(observationID: "latest", coordinateSystem: "global", activeApplication: app,
        globalDesktopBounds: region, selectedDisplay: screen, displays: [screen], captureRegionGlobal: region,
        virtualCursorGlobal: .init(x: -500, y: 50), cursorScreenshotPixel: cursor,
        virtualCursorIsInCaptureRegion: cursor != nil, cursorVisualization: "reticle",
        screenshotPixelWidth: 800, screenshotPixelHeight: 600, globalPointsPerScreenshotPixelX: 0.5,
        globalPointsPerScreenshotPixelY: 0.5, imageFormat: "jpeg", encodedByteCount: 1,
        cursorMarkerIncluded: true, capturedAt: "", frameCounts: .init(snapshots: 1),
        visualResponse: response.map { .init(state: $0, samples: 3, elapsedMS: 250) })
}

private func fixture(_ label: String = "Plugins", changeAt: Int? = nil) throws -> CGImage {
    let ctx = try #require(CGContext(data: nil, width: 800, height: 600, bitsPerComponent: 8, bytesPerRow: 0,
        space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
    ctx.setFillColor(gray: 1, alpha: 1)
    ctx.fill(CGRect(x: 0, y: 0, width: 800, height: 600))
    if let changeAt {
        ctx.setFillColor(gray: 0, alpha: 1)
        ctx.fill(CGRect(x: changeAt, y: 300, width: 1, height: 1))
    }
    let font = CTFontCreateWithName("PingFangSC-Regular" as CFString, 36, nil)
    let text = NSAttributedString(string: label, attributes: [
        NSAttributedString.Key(kCTFontAttributeName as String): font,
        NSAttributedString.Key(kCTForegroundColorAttributeName as String): CGColor(gray: 0, alpha: 1)
    ])
    ctx.textPosition = CGPoint(x: 120, y: 450)
    CTLineDraw(CTLineCreateWithAttributedString(text), ctx)
    return try #require(ctx.makeImage())
}

@Test func labelNavigationAllowsOnlyListedSingleReversibleTargets() throws {
    let args: [String: Value] = ["observation_id": "latest", "navigation_label": "插件目录"]
    #expect(try NavigationClick.parse(args) == .label("插件目录", observationID: "latest"))
    let invalid: [[String: Value]] = [
        ["observation_id": ""], ["navigation_label": "发布"], ["navigation_label": "Delete"],
        ["navigation_label": "Plugins…"], ["navigation_label": 1], ["navigation_label": ""],
        ["remember_navigation": true], ["navigation_target": .object(["x": 1, "y": 1])],
        ["button": "right"], ["count": 2], ["x": 80], ["y": 120], ["wait_for_text": "done"],
        ["settle_ms": 249], ["capture_after": false]
    ]
    for change in invalid {
        #expect(throws: VisualComputerUseError.self) {
            _ = try NavigationClick.parse(args.merging(change) { _, new in new })
        }
    }
    let click = try #require(MCPService.tools.first { $0.name == "click" })
    let fields = try #require(click.inputSchema.objectValue?["properties"]?.objectValue)
    #expect(fields["navigation_label"]?.objectValue?["enum"] == .array(LabelNavigation.labels.map(Value.string)))
}

@Test func labelReferenceRejectsStaleWrongAndObscuredFrames() throws {
    let frame = try fixture()
    let start = ContinuousClock.now
    let reference = try #require(LabelNavigation(metadata: metadata(), frame: frame, now: start))
    let request = ComputerController.ObservationOptions(displayID: nil, region: nil, maxImageWidth: 1400,
        format: .jpeg, jpegQuality: 0.82, waitForText: nil)
    let options = try reference.options(for: request, observationID: "latest", now: start)
    #expect(options.displayID == screen.id && options.region == region && options.maxImageWidth == 800)
    #expect(throws: VisualComputerUseError.self) { try reference.options(for: request, observationID: "other") }
    #expect(throws: VisualComputerUseError.self) {
        try reference.verifiedWindow(in: frame, display: screen, now: start + .seconds(45))
    }
    #expect(throws: VisualComputerUseError.self) {
        try reference.verifiedWindow(in: fixture(changeAt: 400), display: screen)
    }
    let window = try reference.verifiedWindow(in: fixture(changeAt: 20), display: screen)
    #expect(window.width == 640 && window.height == 480)
    for bad in [metadata(sharing: true), metadata(sharing: nil), metadata(cursor: nil),
                metadata(response: .unstable), metadata(response: .unchanged), metadata(response: .textPending)] {
        #expect(LabelNavigation(metadata: bad, frame: frame) == nil)
    }
}

@Test func labelHitUsesWindowOriginRetinaScaleAndVisionYAxis() throws {
    let frame = try fixture()
    let reference = try #require(LabelNavigation(metadata: metadata(), frame: frame))
    let match = LabelNavigation.Match(box: CGRect(x: 0.125, y: 0.75, width: 0.25, height: 0.125), confidence: 1)
    let point = try reference.point(for: [match])
    #expect(point == PointDTO(x: -680, y: -125))
    let weak = LabelNavigation.Match(box: match.box, confidence: 0.89)
    let clipped = LabelNavigation.Match(box: CGRect(x: 0, y: 0.5, width: 0.1, height: 0.1), confidence: 1)
    let body = LabelNavigation.Match(box: CGRect(x: 0.5, y: 0.5, width: 0.1, height: 0.1), confidence: 1)
    for bad in [[], [match, match], [match, weak], [weak], [clipped], [body]] {
        #expect(throws: VisualComputerUseError.self) { try reference.point(for: bad) }
    }
    let covered = try #require(LabelNavigation(metadata: metadata(cursor: .init(x: 240, y: 150)), frame: frame))
    #expect(throws: VisualComputerUseError.self) { try covered.point(for: [match]) }
}

@Test func secondScaleCannotSubstituteAnotherLabelOrResolveDuplicates() {
    let box = CGRect(x: 0.10, y: 0.80, width: 0.12, height: 0.05)
    let weak = LabelNavigation.Match(box: box, confidence: 0.5)
    let strong = LabelNavigation.Match(box: box.offsetBy(dx: 0.005, dy: 0), confidence: 1)
    let shifted = LabelNavigation.Match(box: box.offsetBy(dx: 0, dy: -0.05), confidence: 1)
    #expect(LabelNavigation.corroborate(weak, with: [strong]).count == 1)
    for matches in [[], [strong, weak], [strong, shifted], [weak], [shifted]] {
        #expect(LabelNavigation.corroborate(weak, with: matches).isEmpty)
    }
}

@Test func changedWindowDuringLabelRecognitionNeverPostsAClick() async throws {
    let initial = try fixture()
    let reference = try #require(LabelNavigation(metadata: metadata(), frame: initial))
    _ = try reference.verifiedWindow(in: initial, display: screen)
    let changed = try fixture(changeAt: 600)
    var posts = 0
    await #expect(throws: VisualComputerUseError.self) {
        try await ResponseMonitor.run(minimumMS: 250, rawFrame: { changed }, validate: { frame in
            _ = try reference.verifiedWindow(in: frame, display: screen)
        }, perform: { posts += 1 })
    }
    #expect(posts == 0)
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["COMPUTER_USE_BENCHMARK"] == "1"))
func benchmarkLocalLabelNavigation() async throws {
    // Real Vision recognition on generated images only. No window access or posted input.
    for label in ["Plugins", "插件目录", "Settings", "设置"] {
        let image = try fixture(label)
        let start = ContinuousClock.now
        let reference = try #require(LabelNavigation(metadata: metadata(), frame: image))
        let patch = try reference.verifiedWindow(in: image, display: screen)
        let matches = try await LabelNavigation.recognize(label, in: patch)
        let point = try reference.point(for: matches)
        #expect((-745 ... -655).contains(point.x) && (-150 ... -120).contains(point.y))
        _ = try reference.verifiedWindow(in: image, display: screen)
        print("Verified \(label) locally in \(start.duration(to: .now))")
    }
}
