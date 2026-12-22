import CoreGraphics
import Foundation
import MCP
import Testing
@testable import VisualComputerUseMCP

private let bounds = RectDTO(x: -640, y: -100, width: 640, height: 400)
private let display = DisplayDTO(
    id: 5, isMain: false, frame: bounds, nativePixelWidth: 640, nativePixelHeight: 400,
    nativePixelsPerPointX: 1, nativePixelsPerPointY: 1
)
private let first = PointDTO(x: -400, y: 0)
private let second = PointDTO(x: -400, y: 200)

private func desktop(_ window: UInt32 = 19, shared: Bool? = true) -> ObservedDesktop {
    .init(app: app(window, shared: shared), displays: [display], revision: .init(session: 3, input: 9, pointer: 0))
}

private func app(_ window: UInt32 = 19, shared: Bool? = true) -> ActiveApplicationDTO {
    .init(name: "App", bundleIdentifier: nil, processIdentifier: 87, windowID: window,
          windowFrame: bounds, windowSharingDisabled: shared.map { !$0 }, windowTitle: nil)
}

private func frame(changed: Bool = false, blank: Bool = false) throws -> CGImage {
    let ctx = try #require(CGContext(data: nil, width: 640, height: 400, bitsPerComponent: 8,
        bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
    ctx.setFillColor(gray: 1, alpha: 1)
    ctx.fill(CGRect(x: 0, y: 0, width: 640, height: 400))
    if !blank {
        ctx.setFillColor(gray: 0, alpha: 1)
        // A label can change without touching the 40-point hotspot.
        ctx.fill(CGRect(x: changed ? 178 : 163, y: 294, width: 30, height: 12))
        ctx.fill(CGRect(x: 163, y: 94, width: 30, height: 12))
    }
    return try #require(ctx.makeImage())
}

private func target(_ point: PointDTO, _ image: CGImage) throws -> ClickTarget {
    try ClickTarget(frame: image, region: bounds, display: display, cursor: point, processID: 87)
}

@Test func navigationRequiresExplicitLatestSingleLeftClick() async throws {
    #expect(try NavigationClick.parse([:]) == nil)
    #expect(try NavigationClick.parse(["remember_navigation": false]) == nil)
    let request: [String: Value] = ["observation_id": "fresh", "navigation_target": .object(["x": -400, "y": 0])]
    #expect(try NavigationClick.parse(request) == .revisit(first))
    #expect(try NavigationClick.parse(["observation_id": "fresh", "remember_navigation": true]) == .remember)
    let invalid: [[String: Value]] = [
        ["button": "right"], ["count": 2], ["wait_for_text": "done"], ["remember_navigation": true],
        ["settle_ms": 0], ["observation_id": ""], ["navigation_target": .object(["x": 1])],
        ["navigation_target": .object(["x": 3, "y": .double(.infinity)])]
    ]
    for change in invalid {
        #expect(throws: VisualComputerUseError.self) {
            _ = try NavigationClick.parse(request.merging(change) { _, new in new })
        }
    }
    let rejected = await MCPService().call(name: "click", arguments: request)
    #expect(rejected.isError == true)
    guard case .text(let message, _, _) = rejected.content.first else {
        Issue.record("missing error")
        return
    }
    #expect(message.contains("Stale observation_id"))
}

@Test func navigationRejectsBlankChangedAndClippedLabels() throws {
    let a = try target(first, frame())
    let other = try target(first, frame(changed: true))
    #expect(a.matches(other))
    #expect(!a.matchesNavigation(other))
    #expect(try a.matchesNavigation(target(first, frame())))
    #expect(try target(first, frame(blank: true)).signature == nil)
    #expect(try target(.init(x: -639, y: 0), frame()).signature == nil)
}

@Test func navigationOffersAreVerifiedBoundedAndSingleUse() throws {
    var history = NavigationHistory()
    let image = try frame()
    let start = ContinuousClock.now
    func register(_ point: PointDTO, result: CGImage, at seconds: Int = 0,
                  current: ObservedDesktop = desktop(), state: VisualResponse.State = .changedStable) throws -> [PointDTO]? {
        history.finish(
            mode: .remember, target: try target(point, image), original: desktop(), current: current,
            response: state, frame: result, region: bounds, display: display, now: start + .seconds(seconds)
        )
    }
    #expect(try register(first, result: image) == nil)
    #expect(try register(second, result: frame(changed: true)) == nil)
    #expect(throws: VisualComputerUseError.self) { try history.take(first) }
    #expect(try register(second, result: image) == [first])
    #expect(try history.take(first, now: start + .seconds(119)).cursor == first)
    #expect(throws: VisualComputerUseError.self) { try history.take(first) }
    #expect(try register(second, result: image) == [first])
    #expect(throws: VisualComputerUseError.self) { try history.take(first, now: start + .seconds(120)) }
    #expect(try register(second, result: image, at: 121) == nil)
    #expect(try register(first, result: image, current: desktop(20)) == nil)
    #expect(try register(second, result: image, state: .unstable) == nil)
    #expect(try register(first, result: image, current: desktop(shared: false)) == nil)
    #expect(throws: VisualComputerUseError.self) { try history.take(first) }
}

@Test func navigationChecksActualReceivingWindowOnOffsetScreens() {
    let p = PointDTO(x: -400, y: -50)
    func accepts(_ application: ActiveApplicationDTO, hit: Int) -> Bool {
        ComputerController.navigationHit(p, app: application, primaryHeight: 900) { point in
            #expect(point.x == -400 && point.y == 950)
            return hit
        }
    }
    #expect(accepts(app(), hit: 19))
    #expect(!accepts(app(), hit: 0))
    #expect(!accepts(app(), hit: 88))
    #expect(!accepts(app(shared: false), hit: 19))
    #expect(!accepts(app(shared: nil), hit: 19))
}

@Test func aLateClickCountRequiresAnotherFreshFrameAndNeverForgivesExtraInput() throws {
    let original = DesktopRevision(session: 1, input: 2, pointer: 3)
    let expected = DesktopRevision(session: 1, input: 2, pointer: 4)
    #expect(expected.followsSingleClick(from: original))
    for mismatch in [original, .init(session: 2, input: 2, pointer: 4),
                     .init(session: 1, input: 3, pointer: 4), .init(session: 1, input: 2, pointer: 5)] {
        #expect(!mismatch.followsSingleClick(from: original))
    }
    let before = try ScreenSample(frame())
    let changed = try ScreenSample(frame(changed: true))
    var monitor = ResponseMonitor(baseline: before, minimumMS: 250)
    #expect(monitor.observe(changed, elapsedMS: 200, frameReady: false) == nil)
    #expect(monitor.observe(changed, elapsedMS: 300, frameReady: false) == nil)
    var missing = monitor
    #expect(monitor.observe(changed, elapsedMS: 400, frameReady: true)?.state == .changedStable)
    #expect(missing.observe(changed, elapsedMS: 650, frameReady: false)?.state == .unstable)
}

@Test func tenVerifiedAlternationsNeedOnlyTwoExplicitMoves() throws {
    var history = NavigationHistory()
    var offers: [PointDTO] = []
    var moves = 0
    let image = try frame()
    for index in 0..<10 {
        let point = index.isMultiple(of: 2) ? first : second
        let mode: NavigationClick
        let verified: ClickTarget
        if offers.contains(point) {
            mode = .revisit(point)
            verified = try history.take(point)
        } else {
            moves += 1
            mode = .remember
            history.clearOffers()
            verified = try target(point, image)
        }
        #expect(try verified.matchesNavigation(target(point, image)))
        offers = history.finish(
            mode: mode, target: verified, original: desktop(), current: desktop(), response: .changedStable,
            frame: image, region: bounds, display: display
        ) ?? []
        #expect(!offers.contains(point))
    }
    #expect(moves == 2)
}
