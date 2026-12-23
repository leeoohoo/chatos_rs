import CoreGraphics
import Foundation

enum FrameFingerprint {
    // Normalize snapshot and stream formats. Skip row padding and do not hash
    // any pixels outside the selected rectangle.
    static func digest(_ patch: CGImage) -> Int? {
        let w = patch.width, h = patch.height
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8,
                                  bytesPerRow: w * 4, space: space,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
              let data = ctx.data else { return nil }
        ctx.draw(patch, in: CGRect(x: 0, y: 0, width: w, height: h))
        var hash = Hasher()
        hash.combine(bytes: UnsafeRawBufferPointer(start: data, count: w * h * 4))
        return hash.finalize()
    }

    static func samePixels(_ first: CGImage, _ second: CGImage) -> Bool {
        guard first.width == second.width, first.height == second.height, let hash = digest(first) else { return false }
        return digest(second) == hash
    }
}

/// Compare raw frames before the AI reticle is composited. Only a small RGB
/// sample lives between polls. Never treat a quiet pre-action frame as a reply.
struct ScreenSample: Sendable, Equatable {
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
        case observedStable = "observed_stable"
        case textVisible = "text_visible"
        case textEcho = "text_echo"
        case textPending = "text_pending"
        case textUnavailable = "text_unavailable"
        case fieldVisible = "field_visible"
        case fieldUnconfirmed = "field_unconfirmed"
        case filePathVisible = "file_path_visible"
        case filePathBreadcrumb = "file_path_breadcrumb"
        case filePathUnconfirmed = "file_path_unconfirmed"
        case unchanged, unstable
    }

    let state: State
    let samples: Int
    let elapsedMS: Int

    func asFieldResult() -> Self {
        Self(state: state == .textVisible ? .fieldVisible : .fieldUnconfirmed, samples: samples, elapsedMS: elapsedMS)
    }

    var guidance: String {
        switch state {
        case .fieldVisible:
            return "The visible field matched the typed line. Verify focus and context. This does not confirm submission."
        case .fieldUnconfirmed:
            return "Field contents unconfirmed. Do not retype, submit or press Return. Use observe_screen to check the field and focus."
        case .filePathVisible:
            return "The path matched the visible field. Verify the intended file and suggestion. Nothing has been opened."
        case .filePathBreadcrumb:
            return "The field is clipped. Its visible suffix and the complete highlighted breadcrumb matched. Verify selection before opening. No file opened."
        case .filePathUnconfirmed:
            return "Cannot confirm the full path. Do not resend or press Return. Use observe_screen to verify the full selection or cancel and select visually."
        case .textVisible:
            return "The requested line is visible. Check context, warnings and actual status. Visible text alone cannot establish delivery."
        case .textEcho:
            return "The UI repeated the last typed line. Delivery is unconfirmed. Check for pending indicators, errors or red warning icons. Use observe_screen to verify status before further input. Do not resend."
        case .textPending, .textUnavailable:
            return "Requested evidence unconfirmed (\(state.rawValue)). Do not repeat input. Use observe_screen to continue the read-only check. If a different final receipt is visible, verify its exact line with wait_for_text."
        case .changedStable:
            return "Pixels changed and settled. Verify the intended outcome and focus in this image."
        case .observedStable:
            return "Recheck settled. This does not confirm the previous action. Verify its outcome and focus in this image. Do not repeat unconfirmed input."
        case .unchanged, .unstable:
            return "UI response unconfirmed (\(state.rawValue)). Do not repeat the previous action. Call observe_screen and verify the outcome before further input."
        }
    }
}

struct ResponseMonitor {
    // A read-only recheck may use a different crop. It can establish stability,
    // but cannot infer whether a preceding action changed the screen.
    private let baseline: ScreenSample?
    private let minimumMS: Int
    private var anchor: ScreenSample?
    private var anchorChanged = false
    private var quietSince = 0
    private var count = 0

    init(baseline: ScreenSample?, minimumMS: Int) {
        self.baseline = baseline
        self.minimumMS = minimumMS
    }

    static let recheck = Self(baseline: nil, minimumMS: 500)

    static func run(
        isolation: isolated (any Actor)? = #isolation,
        minimumMS: Int,
        rawFrame: () async throws -> CGImage,
        lastView: ScreenSample? = nil,
        recognize: ((CGImage) async throws -> Bool)? = nil,
        fieldOccupied: ((CGImage) async throws -> Bool)? = nil,
        frameReady: () -> Bool = { true },
        validate: (CGImage) async throws -> Void = { _ in },
        perform: () async throws -> Void
    ) async throws -> (CGImage, VisualResponse) {
        var before = try await rawFrame()
        if let recognize {
            let preflight = fieldOccupied ?? recognize
            guard let present = try? await preflight(before) else {
                throw VisualComputerUseError.invalidArgument("Input not sent. Local text recognition is unavailable.")
            }
            guard !present else {
                if fieldOccupied != nil {
                    throw VisualComputerUseError.invalidArgument("Input not sent. The field already shows text. Observe and check focus and content.")
                }
                throw VisualComputerUseError.invalidArgument("Input not sent. The requested line was already visible. Inspect the existing outcome.")
            }
            let latest = try await rawFrame()
            let unchanged = try fieldOccupied != nil
                ? FrameFingerprint.samePixels(latest, before)
                : !ScreenSample(latest).differs(from: ScreenSample(before))
            guard unchanged else {
                throw VisualComputerUseError.invalidArgument("Input not sent. The screen changed during text recognition. Call observe_screen.")
            }
            before = latest
        }
        let baseline = try ScreenSample(before)
        // Compare the returned view with the same crop just before input.
        // Ignore small changes such as a blinking caret. Target-specific
        // validation below still applies even when this wider view is quiet.
        if let lastView, baseline.differs(from: lastView, threshold: 24,
                                         minimumPixels: max(8, baseline.pixels.count / 4 / 500)) {
            throw VisualComputerUseError.invalidArgument(
                "Input not sent. The screen changed while waiting. Call observe_screen and verify the target again."
            )
        }
        try await validate(before)
        try Task.checkCancellation()
        try await perform()
        if let recognize {
            return try await TextResponseMonitor.poll(
                isolation: isolation, minimumMS: minimumMS, baseline: baseline, strictPixels: fieldOccupied != nil,
                rawFrame: rawFrame, recognize: recognize
            )
        }
        return try await Self(baseline: baseline, minimumMS: minimumMS).poll(
            isolation: isolation, frameReady: frameReady, rawFrame: rawFrame
        )
    }

    func poll(
        isolation: isolated (any Actor)? = #isolation,
        frameReady: () -> Bool = { true },
        rawFrame: () async throws -> CGImage
    ) async throws -> (CGImage, VisualResponse) {
        var monitor = self
        var cadence = AdaptiveCadence()
        let start = ContinuousClock.now
        try await Task.sleep(for: .milliseconds(monitor.firstDelayMS))
        while true {
            try Task.checkCancellation()
            let scanStart = ContinuousClock.now
            let frame = try await rawFrame()
            let elapsed = start.duration(to: .now).components
            let ms = Int(elapsed.seconds * 1000 + elapsed.attoseconds / 1_000_000_000_000_000)
            let sample = try ScreenSample(frame)
            if let outcome = monitor.observe(sample, elapsedMS: ms, frameReady: frameReady()) {
                return (frame, outcome)
            }
            // Back off only on unchanged pre-action pixels. Sample at the
            // original rate throughout transitions and read-only rechecks.
            let interval = monitor.nextInterval(sample, cadence: &cadence)
            try await Task.sleep(until: scanStart + .milliseconds(interval), clock: .continuous)
        }
    }

    func nextInterval(_ sample: ScreenSample, cadence: inout AdaptiveCadence) -> Int {
        let delay = cadence.next(sample)
        return baseline != nil && !anchorChanged ? min(120, delay) : 50
    }

    // The first sample is taken near the end of the existing settle interval.
    // A change requires a second, later sample to establish a quiet window.
    var firstDelayMS: Int { baseline == nil ? 0 : max(24, minimumMS - 100) }

    mutating func observe(_ sample: ScreenSample, elapsedMS: Int, frameReady: Bool = true) -> VisualResponse? {
        count += 1
        let changed = baseline.map { sample.differs(from: $0) } ?? false
        // A gradual transition can cross the baseline threshold without a big
        // jump between frames. Start the quiet window on the changed side.
        if changed != anchorChanged || (anchor.map { sample.differs(from: $0) } ?? true) {
            anchor = sample
            anchorChanged = changed
            quietSince = elapsedMS
        }
        guard elapsedMS >= minimumMS else { return nil }
        let quiet = elapsedMS - quietSince >= (baseline == nil ? 200 : 100)
        let state: VisualResponse.State
        if baseline == nil && quiet && count >= 3 {
            state = .observedStable
        } else if changed && quiet && frameReady {
            state = .changedStable
        } else if !frameReady && elapsedMS >= max(650, minimumMS + 100) {
            state = .unstable
        } else if baseline != nil && !changed && quiet && elapsedMS >= max(650, minimumMS + 100) {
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
    let signature: NavigationSignature?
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
        signature = NavigationSignature(frame: frame, region: region, cursor: cursor)
    }

    func matches(_ current: Self) -> Bool {
        display == current.display && cursor == current.cursor && processID != nil && processID == current.processID
            && bounds == current.bounds
            && !sample.differs(from: current.sample, threshold: 28, minimumPixels: 4)
    }
}
