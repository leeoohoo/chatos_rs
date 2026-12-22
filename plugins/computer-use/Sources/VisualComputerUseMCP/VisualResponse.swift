import CoreGraphics
import Foundation

/// Compare raw frames before the AI reticle is composited. Only a small RGB
/// sample lives between polls. Never treat a quiet pre-action frame as a reply.
struct ScreenSample: Sendable {
    let pixels: [UInt8]

    init(_ image: CGImage, maxSide: Int = 320) throws {
        let scale = min(1, Double(maxSide) / Double(max(image.width, image.height)))
        let width = max(1, Int((Double(image.width) * scale).rounded()))
        let height = max(1, Int((Double(image.height) * scale).rounded()))
        guard let context = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ), let bytes = context.data else { throw VisualComputerUseError.imageEncodingFailed }
        context.interpolationQuality = .medium
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        pixels = Array(UnsafeBufferPointer(start: bytes.assumingMemoryBound(to: UInt8.self), count: width * height * 4))
    }

    func differs(from other: Self, threshold: Int = 12, minimumPixels: Int = 2) -> Bool {
        guard pixels.count == other.pixels.count else { return true }
        let required = min(minimumPixels, pixels.count / 4)
        var changed = 0
        for i in stride(from: 0, to: pixels.count, by: 4) {
            if abs(Int(pixels[i]) - Int(other.pixels[i])) > threshold ||
                abs(Int(pixels[i + 1]) - Int(other.pixels[i + 1])) > threshold ||
                abs(Int(pixels[i + 2]) - Int(other.pixels[i + 2])) > threshold {
                changed += 1
                if changed >= required { return true }
            }
        }
        return false
    }
}

struct VisualResponse: Codable, Sendable, Equatable {
    enum State: String, Codable, Sendable {
        case changedStable = "changed_stable"
        case unchanged, unstable
    }

    let state: State
    let samples: Int
    let elapsedMS: Int

    var guidance: String {
        switch state {
        case .changedStable:
            return "Pixels changed and settled. Verify the intended outcome and focus in this image."
        case .unchanged, .unstable:
            return "UI response unconfirmed (\(state.rawValue)). Input was already sent. Do not repeat it. Call observe_screen and verify the outcome before further input."
        }
    }
}

struct ResponseMonitor {
    private let baseline: ScreenSample
    private let minimumMS: Int
    private var anchor: ScreenSample?
    private var quietSince = 0
    private var count = 0

    init(baseline: ScreenSample, minimumMS: Int) {
        self.baseline = baseline
        self.minimumMS = minimumMS
    }

    static func run(
        isolation: isolated (any Actor)? = #isolation,
        minimumMS: Int,
        rawFrame: () async throws -> CGImage,
        validate: (CGImage) async throws -> Void = { _ in },
        perform: () async throws -> Void
    ) async throws -> (CGImage, VisualResponse) {
        let before = try await rawFrame()
        let baseline = try ScreenSample(before)
        try await validate(before)
        try Task.checkCancellation()
        try await perform()
        var monitor = Self(baseline: baseline, minimumMS: minimumMS)
        let start = ContinuousClock.now
        try await Task.sleep(for: .milliseconds(monitor.firstDelayMS))
        while true {
            try Task.checkCancellation()
            let frame = try await rawFrame()
            let elapsed = start.duration(to: .now).components
            let ms = Int(elapsed.seconds * 1000 + elapsed.attoseconds / 1_000_000_000_000_000)
            if let outcome = try monitor.observe(ScreenSample(frame), elapsedMS: ms) {
                return (frame, outcome)
            }
            try await Task.sleep(for: .milliseconds(50))
        }
    }

    // The first sample is taken near the end of the existing settle interval.
    // A change requires a second, later sample to establish a quiet window.
    var firstDelayMS: Int { max(24, minimumMS - 100) }

    mutating func observe(_ sample: ScreenSample, elapsedMS: Int) -> VisualResponse? {
        count += 1
        if anchor.map({ sample.differs(from: $0) }) ?? true {
            anchor = sample
            quietSince = elapsedMS
        }
        guard elapsedMS >= minimumMS else { return nil }
        let changed = sample.differs(from: baseline)
        let quiet = elapsedMS - quietSince >= 100
        let state: VisualResponse.State
        if changed && quiet {
            state = .changedStable
        } else if !changed && quiet && elapsedMS >= max(650, minimumMS + 100) {
            state = .unchanged
        } else if elapsedMS >= max(1200, minimumMS + 350) || count >= 28 {
            state = .unstable
        } else {
            return nil
        }
        return VisualResponse(state: state, samples: count, elapsedMS: elapsedMS)
    }
}

/// Remember only a small sample around the last verified hotspot. Changes in
/// other windows (e.g. a clock) should not invalidate an otherwise safe click.
struct ClickTarget: Sendable {
    let display: DisplayDTO
    let cursor: PointDTO
    let processID: Int32?
    private let bounds: CGRect
    private let sample: ScreenSample

    init(frame: CGImage, region: RectDTO, display: DisplayDTO, cursor: PointDTO, processID: Int32?) throws {
        self.display = display
        self.cursor = cursor
        self.processID = processID
        let capture = CGRect(x: region.x, y: region.y, width: region.width, height: region.height)
        bounds = CGRect(x: cursor.x - 20, y: cursor.y - 20, width: 40, height: 40).intersection(capture)
        guard ComputerController.contains(region, cursor), !bounds.isEmpty else {
            throw VisualComputerUseError.invalidArgument("The virtual cursor is outside this screenshot.")
        }
        let pixels = bounds.offsetBy(dx: -region.x, dy: -region.y).applying(
            CGAffineTransform(scaleX: Double(frame.width) / region.width, y: Double(frame.height) / region.height)
        ).integral
        guard let patch = frame.cropping(to: pixels) else { throw VisualComputerUseError.imageEncodingFailed }
        sample = try ScreenSample(patch, maxSide: 20)
    }

    func matches(_ current: Self) -> Bool {
        display == current.display && cursor == current.cursor && processID != nil && processID == current.processID
            && bounds == current.bounds
            && !sample.differs(from: current.sample, threshold: 28, minimumPixels: 4)
    }
}
