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
