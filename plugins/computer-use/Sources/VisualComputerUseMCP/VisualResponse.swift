import CoreGraphics
import Foundation

/// Compare raw frames before the AI reticle is composited. Only a small RGB
/// sample lives between polls. Never treat a quiet pre-action frame as a reply.
struct ScreenSample: Sendable {
    let pixels: [UInt8]

    init(_ image: CGImage) throws {
        let scale = min(1, 320 / Double(max(image.width, image.height)))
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

    func differs(from other: Self) -> Bool {
        guard pixels.count == other.pixels.count else { return true }
        var changed = 0
        for i in stride(from: 0, to: pixels.count, by: 4) {
            if abs(Int(pixels[i]) - Int(other.pixels[i])) > 12 ||
                abs(Int(pixels[i + 1]) - Int(other.pixels[i + 1])) > 12 ||
                abs(Int(pixels[i + 2]) - Int(other.pixels[i + 2])) > 12 {
                changed += 1
                if changed >= 2 { return true }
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
        perform: () async throws -> Void
    ) async throws -> (CGImage, VisualResponse) {
        let baseline = try await ScreenSample(rawFrame())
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
