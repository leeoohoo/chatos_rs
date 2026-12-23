@preconcurrency import CoreGraphics
import CoreText
import Foundation
import MCP
import Testing
@testable import VisualComputerUseMCP

private let bounds = RectDTO(x: 0, y: 0, width: 640, height: 480)
private let display = DisplayDTO(id: 8, isMain: true, frame: bounds, nativePixelWidth: 640,
    nativePixelHeight: 480, nativePixelsPerPointX: 1, nativePixelsPerPointY: 1)
private let pointer = PointDTO(x: 550, y: 430)

private func app(_ id: UInt32 = 21) -> ActiveApplicationDTO {
    .init(name: "Fixture", bundleIdentifier: nil, processIdentifier: 1, windowID: id,
          windowFrame: bounds, windowSharingDisabled: false, windowTitle: nil)
}

private func target(_ count: Int = 0, id: UInt32 = 21, input: UInt64 = 0) -> ObservedDesktop {
    .init(app: app(id), displays: [display], revision: .init(session: 0, input: input, pointer: UInt64(count)))
}

private func metadata() -> ObservationDTO {
    .init(observationID: "recent", coordinateSystem: "global", activeApplication: app(),
        globalDesktopBounds: bounds, selectedDisplay: display, displays: [display], captureRegionGlobal: bounds,
        virtualCursorGlobal: pointer, cursorScreenshotPixel: pointer, virtualCursorIsInCaptureRegion: true,
        cursorVisualization: "reticle", screenshotPixelWidth: 640, screenshotPixelHeight: 480,
        globalPointsPerScreenshotPixelX: 1, globalPointsPerScreenshotPixelY: 1, imageFormat: "jpeg",
        encodedByteCount: 1, cursorMarkerIncluded: true, capturedAt: "", frameCounts: .init(), visualResponse: nil)
}

private func paint(_ page: Int, label: String? = nil, dot: Bool = false) throws -> CGImage {
    let ctx = try #require(CGContext(data: nil, width: 640, height: 480, bitsPerComponent: 8, bytesPerRow: 0,
        space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
    ctx.setFillColor(gray: 1 - CGFloat(page) * 0.16, alpha: 1)
    ctx.fill(CGRect(x: 0, y: 0, width: 640, height: 480))
    if dot {
        ctx.setFillColor(gray: 0, alpha: 1)
        ctx.fill(CGRect(x: 420, y: 365, width: 1, height: 1))
    }
    if let label {
        let family = label.utf8.allSatisfy { $0 < 128 } ? "Helvetica" : "PingFangSC-Regular"
        let text = NSAttributedString(string: label, attributes: [
            NSAttributedString.Key(kCTFontAttributeName as String): CTFontCreateWithName(family as CFString, 32, nil),
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): CGColor(gray: 0, alpha: 1)
        ])
        ctx.textPosition = CGPoint(x: 35, y: 400 - page * 100)
        CTLineDraw(CTLineCreateWithAttributedString(text), ctx)
    }
    return try #require(ctx.makeImage())
}

private let navigation: [String: Value] = [
    "observation_id": "recent", "navigation_labels": ["Plugins", "Versions", "Details"],
    "expect_text": "Release notes", "stop_on_text": "Session expired"
]
private let scrolling: [String: Value] = [
    "observation_id": "recent", "scroll_y": -350, "expect_text": "Release notes", "stop_on_text": "Session expired"
]

/// Generated pixels, fake event counters and a virtual clock. No desktop access.
private final class Scenario {
    let pages: [CGImage]
    var actions: [VisualSteps.Action] = []
    var hits: [PointDTO] = []
    var scans = 0
    var frames = 0
    var locations: [String] = []
    var aimTimes: [Int] = []
    var locateDelay = 0
    var dispatchTimes: [Int] = []
    var ackDelay = 0
    var interferenceAt: Int?
    var lastFrame: CGImage?
    var ms = 0
    var screen: (Int, Int) -> Int = { count, _ in count }
    var revision: (Int) -> ObservedDesktop = { target($0) }
    var text: (Int, Int) throws -> [String] = { index, _ in
        [["Plugins"], ["Versions"], ["Details"], ["Release notes"]][index]
    }
    var delay = 0
    var changedWhileAiming = false
    var changeAfterScan = false
    var rejectHit = false
    var cancel = false
    var eventError = false

    init() throws {
        pages = try (0...4).map { try paint($0) } + [try paint(0, dot: true)]
    }

    func run(_ args: [String: Value] = navigation) async throws -> VisualSteps.Result {
        let start = ContinuousClock.now
        var aimed = false
        var refresh = false
        let reference = try #require(LabelNavigation(metadata: metadata(), frame: pages[0]))
        return try await VisualSteps(args).run(
            reference: reference, display: display, region: bounds, original: target(), cursor: pointer,
            rawFrame: {
                self.frames += 1
                let frame: CGImage
                if aimed && self.changedWhileAiming {
                    frame = self.pages[5]
                } else if self.changeAfterScan && !self.actions.isEmpty {
                    refresh.toggle()
                    frame = self.pages[refresh ? 1 : 4]
                } else {
                    frame = self.pages[self.screen(self.actions.count, self.ms)]
                }
                self.lastFrame = frame
                return frame
            },
            desktop: {
                if let point = $0 {
                    if self.rejectHit { throw LabelNavigation.unavailable }
                    self.hits.append(point)
                }
                if let time = self.interferenceAt, self.ms >= time { return target(self.actions.count, input: 1) }
                if let sent = self.dispatchTimes.last, self.ms - sent < self.ackDelay {
                    return target(self.actions.count - 1)
                }
                return self.revision(self.actions.count)
            },
            aim: { _ in self.aimTimes.append(self.ms); aimed = true },
            send: { action in
                if self.eventError { throw LabelNavigation.unavailable }
                self.dispatchTimes.append(self.ms)
                self.actions.append(action)
            },
            lines: { _, _ in
                self.scans += 1
                self.ms += self.delay
                return try self.text(self.actions.count, self.ms)
            },
            locate: { label, _, _ in
                self.locations.append(label)
                self.ms += self.locateDelay
                let index = try #require(["Plugins", "Versions", "Details"].firstIndex(of: label))
                return [.init(box: CGRect(x: 0.05, y: 0.8 - 0.2 * Double(index), width: 0.15, height: 0.06), confidence: 1)]
            },
            now: { start + .milliseconds(self.ms) },
            sleep: {
                if self.cancel { throw CancellationError() }
                self.ms += $0
            }
        )
    }
}

@Test func visualStepSchemaAllowsOnlyBoundedNavigationOrScroll() throws {
    let tool = try #require(MCPService.tools.first { $0.name == "run_visual_steps" })
    #expect(tool.inputSchema.objectValue?["additionalProperties"] == false)
    #expect(try VisualSteps(navigation).route == .navigate(["Plugins", "Versions", "Details"]))
    #expect(try VisualSteps(scrolling).route == .scroll(-350, limit: 3))
    let invalid: [[String: Value]] = [
        ["observation_id": ""], ["expect_text": "Plugins"], ["stop_on_text": "Release notes"],
        ["navigation_labels": []], ["navigation_labels": ["Home", "Home"]], ["navigation_labels": [1]],
        ["navigation_labels": ["Home", "插件"]], ["navigation_labels": ["Home", "Delete"]],
        ["navigation_labels": ["Home", "Projects", "History", "Files", "Notes"]],
        ["expect_text": "Loading..."], ["keys": ["return"]], ["text": "example"], ["x": 90], ["scroll_y": -100], ["max_scrolls": 2],
        ["capture_after": false], ["expect_text": "yes\nno"], ["stop_on_text": "Versions"]
    ]
    for change in invalid {
        #expect(throws: VisualComputerUseError.self) {
            try VisualSteps(navigation.merging(change) { _, new in new })
        }
    }
    for change: [String: Value] in [["scroll_y": 79], ["scroll_y": -501], ["max_scrolls": 0],
                                    ["max_scrolls": 6], ["scroll_y": "200"], ["scroll_y": 0]] {
        #expect(throws: VisualComputerUseError.self) {
            try VisualSteps(scrolling.merging(change) { _, new in new })
        }
    }
}

@Test func threeVerifiedNavigationsUseOneCallAndOnlyTheLastImage() async throws {
    let test = try Scenario()
    let result = try await test.run()
    #expect(result.report == .init(reason: .verified, actionsPosted: 3, elapsedMS: 750))
    #expect(test.scans == 7)
    #expect(test.frames == 13)
    #expect(test.hits.count == 3)
    #expect(test.actions == test.hits.map(VisualSteps.Action.click))
    #expect(result.frame === test.pages[3])
    var info = metadata()
    info.visualSteps = result.report
    info.visualStepsReady = true
    #expect(info.modelSummary.contains("visualSteps=verified actionsPosted=3"))
    #expect(info.modelSummary.contains("visualStepsReady=true"))
    #expect(!info.modelSummary.contains("Release notes"))
}

@Test func scrollSearchStopsAtFirstMatchOrBoundary() async throws {
    let test = try Scenario()
    test.text = { n, _ in n == 2 ? ["Release notes"] : ["Row \(n)"] }
    let result = try await test.run(scrolling)
    #expect(result.report.reason == .verified)
    #expect(test.actions == [.scroll(pointer, -350), .scroll(pointer, -350)])
    let end = try Scenario()
    end.screen = { _, _ in 0 }
    end.text = { _, _ in ["No change"] }
    #expect(try await end.run(scrolling).report.reason == .unchanged)
    #expect(end.actions.count == 1)
    let limit = try Scenario()
    limit.text = { n, _ in ["Row \(n)"] }
    #expect(try await limit.run(scrolling).report.reason == .limit)
    #expect(limit.actions.count == 3)
    let loader = try Scenario()
    loader.text = { n, _ in n == 0 ? ["Row 1"] : ["加载中…", "Release notes"] }
    #expect(try await loader.run(scrolling).report.reason == .timeout)
    #expect(loader.actions.count == 1)
    let blank = try Scenario()
    blank.text = { _, _ in [] }
    #expect(try await blank.run(scrolling).report.reason == .timeout)
    #expect(blank.actions.count == 1)
}

@Test func goalAlreadyInViewRequiresTwoChecksAndNoAction() async throws {
    for args in [navigation, scrolling] {
        let test = try Scenario()
        test.text = { _, _ in ["Release notes"] }
        #expect(try await test.run(args).report.reason == .verified)
        #expect(test.scans == 2 && test.actions.isEmpty)
    }
}

@Test func ambiguityAndErrorLinesOverrideSuccess() async throws {
    for lines in [["Plugins", "Plugins"], ["Unexpected link"]] {
        let mismatch = try Scenario()
        mismatch.text = { _, _ in lines }
        #expect(try await mismatch.run().report.reason == .ambiguous)
        #expect(mismatch.hits.isEmpty && mismatch.actions.isEmpty)
    }
    let expanded = try Scenario()
    expanded.text = { _, _ in ["Plugins", "Versions"] }
    #expect(try await expanded.run().report.reason == .ambiguous)
    #expect(expanded.actions.isEmpty)
    let duplicate = try Scenario()
    duplicate.text = { n, _ in n == 0 ? ["Plugins"] : ["Versions", "Versions"] }
    #expect(try await duplicate.run().report.reason == .ambiguous)
    #expect(duplicate.actions.count == 1)
    let blocked = try Scenario()
    blocked.text = { n, _ in n == 0 ? [] : ["Release notes", "Session expired"] }
    #expect(try await blocked.run(scrolling).report.reason == .stopText)
    #expect(blocked.actions.count == 1)
}

@Test func stalePixelsAndRecognitionFailuresNeverAdvance() async throws {
    let changed = try Scenario()
    changed.changedWhileAiming = true
    #expect(try await changed.run().report.reason == .interrupted)
    #expect(changed.actions.isEmpty)
    let stale = try Scenario()
    stale.changeAfterScan = true
    let stopped = try await stale.run()
    #expect(stopped.report.reason == .timeout && stopped.frame === stale.lastFrame)
    #expect(stale.actions.count == 1)
    let failed = try Scenario()
    failed.text = { n, _ in
        if n > 0 { throw LabelNavigation.unavailable }
        return ["Plugins"]
    }
    #expect(try await failed.run().report.reason == .recognitionUnavailable)
    #expect(failed.actions.count == 1)
}

@Test func interruptedWindowOrInputCannotContinueLocalRun() async throws {
    for bad in [target(1, id: 22), target(1, input: 1), target(2)] {
        let test = try Scenario()
        test.revision = { n in n == 0 ? target() : bad }
        await #expect(throws: VisualComputerUseError.self) { try await test.run() }
        #expect(test.actions.count == 1)
    }
    let lag = try Scenario()
    lag.revision = { _ in target() }
    #expect(try await lag.run().report.reason == .timeout)
    #expect(lag.actions.count == 1)
    let cancelled = try Scenario()
    cancelled.cancel = true
    await #expect(throws: CancellationError.self) { try await cancelled.run() }
    #expect(cancelled.actions.count == 1)
    for reject in [true, false] {
        let test = try Scenario()
        test.rejectHit = reject
        test.eventError = !reject
        await #expect(throws: VisualComputerUseError.self) { try await test.run() }
        #expect(test.actions.isEmpty)
    }
}

@Test func slowLoaderAndRecognitionUseElapsedTimeWithoutBlindRetry() async throws {
    let test = try Scenario()
    test.text = { n, ms in
        if n == 0 { return ["Plugins"] }
        if ms < 1250 { return ["Loading"] }
        return [["Plugins"], ["Versions"], ["Details"], ["Release notes"]][n]
    }
    let result = try await test.run()
    #expect(result.report.reason == .verified && result.report.elapsedMS >= 1850)
    #expect(test.actions.count == 3)
    let expired = try Scenario()
    expired.delay = 12001
    #expect(try await expired.run().report.reason == .timeout)
    #expect(expired.actions.isEmpty)
}

@Test func visualCadenceBacksOffAndResetsWhenPixelsChange() throws {
    var cadence = AdaptiveCadence()
    let first = try ScreenSample(paint(0))
    let second = try ScreenSample(paint(1))
    let delays = (0..<5).map { _ in cadence.next(first) }
    #expect(delays == [60, 100, 160, 240, 240])
    #expect(cadence.next(second) == 60)
    var monitor = ResponseMonitor(baseline: first, minimumMS: 250)
    var pixelCadence = AdaptiveCadence()
    #expect(monitor.observe(first, elapsedMS: 150) == nil)
    #expect(monitor.nextInterval(first, cadence: &pixelCadence) == 60)
    #expect(monitor.observe(first, elapsedMS: 210) == nil)
    #expect(monitor.nextInterval(first, cadence: &pixelCadence) == 100)
    #expect(monitor.observe(second, elapsedMS: 310) == nil)
    #expect(monitor.nextInterval(second, cadence: &pixelCadence) == 50)
    #expect(monitor.observe(second, elapsedMS: 360) == nil)
    #expect(monitor.observe(second, elapsedMS: 410)?.state == .changedStable)
    var wait = VisualStepWait(baseline: first, scroll: false)
    for ms in [110, 180, 205] {
        let result = wait.check(second, digest: 2, elapsed: ms + 200, sampledAt: ms, matches: 1, stop: false,
                                loading: false, eventObserved: true, newContent: true)
        #expect(result != .verifyFinalFrame)
    }
}

@Test func fieldVerificationRequiresOneObservedVisibleSingleLine() throws {
    let args: [String: Value] = [
        "text": "Report  A2", "verify_field": true, "observation_id": "recent",
        "region": ["x": 20, "y": 20, "width": 240, "height": 40]
    ]
    let expected = try #require(try MCPService.fieldExpectation(args, target: target(), observedRegion: bounds))
    #expect(try expected.recognizes(["Report  A2"]))
    #expect(try !expected.recognizes([]))
    for wrong in ["report  A2", "Report  A", "Report A2", "Report  A2 ", "XReport  A2", "Report  Ａ2"] {
        #expect(try !expected.recognizes([wrong]))
    }
    #expect(throws: VisualComputerUseError.self) { try expected.recognizes(["Report  A2", "Report  A2"]) }
    #expect(throws: VisualComputerUseError.self) {
        try MCPService.fieldExpectation(args, target: target(), observedRegion: .init(x: 0, y: 0, width: 240, height: 80))
    }
    let invalid: [[String: Value]] = [
        ["capture_after": false], ["wait_for_text": "Done"], ["observation_id": ""], ["text": "abc\tdef"],
        ["text": "abc\r\n"], ["text": " abc"], ["text": "abc "], ["text": "a"], ["text": "a\u{0}b"], ["text": "a\u{F700}"],
        ["region": ["x": 0, "y": 0, "width": 300, "height": 300]],
        ["region": ["x": 500, "y": 0, "width": 300, "height": 50]]
    ]
    for change in invalid {
        #expect(throws: VisualComputerUseError.self) {
            try MCPService.fieldExpectation(args.merging(change) { _, new in new }, target: target(), observedRegion: bounds)
        }
    }
    for tool in MCPService.tools {
        let allowed = tool.inputSchema.objectValue?["properties"]?.objectValue?["verify_field"] != nil
        #expect(allowed == (tool.name == "type_text"))
    }
}

@Test func stableWrongFieldNeverCountsAsVerified() throws {
    let empty = try ScreenSample(paint(0))
    let wrong = try ScreenSample(paint(1))
    var monitor = TextResponseMonitor(minimumMS: 80, baseline: empty)
    for ms in [100, 200, 500, 800, 1200, 2400] {
        #expect(monitor.observe(wrong, visible: false, elapsedMS: ms) == nil)
    }
    let result = try #require(monitor.observe(wrong, visible: false, elapsedMS: 3100)?.asFieldResult())
    #expect(result.state == .fieldUnconfirmed && result.guidance.contains("Do not retype"))
    let stable = VisualResponse(state: .changedStable, samples: 3, elapsedMS: 200)
    #expect(stable.asFieldResult().state == .fieldUnconfirmed)
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["COMPUTER_USE_TEST_VISION_STEPS"] == "1"))
func syntheticLocalNavigationAndFieldWithSystemOCR() async throws {
    let pages = try ["Plugins", "Versions", "Details", "Release notes"].enumerated().map {
        try paint($0.offset, label: $0.element)
    }
    let reference = try #require(LabelNavigation(metadata: metadata(), frame: pages[0]))
    var posted = 0
    let plan = try VisualSteps(navigation)
    let run = try await plan.run(
        reference: reference, display: display, region: bounds, original: target(), cursor: pointer,
        rawFrame: { pages[posted] }, desktop: { _ in target(posted) },
        aim: { _ in try await Task.sleep(for: .milliseconds(60)) },
        send: { _ in posted += 1 }
    )
    print("Synthetic local route: \(run.report.guidance)")
    #expect(run.report.reason == .verified && posted == 3)
    let chinesePages = try ["插件", "插件目录", "可用插件"].enumerated().map {
        try paint($0.offset, label: $0.element)
    }
    let chineseAnchor = try #require(LabelNavigation(metadata: metadata(), frame: chinesePages[0]))
    let chinese = try VisualSteps([
        "observation_id": "recent", "navigation_labels": ["插件", "插件目录"], "expect_text": "可用插件"
    ])
    var taps = 0
    let submenu = try await chinese.run(
        reference: chineseAnchor, display: display, region: bounds, original: target(), cursor: pointer,
        rawFrame: { chinesePages[taps] }, desktop: { _ in target(taps) },
        aim: { _ in try await Task.sleep(for: .milliseconds(60)) }, send: { _ in taps += 1 }
    )
    print("Synthetic Chinese route: \(submenu.report.guidance)")
    #expect(submenu.report.reason == .verified && taps == 2)
    let field = try TextExpectation(field: "Release notes")
    let rect = CGRect(x: 10, y: 20, width: 400, height: 80)
    let empty = try #require(paint(0).cropping(to: rect))
    let value = try #require(paint(0, label: "Release notes").cropping(to: rect))
    let wrong = try #require(paint(0, label: "Release note").cropping(to: rect))
    #expect(try await !field.isVisible(in: wrong))
    await #expect(throws: VisualComputerUseError.self) {
        try await ResponseMonitor.run(minimumMS: 80, rawFrame: { wrong }, recognize: field.isVisible(in:),
            fieldOccupied: field.fieldOccupied(in:), perform: { Issue.record("Wrote into an occupied field") })
    }
    var typed = 0
    let (_, response) = try await ResponseMonitor.run(
        minimumMS: 80, rawFrame: { typed == 0 ? empty : value }, recognize: field.isVisible(in:),
        fieldOccupied: field.fieldOccupied(in:), perform: { typed += 1 }
    )
    print("Synthetic field: \(response.asFieldResult().state.rawValue), \(response.samples) checks in \(response.elapsedMS) ms after input")
    #expect(response.asFieldResult().state == .fieldVisible && typed == 1)
}

@Test func staleStepRequestIsRejectedBeforeCaptureAndDoesNotExposeItsGoal() async throws {
    let service = MCPService()
    let response = await service.call(name: "run_visual_steps", arguments: navigation)
    #expect(response.isError == true)
    let body = try JSONEncoder().encode(response)
    let message = String(decoding: body, as: UTF8.self)
    #expect(message.contains("Stale observation_id"))
    #expect(!message.contains("Release notes"))
    #expect(!message.contains("Session expired"))
}

@Test func delayedInputCountersDoNotRepeatScreenshotsOrAuthorizeEarlyClicks() async throws {
    let scenario = try Scenario()
    scenario.ackDelay = 400
    let result = try await scenario.run()
    #expect(result.report.reason == .verified)
    #expect(scenario.dispatchTimes == [0, 400, 800])
    #expect(result.report.elapsedMS == 1200)
    #expect(scenario.frames == 13 && scenario.scans == 7)
    let interrupted = try Scenario()
    interrupted.ackDelay = 400
    interrupted.interferenceAt = 320
    await #expect(throws: VisualComputerUseError.self) { try await interrupted.run() }
    #expect(interrupted.actions.count == 1)
    #expect(interrupted.ms < 400)
}

@Test func negativeFramesSkipOnlyIdenticalMissesAndNeverReleaseInput() async throws {
    let scenario = try Scenario()
    scenario.screen = { n, ms in n == 1 && ms < 900 ? 4 : n }
    scenario.text = { n, ms in
        if n == 1 && ms < 900 { return ["Loading"] }
        return [["Plugins"], ["Versions"], ["Details"], ["Release notes"]][n]
    }
    let result = try await scenario.run()
    #expect(result.report.reason == .verified)
    #expect(scenario.dispatchTimes[1] >= 1000)
    #expect(scenario.scans == 9) // 1 preflight, 2 loader scans and 2 independent reads per click
    #expect(scenario.frames > 13)
    #expect(result.frame === scenario.lastFrame)
}

@Test func changeAfterConfirmationBlocksTheNextClick() async throws {
    let scenario = try Scenario()
    var visits = 0
    scenario.screen = { n, _ in
        if n == 1 { visits += 1 }
        return visits >= 4 ? 4 : n
    }
    let result = try await scenario.run()
    #expect(result.report.reason == .interrupted)
    #expect(scenario.actions.count == 1)
}

@Test func labelLocationOverlapsWaitingButCannotMoveTheCursorBeforeConfirmation() async throws {
    let scenario = try Scenario()
    scenario.locateDelay = 80
    let result = try await scenario.run()
    #expect(result.report.reason == .verified)
    #expect(scenario.locations == ["Plugins", "Versions", "Details"])
    #expect(scenario.aimTimes == [80, 330, 580])
    #expect(result.report.elapsedMS == 830)
    let flash = try Scenario()
    flash.ackDelay = 370
    flash.screen = { n, ms in ms >= 175 ? 4 : n }
    flash.text = { n, ms in
        if ms >= 175 { return ["Versions", "Session expired"] }
        return n == 0 ? ["Plugins"] : ["Versions"]
    }
    #expect(try await flash.run().report.reason == .stopText)
    #expect(flash.locations == ["Plugins", "Versions"])
    #expect(flash.aimTimes == [0])
    #expect(flash.actions.count == 1)
}

@Test func tentativeLabelIsDiscardedWhenItsPixelsChange() async throws {
    let scenario = try Scenario()
    scenario.screen = { n, ms in n == 1 && ms >= 190 ? 4 : n }
    let result = try await scenario.run()
    #expect(result.report.reason == .verified)
    #expect(scenario.locations == ["Plugins", "Versions", "Versions", "Details"])
    #expect(scenario.aimTimes[1] >= 350)
    #expect(scenario.actions.count == 3)
}

@Test func changeDuringFinalOCRRequiresTwoNewReadings() async throws {
    let scenario = try Scenario()
    var samples = 0
    scenario.screen = { n, _ in
        guard n == 1 else { return n }
        samples += 1
        return samples >= 3 ? 4 : n
    }
    let result = try await scenario.run()
    #expect(result.report.reason == .verified)
    #expect(scenario.scans == 9)
    #expect(scenario.locations == ["Plugins", "Versions", "Versions", "Details"])
    #expect(scenario.actions.count == 3)
}
