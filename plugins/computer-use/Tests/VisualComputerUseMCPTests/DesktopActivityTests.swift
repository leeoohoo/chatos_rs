import AppKit
import Foundation
import Testing
@testable import VisualComputerUseMCP

@Test func onlyVisualAndInputToolsShowActivity() {
    #expect(DesktopActivity(tool: "observe_screen") == .observing)
    for tool in ["move_mouse", "click", "scroll", "type_text", "enter_file_path", "select_file", "run_visual_steps", "key_press", "activate_application"] {
        #expect(DesktopActivity(tool: tool) == .operating)
    }
    for tool in ["active_application", "list_shortcuts", "check_permissions", "request_permissions"] {
        #expect(DesktopActivity(tool: tool) == nil)
    }
    #expect(DesktopActivity.waiting.title(chinese: true) == "AI 等待中")
}

@Test func desktopStaysOccupiedBetweenCallsUntilSessionEnds() {
    let start = ContinuousClock.now
    var session = DesktopActivitySession()
    #expect(session.activity(at: start) == nil)
    session.begin(.observing)
    #expect(session.activity(at: start) == .observing)
    let waiting = session.finishTool(at: start)
    #expect(waiting == start + .milliseconds(1200))
    #expect(session.activity(at: waiting - .milliseconds(1)) == .observing)
    for instant in [waiting, start + .seconds(30), start + .seconds(180)] {
        #expect(session.activity(at: instant) == .waiting)
    }
    session.begin(.operating)
    #expect(session.activity(at: start + .seconds(181)) == .operating)
    session.end()
    #expect(session.activity(at: start + .seconds(181)) == nil)
}

@Test func previousWaitingDeadlineCannotReplaceANewActionOrReviveAnEndedSession() {
    let start = ContinuousClock.now
    var session = DesktopActivitySession()
    session.begin(.observing)
    let first = session.finishTool(at: start)
    session.begin(.operating)
    #expect(session.activity(at: first) == .operating)
    let second = session.finishTool(at: first)
    session.end()
    #expect(session.activity(at: second) == nil)
}

@Test func badgeRespectsMenuBarAndStepsAwayFromTheHotspot() {
    let bounds = CGRect(x: 0, y: 0, width: 1280, height: 800)
    let center = DesktopActivity.badgeFrame(in: bounds, topInset: 38, cursor: .zero)
    #expect(DesktopActivity.badgeFrame(in: bounds, topInset: 38, cursor: nil) == center)
    #expect(center.maxY < 800 - 38)
    #expect(center.size == CGSize(width: 158, height: 32))
    #expect(center.midX == bounds.midX)
    for x in [center.minX, center.midX, center.maxX] {
        let cursor = CGPoint(x: x, y: center.midY)
        let lower = DesktopActivity.badgeFrame(in: bounds, topInset: 38, cursor: cursor)
        #expect(bounds.contains(lower))
        #expect(lower.midX == center.midX)
        #expect(lower.maxY < center.minY)
        #expect(!lower.insetBy(dx: -30, dy: -30).contains(cursor))
    }
}

@Test @MainActor func activityBadgeKeepsItsDarkBackgroundAcrossStates() throws {
    _ = NSApplication.shared
    for activity in [DesktopActivity.observing, .operating, .waiting] {
        let image = activity.badgeImage(chinese: true)
        let data = try #require(image.tiffRepresentation)
        let bitmap = try #require(NSBitmapImageRep(data: data))
        // Sample the left padding, clear of the colored dot and text at any display scale.
        let padding = try #require(bitmap.colorAt(x: bitmap.pixelsWide / 20, y: bitmap.pixelsHigh / 2))
        let color = try #require(padding.usingColorSpace(.sRGB))
        #expect(color.alphaComponent > 0.9)
        #expect(max(color.redComponent, color.greenComponent, color.blueComponent) < 0.2)
        #expect(bitmap.colorAt(x: 0, y: 0)?.alphaComponent == 0)
    }
}

@Test @MainActor func activityPanelIsPassiveAndExcludedFromCapture() {
    _ = NSApplication.shared
    let panel = DesktopOverlayPanel(frame: CGRect(origin: .zero, size: DesktopActivity.badgeSize), floating: true)
    defer { panel.close() }
    #expect(panel.isFloatingPanel)
    #expect(!panel.hidesOnDeactivate)
    #expect(panel.styleMask.contains(.nonactivatingPanel))
    #expect(!panel.canBecomeKey)
    #expect(!panel.canBecomeMain)
    #expect(panel.ignoresMouseEvents)
    #expect(panel.sharingType == .none)
    #expect(panel.collectionBehavior.contains([.canJoinAllSpaces, .fullScreenAuxiliary, .canJoinAllApplications]))
}

@Test func unusedStreamsBackOffWithoutPostponingTheNextProbe() {
    let rect = RectDTO(x: 0, y: 0, width: 1280, height: 720)
    let display = DisplayDTO(id: 1, isMain: true, frame: rect, nativePixelWidth: 1280,
        nativePixelHeight: 720, nativePixelsPerPointX: 1, nativePixelsPerPointY: 1)
    var policy = StreamPolicy()
    let start = ContinuousClock.now
    func shouldTry(_ region: RectDTO, _ elapsed: Int) -> Bool {
        policy.shouldTry(display: display, region: region, now: start + .seconds(elapsed))
    }
    let missed = FrameCounts(snapshots: 3, streamAttempted: true)
    let used = FrameCounts(streamed: 2, streamAttempted: true)
    for _ in 0..<2 {
        #expect(shouldTry(rect, 0))
        policy.record(missed, now: start)
    }
    for seconds in 1...14 {
        #expect(!shouldTry(rect, seconds))
        policy.record(FrameCounts(snapshots: 3), now: start + .seconds(seconds))
    }
    #expect(shouldTry(rect, 15))
    policy.record(used, now: start + .seconds(15))
    policy.record(missed, now: start + .seconds(16))
    #expect(shouldTry(rect, 17))
    policy.record(missed, now: start + .seconds(17))
    let crop = RectDTO(x: 0, y: 0, width: 300, height: 200)
    #expect(shouldTry(crop, 18))
}
