import CoreGraphics
import Foundation
import Testing
@testable import VisualComputerUseMCP

private func testFrame(_ gray: CGFloat) throws -> CGImage {
    let context = try #require(CGContext(
        data: nil, width: 640, height: 400, bitsPerComponent: 8, bytesPerRow: 0,
        space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
    ))
    context.setFillColor(gray: 0, alpha: 1)
    context.fill(CGRect(x: 0, y: 0, width: 640, height: 400))
    context.setFillColor(gray: gray, alpha: 1)
    context.fill(CGRect(x: 300, y: 190, width: 2, height: 20))
    return try #require(context.makeImage())
}

@Test func lateResponseReturnsOnlyTheSettledFrameAndSendsInputOnce() async throws {
    let before = try testFrame(0)
    let transition = try testFrame(0.5)
    let after = try testFrame(1)
    var sent = 0
    var start: ContinuousClock.Instant?
    let (frame, response) = try await ResponseMonitor.run(
        minimumMS: 250,
        rawFrame: {
            guard let start else { return before }
            let elapsed = start.duration(to: .now)
            if elapsed < .milliseconds(400) { return before }
            if elapsed < .milliseconds(480) { return transition }
            return after
        },
        perform: {
            sent += 1
            start = .now
        }
    )
    #expect(sent == 1)
    #expect(response.state == .changedStable)
    #expect(response.elapsedMS >= 580)
    #expect(frame === after)
}

@Test func quietOldFramesAndTransientFlashNeverConfirmInput() throws {
    let before = try ScreenSample(testFrame(0))
    let flash = try ScreenSample(testFrame(1))
    var monitor = ResponseMonitor(baseline: before, minimumMS: 80)
    for time in [80, 180, 300, 400, 450, 500, 600] {
        #expect(monitor.observe(time == 450 ? flash : before, elapsedMS: time) == nil)
    }
    let response = monitor.observe(before, elapsedMS: 650)
    let result = try #require(response)
    #expect(result.state == .unchanged)
    #expect(result.guidance.contains("Do not repeat"))
}

@Test func movingFramesTimeOutAndCallerMinimumIsRespected() throws {
    let a = try ScreenSample(testFrame(0))
    let b = try ScreenSample(testFrame(1))
    var monitor = ResponseMonitor(baseline: a, minimumMS: 250)
    for time in stride(from: 100, to: 1200, by: 50) {
        #expect(monitor.observe(time % 100 == 0 ? a : b, elapsedMS: time) == nil)
    }
    #expect(monitor.observe(a, elapsedMS: 1200)?.state == .unstable)
    var delayed = ResponseMonitor(baseline: a, minimumMS: 2500)
    #expect(delayed.observe(b, elapsedMS: 2300) == nil)
    #expect(delayed.observe(b, elapsedMS: 2499) == nil)
    #expect(delayed.observe(b, elapsedMS: 2500)?.state == .changedStable)
}

@Test func failedBaselineNeverSendsInputAndFailedResultNeverRetries() async throws {
    let frame = try testFrame(0)
    for failAt in [1, 2] {
        var samples = 0
        var sent = 0
        do {
            _ = try await ResponseMonitor.run(
                minimumMS: 0,
                rawFrame: {
                    samples += 1
                    if samples == failAt { throw VisualComputerUseError.imageEncodingFailed }
                    return frame
                },
                perform: { sent += 1 }
            )
            Issue.record("Expected a capture failure")
        } catch VisualComputerUseError.imageEncodingFailed {
            #expect(sent == failAt - 1)
        }
    }
}

@Test func staleClickIsRejectedBeforeDispatchAndUnrelatedPixelsAreIgnored() async throws {
    let display = DisplayDTO(
        id: 1, isMain: false, frame: .init(x: -640, y: 50, width: 640, height: 400),
        nativePixelWidth: 640, nativePixelHeight: 400, nativePixelsPerPointX: 1, nativePixelsPerPointY: 1
    )
    let original = try testFrame(0)
    let changed = try testFrame(1)
    let cursor = PointDTO(x: -340, y: 250)
    func target(_ frame: CGImage, at point: PointDTO, pid: Int32? = 12) throws -> ClickTarget {
        try ClickTarget(frame: frame, region: display.frame, display: display, cursor: point, processID: pid)
    }
    let verified = try target(original, at: cursor)
    #expect(try verified.matches(target(original, at: cursor)))
    #expect(try !verified.matches(target(original, at: cursor, pid: 13)))
    let unknown = try target(original, at: cursor, pid: nil)
    #expect(!unknown.matches(unknown))
    let corner = PointDTO(x: -640, y: 50)
    #expect(try !verified.matches(target(original, at: corner)))
    #expect(try target(original, at: corner).matches(target(changed, at: corner)))
    var dispatched = 0
    do {
        _ = try await ResponseMonitor.run(
            minimumMS: 0,
            rawFrame: { changed },
            validate: { frame in
                guard try verified.matches(target(frame, at: cursor)) else {
                    throw VisualComputerUseError.invalidArgument("target changed")
                }
            },
            perform: { dispatched += 1 }
        )
        Issue.record("A changed target must stop the click")
    } catch VisualComputerUseError.invalidArgument {
        #expect(dispatched == 0)
    }
}

@Test func tinyCropsStillDetectChanges() throws {
    let patch = CGRect(x: 300, y: 200, width: 1, height: 1)
    let before = try ScreenSample(#require(testFrame(0).cropping(to: patch)))
    let after = try ScreenSample(#require(testFrame(1).cropping(to: patch)))
    #expect(before.differs(from: after, threshold: 28, minimumPixels: 4))
}

@Test func recheckWaitsThroughLateUpdatesAndNeverClaimsTheActionSucceeded() throws {
    let old = try ScreenSample(testFrame(0))
    let new = try ScreenSample(testFrame(1))
    var monitor = ResponseMonitor.recheck
    for ms in [0, 100, 200, 300, 400] {
        #expect(monitor.observe(old, elapsedMS: ms) == nil)
    }
    for ms in [450, 500, 600, 649] {
        #expect(monitor.observe(new, elapsedMS: ms) == nil)
    }
    let response = monitor.observe(new, elapsedMS: 650)
    let result = try #require(response)
    #expect(result.state == .observedStable)
    #expect(result.guidance.contains("does not confirm"))
}

@Test func recheckRequiresSeveralFreshSamplesAndRejectsMotion() throws {
    let a = try ScreenSample(testFrame(0))
    let b = try ScreenSample(testFrame(1))
    var slow = ResponseMonitor.recheck
    #expect(slow.observe(a, elapsedMS: 500) == nil)
    #expect(slow.observe(a, elapsedMS: 750) == nil)
    #expect(slow.observe(a, elapsedMS: 800)?.state == .observedStable)
    var moving = ResponseMonitor.recheck
    for time in stride(from: 0, to: 1200, by: 50) {
        #expect(moving.observe(time % 100 == 0 ? a : b, elapsedMS: time) == nil)
    }
    #expect(moving.observe(a, elapsedMS: 1200)?.state == .unstable)
}

@Test func gradualChangeDoesNotInheritQuietTimeFromTheOldFrame() throws {
    let old = try ScreenSample(testFrame(0))
    let faint = try ScreenSample(testFrame(0.03))
    let changed = try ScreenSample(testFrame(0.06))
    #expect(!old.differs(from: faint))
    #expect(!faint.differs(from: changed))
    #expect(old.differs(from: changed))
    var monitor = ResponseMonitor(baseline: old, minimumMS: 0)
    #expect(monitor.observe(faint, elapsedMS: 50) == nil)
    #expect(monitor.observe(changed, elapsedMS: 150) == nil)
    #expect(monitor.observe(changed, elapsedMS: 250)?.state == .changedStable)
}

@Test func keyboardRequiresTheForegroundProcessFromTheLastImage() throws {
    try MCPService.requireKeyboardTarget(observed: 12, current: 12)
    let rejected: [(Int32?, Int32?)] = [(nil, nil), (nil, 12), (12, nil), (12, 13), (0, 0)]
    for (observed, current) in rejected {
        #expect(throws: VisualComputerUseError.self) {
            try MCPService.requireKeyboardTarget(observed: observed, current: current)
        }
    }
}
