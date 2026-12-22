import CoreGraphics
import CoreText
import Foundation
import Testing
@testable import VisualComputerUseMCP

private func receiptFrame(_ label: String) throws -> CGImage {
    let context = try #require(CGContext(
        data: nil, width: 900, height: 180, bitsPerComponent: 8, bytesPerRow: 0,
        space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
    ))
    context.setFillColor(gray: 1, alpha: 1)
    context.fill(CGRect(x: 0, y: 0, width: 900, height: 180))
    let font = CTFontCreateWithName((label == "提交成功" ? "PingFangSC-Regular" : "Helvetica") as CFString, 54, nil)
    let line = NSAttributedString(string: label, attributes: [
        NSAttributedString.Key(kCTFontAttributeName as String): font,
        NSAttributedString.Key(kCTForegroundColorAttributeName as String): CGColor(gray: 0, alpha: 1)
    ])
    context.textPosition = CGPoint(x: 35, y: 70)
    CTLineDraw(CTLineCreateWithAttributedString(line), context)
    return try #require(context.makeImage())
}

@Test func receiptRequiresALiteralLine() throws {
    let line = try TextExpectation("提交成功")
    #expect(line.matches(" 提交成功 "))
    #expect(!line.matches("未提交成功"))
    #expect(!line.matches("提交成功了吗"))
    #expect(line.matchesTranscript("表单\r\n提交成功\n返回"))
    #expect(!line.matchesTranscript("表单\n未提交成功\n返回"))
    #expect(!line.matchesTranscript("提交\n成功"))
    #expect(!line.matchesTranscript(""))
    #expect(try TextExpectation("Order accepted").matches("Order   accepted"))
    for invalid in ["", "  ", "a", "abc\ndef", String(repeating: "a", count: 129)] {
        #expect(throws: VisualComputerUseError.self) { try TextExpectation(invalid) }
    }
    for tool in MCPService.tools {
        let enabled = tool.inputSchema.objectValue?["properties"]?.objectValue?["wait_for_text"] != nil
        #expect(enabled == ["observe_screen", "click", "type_text", "key_press"].contains(tool.name))
    }
}

@Test func staticLoadingAndTransientReceiptsDoNotReleaseInput() throws {
    let loading = try ScreenSample(receiptFrame("Loading"))
    let receipt = try ScreenSample(receiptFrame("Order accepted"))
    var monitor = TextResponseMonitor(minimumMS: 250)
    for time in [150, 350, 850, 1400] {
        #expect(monitor.observe(loading, visible: false, elapsedMS: time) == nil)
    }
    #expect(monitor.observe(receipt, visible: true, elapsedMS: 1550) == nil)
    #expect(monitor.observe(loading, visible: false, elapsedMS: 1700) == nil)
    #expect(monitor.observe(receipt, visible: true, elapsedMS: 1970) == nil)
    #expect(monitor.observe(receipt, visible: true, elapsedMS: 2130)?.state == .textVisible)
    var missing = TextResponseMonitor(minimumMS: 250)
    #expect(missing.observe(loading, visible: false, elapsedMS: 3000)?.state == .textPending)
    var failed = TextResponseMonitor(minimumMS: 0)
    #expect(failed.observe(loading, visible: nil, elapsedMS: 300)?.state == .textUnavailable)
    var stale = TextResponseMonitor(minimumMS: 0, baseline: receipt)
    #expect(stale.observe(receipt, visible: true, elapsedMS: 150) == nil)
    #expect(stale.observe(receipt, visible: true, elapsedMS: 3000)?.state == .textPending)
}

@Test func existingReceiptAndUnavailableRecognitionStopBeforeInput() async throws {
    let before = try receiptFrame("Order accepted")
    var inputs = 0
    for failed in [false, true] {
        do {
            _ = try await ResponseMonitor.run(minimumMS: 0, rawFrame: { before }, recognize: { _ in
                if failed { throw VisualComputerUseError.imageEncodingFailed }
                return true
            }, perform: { inputs += 1 })
            Issue.record("Preflight should reject this input")
        } catch VisualComputerUseError.invalidArgument {
            #expect(inputs == 0)
        }
    }
}

@Test func receiptSurvivesDisplayLossAfterPostingButNotPreflightRejection() throws {
    var input = InputDispatch<String>()
    var posts = 0
    func simulateClick(reject: Bool) throws {
        try input.begin("Done")
        defer { input.finish() }
        if reject { throw VisualComputerUseError.accessibilityPermissionRequired }
        posts += 1
        input.didPost()
        // Cursor redraw failed after the mouse-up.
        throw DisplayUnavailable.asleep
    }
    #expect(throws: VisualComputerUseError.self) { try simulateClick(reject: true) }
    #expect(!input.posted && input.pending == nil)
    #expect(throws: DisplayUnavailable.asleep) { try simulateClick(reject: false) }
    #expect(input.posted && input.pending == "Done")
    #expect(throws: VisualComputerUseError.self) { try simulateClick(reject: false) }
    #expect(posts == 1)
    input.confirm()
    try input.begin(nil)
    #expect(input.pending == nil && !input.posted)
}

@Test func cancelledPartialTypingKeepsTheOriginalReceipt() throws {
    var input = InputDispatch<String>()
    try input.begin("Saved")
    input.didPost()
    input.didPost()
    input.finish()
    #expect(input.pending == "Saved")
    #expect(throws: VisualComputerUseError.self) { try input.begin(nil) }
}

@Test func receiptWaitSurvivesLoadingAndRechecksAfterRecognition() async throws {
    let before = try receiptFrame("Submit")
    let loading = try receiptFrame("Loading")
    let receipt = try receiptFrame("Order accepted")
    var inputs = 0
    var index = 0
    // The first receipt disappears while OCR runs. The next two must both match.
    let frames = [before, before, loading, receipt, loading, receipt, receipt, receipt, receipt]
    let (result, status) = try await ResponseMonitor.run(
        minimumMS: 0,
        rawFrame: {
            defer { index += 1 }
            return frames[min(index, frames.count - 1)]
        },
        recognize: { $0 === receipt },
        perform: { inputs += 1 }
    )
    #expect(inputs == 1)
    #expect(index == 9)
    #expect(result === receipt)
    #expect(status.state == .textVisible)
}

@Test func missingReceiptReturnsFreshPixelsEvenWhenTheLastScanMissed() async throws {
    let loading = try receiptFrame("Loading")
    let changed = try receiptFrame("Checking")
    var reads = 0
    var scans = 0
    let (frame, response) = try await TextResponseMonitor.poll(
        minimumMS: 0, baseline: nil,
        rawFrame: { reads += 1; return reads.isMultiple(of: 2) ? changed : loading },
        recognize: { _ in scans += 1; return false }
    )
    #expect(response.state == .textPending)
    #expect(reads == scans + 1)
    #expect(frame === (reads.isMultiple(of: 2) ? changed : loading))
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["COMPUTER_USE_TEST_VISION"] == "1"))
func recognizeSyntheticReceiptsWithoutPrewarming() async throws {
    let line = try TextExpectation("Order accepted")
    // The first request must pass through the production deadline too.
    let started = ContinuousClock.now
    #expect(try await line.isVisible(in: receiptFrame("Order accepted")))
    print("First English receipt: \(started.duration(to: .now))")
    #expect(try await !line.isVisible(in: receiptFrame("Loading")))
    let chinese = try TextExpectation("提交成功")
    let switched = ContinuousClock.now
    #expect(try await chinese.isVisible(in: receiptFrame("提交成功")))
    print("First Chinese receipt: \(switched.duration(to: .now))")
    #expect(try await !chinese.isVisible(in: receiptFrame("未提交成功")))

    let before = try receiptFrame("Submit")
    let loading = try receiptFrame("Loading")
    let receipt = try receiptFrame("Order accepted")
    var start: ContinuousClock.Instant?
    var inputs = 0
    let (image, response) = try await ResponseMonitor.run(
        minimumMS: 250,
        rawFrame: {
            guard let start else { return before }
            return start.duration(to: .now) < .milliseconds(900) ? loading : receipt
        },
        recognize: line.isVisible(in:),
        perform: { inputs += 1; start = .now }
    )
    #expect(inputs == 1)
    #expect(image === receipt)
    #expect(response.state == .textVisible)
    #expect(response.elapsedMS >= 1000)
    print("900 ms static loader, \(response.samples) checks, \(inputs) input, \(response.elapsedMS) ms to receipt")
}

@Test func slowRecognitionTimesOutAndDoesNotQueueNewFrames() async throws {
    let worker = RecognitionWorker()
    let release = DispatchSemaphore(value: 0)
    defer { release.signal() }
    await #expect(throws: VisualComputerUseError.self) {
        try await worker.read(timeoutMS: 30) {
            await withCheckedContinuation { continuation in
                DispatchQueue.global().async {
                    _ = release.wait(timeout: .now() + 2)
                    continuation.resume(returning: true)
                }
            }
        }
    }
    await #expect(throws: VisualComputerUseError.self) {
        try await worker.read { true }
    }
}
