import CoreGraphics
import Foundation
import MCP
import Testing
import os
@testable import VisualComputerUseMCP

private final class TestStream: IdleStream {
    let closed = OSAllocatedUnfairLock(initialState: 0)
    var usable: Bool { closed.withLock { $0 == 0 } }
    func close() { closed.withLock { $0 += 1 } }
}

private let original = DesktopRevision(session: 3, input: 4, pointer: 5)
private let frame = RectDTO(x: -640, y: 0, width: 640, height: 400)
private let display = DisplayDTO(id: 7, isMain: true, frame: frame, nativePixelWidth: 1280,
                                nativePixelHeight: 800, nativePixelsPerPointX: 2, nativePixelsPerPointY: 2)

private func key(width: Int = 1280, exclusions: [UInt32] = [12], region: RectDTO = frame) -> CaptureKey {
    CaptureKey(display: display, region: region, width: width, height: 800, exclusions: exclusions)
}

private func fixture(_ popup: Bool = false) throws -> CGImage {
    let ctx = try #require(CGContext(data: nil, width: 640, height: 400, bitsPerComponent: 8,
        bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
    ctx.setFillColor(gray: 1, alpha: 1)
    ctx.fill(CGRect(x: 0, y: 0, width: 640, height: 400))
    if popup {
        ctx.setFillColor(gray: 0, alpha: 1)
        ctx.fill(CGRect(x: 200, y: 100, width: 240, height: 200))
    }
    return try #require(ctx.makeImage())
}

private func desktop(hidden: Bool? = false, window: UInt32 = 21) -> ObservedDesktop {
    .init(app: .init(name: nil, bundleIdentifier: nil, processIdentifier: 11, windowID: window,
                     windowFrame: frame, windowSharingDisabled: hidden, windowTitle: nil),
          displays: [display], revision: original)
}

@Test func idleCaptureExpiresAndTransfersOwnershipWithoutClosingActiveCalls() async throws {
    let view = try ScreenSample(fixture())
    let hold = IdleCapture(revision: { original })
    let stream = TestStream()
    #expect(await hold.park(stream, key: key(), desktop: desktop(), view: view, lifetime: .milliseconds(30)))
    let active = await hold.take(for: key())
    #expect(active?.stream === stream)
    #expect(await hold.take(for: key()) == nil)
    try await Task.sleep(for: .milliseconds(65))
    #expect(stream.usable)
    #expect(await hold.park(stream, key: key(), desktop: desktop(), view: view, lifetime: .milliseconds(20)))
    for _ in 0..<50 where stream.usable { try await Task.sleep(for: .milliseconds(10)) }
    #expect(!stream.usable)
    #expect(await hold.take(for: key()) == nil)
    await hold.stop()
    #expect(stream.closed.withLock { $0 } == 1)
}

@Test func captureNeverReusesDifferentGeometryOverlaysOrSession() async throws {
    let current = OSAllocatedUnfairLock(initialState: original)
    let view = try ScreenSample(fixture())
    let hold = IdleCapture(revision: { current.withLock { $0 } })
    let subregion = RectDTO(x: -640, y: 0, width: 300, height: 200)
    for changed in [key(width: 640), key(exclusions: [13]), key(region: subregion)] {
        let stream = TestStream()
        #expect(await hold.park(stream, key: key(), desktop: desktop(), view: view))
        #expect(await hold.take(for: changed) == nil)
        #expect(!stream.usable)
    }
    for updated in [DesktopRevision(session: 4, input: 4, pointer: 5),
                    .init(session: 3, input: 5, pointer: 5), .init(session: 3, input: 4, pointer: 6)] {
        current.withLock { $0 = original }
        let stream = TestStream()
        #expect(await hold.park(stream, key: key(), desktop: desktop(), view: view))
        current.withLock { $0 = updated }
        #expect(await hold.take(for: key()) == nil)
        #expect(!stream.usable)
    }
}

@Test func idleCaptureStopsOnInterruptionWithoutAnotherCall() async throws {
    let current = OSAllocatedUnfairLock(initialState: original)
    let view = try ScreenSample(fixture())
    let hold = IdleCapture(revision: { current.withLock { $0 } })
    let stream = TestStream()
    #expect(await hold.park(stream, key: key(), desktop: desktop(), view: view))
    current.withLock { $0 = .init(session: original.session, input: original.input + 1, pointer: original.pointer) }
    for _ in 0..<100 where stream.usable { try await Task.sleep(for: .milliseconds(10)) }
    #expect(!stream.usable)
    #expect(stream.closed.withLock { $0 } == 1)
}

@Test func unknownOrRestrictedWindowsNeverKeepAnIdleStream() async throws {
    let view = try ScreenSample(fixture())
    let hold = IdleCapture(revision: { original })
    for hidden: Bool? in [true, nil] {
        let stream = TestStream()
        #expect(await !hold.park(stream, key: key(), desktop: desktop(hidden: hidden), view: view))
        #expect(await hold.take(for: key()) == nil)
    }
    let stream = TestStream()
    #expect(await hold.park(stream, key: key(), desktop: desktop(), view: view))
    await hold.stop()
    #expect(!stream.usable)
}

@Test func liveCaptureCannotBeExtendedAcrossWindowsOfTheSameApplication() async throws {
    let view = try ScreenSample(fixture())
    let hold = IdleCapture(revision: { original })
    let stream = TestStream()
    #expect(await hold.park(stream, key: key(), desktop: desktop(), view: view))
    let taken = try #require(await hold.take(for: key()))
    defer { taken.stream.close() }
    #expect(await !hold.park(stream, key: key(), desktop: desktop(window: 22),
                             view: view, continuing: taken.desktop))
    #expect(await hold.take(for: key()) == nil)
}

@Test func continuousCaptureIsExplicitAndObservationOnly() async {
    for tool in MCPService.tools {
        let properties = tool.inputSchema.objectValue?["properties"]?.objectValue
        #expect((properties?["keep_live"] != nil) == (tool.name == "observe_screen"))
    }
    let service = MCPService()
    let invalid = await service.call(name: "observe_screen", arguments: ["keep_live": "yes"])
    let misplaced = await service.call(name: "click", arguments: ["keep_live": true])
    #expect(invalid.isError == true && misplaced.isError == true)
}

@Test func anUnexpectedPopupDuringModelThinkingStopsInputBeforeDispatch() async throws {
    let hold = IdleCapture(revision: { original })
    let stream = TestStream()
    let view = try ScreenSample(fixture())
    #expect(await hold.park(stream, key: key(), desktop: desktop(), view: view))
    let checkout = try #require(await hold.take(for: key()))
    defer { checkout.stream.close() }
    let popup = try fixture(true)
    var posts = 0
    await #expect(throws: VisualComputerUseError.self) {
        try await ResponseMonitor.run(minimumMS: 250, rawFrame: { popup }, lastView: checkout.view,
                                      perform: { posts += 1 })
    }
    #expect(posts == 0)
    let same = try fixture()
    let (_, response) = try await ResponseMonitor.run(
        minimumMS: 250, rawFrame: { posts == 0 ? same : popup },
        lastView: checkout.view, perform: { posts += 1 }
    )
    #expect(posts == 1 && response.state == .changedStable)
}
