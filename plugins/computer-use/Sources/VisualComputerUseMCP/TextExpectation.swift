@preconcurrency import CoreGraphics
import Foundation
import os
import Vision
import VisionKit

/// Posting an input and finishing its UI bookkeeping are different events.
/// Only the first post commits the prepared receipt, even for multi-part input.
struct InputDispatch<Receipt> {
    private var prepared: Receipt?
    private(set) var pending: Receipt?
    private(set) var posted = false

    mutating func begin(_ receipt: Receipt?) throws {
        guard pending == nil else {
            throw VisualComputerUseError.invalidArgument("A previous receipt is pending. Use observe_screen.")
        }
        prepared = receipt
        posted = false
    }

    mutating func didPost() {
        guard !posted else { return }
        posted = true
        pending = prepared
        prepared = nil
    }

    mutating func finish() {
        prepared = nil
    }

    mutating func confirm() {
        pending = nil
    }
}

/// Local, literal receipt recognition. Never expose the OCR transcript to the model.
struct TextExpectation: Sendable, Hashable {
    // Lazily created on the first receipt check. VisionKit can reuse macOS's
    // local analysis service across short-lived MCP processes.
    private static let analyzer = ImageAnalyzer()
    private let line: String
    let strictField: Bool

    init(_ text: String) throws {
        strictField = false
        line = Self.normalize(text)
        guard (2...128).contains(text.utf16.count), line.utf16.count >= 2,
              !text.contains(where: \.isNewline) else {
            throw VisualComputerUseError.invalidArgument("Text verification requires a single non-empty line of 2–128 characters.")
        }
    }

    init(field text: String) throws {
        guard (2...128).contains(text.utf16.count),
              text.trimmingCharacters(in: .whitespacesAndNewlines) == text,
              !text.unicodeScalars.contains(where: {
                  CharacterSet.controlCharacters.contains($0) || CharacterSet.newlines.contains($0)
                      || (0xF700...0xF8FF).contains($0.value)
              }) else {
            throw VisualComputerUseError.invalidArgument("verify_field requires 2–128 visible UTF-16 units on one line, without leading or trailing spaces.")
        }
        strictField = true
        line = text
    }

    private static func normalize(_ text: String) -> String {
        text.precomposedStringWithCompatibilityMapping.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    func matches(_ candidate: String) -> Bool { (strictField ? candidate : Self.normalize(candidate)) == line }

    func recognizes(_ lines: [String]) throws -> Bool {
        if strictField && lines.count > 1 {
            throw VisualComputerUseError.invalidArgument("Cannot isolate a single field value.")
        }
        return lines.contains(where: matches)
    }

    func matchesTranscript(_ transcript: String) -> Bool {
        transcript.split(whereSeparator: \.isNewline).contains { matches(String($0)) }
    }

    private var chinese: Bool {
        line.unicodeScalars.contains { (0x3400...0x9fff).contains($0.value) }
    }

    func isVisible(in image: CGImage) async throws -> Bool {
        try await recognizes(Self.readLines(in: image, chinese: chinese))
    }

    func fieldOccupied(in image: CGImage) async throws -> Bool {
        try await !Self.readLines(in: image, chinese: chinese).isEmpty
    }

    static func readLines(in image: CGImage, chinese: Bool) async throws -> [String] {
        try await RecognitionWorker.shared.read {
            let languages = chinese ? ["zh-Hans", "en-US"] : ["en-US"]
            guard ImageAnalyzer.isSupported,
                  ImageAnalyzer.supportedTextRecognitionLanguages.contains(languages[0]) else {
                return try await recognizeWithVision(image, languages: languages)
            }
            var configuration = ImageAnalyzer.Configuration([.text])
            configuration.locales = languages
            let result = try await analyzer.analyze(image, orientation: .up, configuration: configuration)
            return result.transcript.split(whereSeparator: \.isNewline).map(String.init)
        }
    }

    private static func recognizeWithVision(_ image: CGImage, languages: [String]) async throws -> [String] {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(with: Result {
                    let request = VNRecognizeTextRequest()
                    request.recognitionLevel = .accurate
                    request.recognitionLanguages = languages
                    request.usesLanguageCorrection = false
                    try VNImageRequestHandler(cgImage: image).perform([request])
                    return request.results?.compactMap { $0.topCandidates(1).first?.string } ?? []
                })
            }
        }
    }
}

/// Text on a different window can be unrelated. A chat bubble can also
/// repeat the draft before the application knows whether delivery failed.
struct ReceiptTarget: Sendable {
    let pid: Int32
    let windowID: UInt32?
    let action: String

    func classify(
        _ response: VisualResponse, app: ActiveApplicationDTO,
        expected: TextExpectation, typedLineHash: Int?
    ) -> VisualResponse {
        guard response.state == .textVisible else { return response }
        let state: VisualResponse.State
        if app.processIdentifier != pid || app.windowID != windowID || app.windowSharingDisabled == true {
            state = .textPending
        } else if (action == "click" || action == "key_press") && expected.hashValue == typedLineHash {
            state = .textEcho
        } else {
            return response
        }
        return VisualResponse(state: state, samples: response.samples, elapsedMS: response.elapsedMS)
    }
}

/// The initial OS model load may take seconds. A timed-out request can finish
/// in the background but must never queue more screenshots or send input.
final class RecognitionWorker: Sendable {
    static let shared = RecognitionWorker()
    private let busy = OSAllocatedUnfairLock(initialState: false)

    func read<Result: Sendable>(
        timeoutMS: Int = 1500, operation: @escaping @Sendable () async throws -> Result
    ) async throws -> Result {
        try Task.checkCancellation()
        let available = busy.withLock { inUse in
            guard !inUse else { return false }
            inUse = true
            return true
        }
        guard available else {
            throw VisualComputerUseError.invalidArgument("Local recognition is still starting.")
        }
        let (results, completion) = AsyncStream<Result>.makeStream()
        let work = Task.detached(priority: .userInitiated) { [busy] in
            let value = try? await operation()
            busy.withLock { $0 = false }
            if let value { completion.yield(value) }
            completion.finish()
        }
        defer { work.cancel() }
        DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(timeoutMS)) {
            completion.finish()
        }
        for await value in results {
            try Task.checkCancellation()
            return value
        }
        try Task.checkCancellation()
        throw VisualComputerUseError.invalidArgument("Local recognition did not return a result in time.")
    }
}

struct TextResponseMonitor {
    private var previousMatch: ScreenSample?
    private var matchTime = 0
    private var count = 0
    let minimumMS: Int
    let baseline: ScreenSample?

    init(minimumMS: Int, baseline: ScreenSample? = nil) {
        self.minimumMS = minimumMS
        self.baseline = baseline
    }

    mutating func observe(_ sample: ScreenSample, visible: Bool?, elapsedMS: Int) -> VisualResponse? {
        count += 1
        let matched = visible == true && (baseline.map { sample.differs(from: $0) } ?? true)
        let state: VisualResponse.State
        if visible == nil {
            state = .textUnavailable
        } else if matched, let previousMatch, !sample.differs(from: previousMatch),
                  elapsedMS - matchTime >= 100, elapsedMS >= minimumMS {
            state = .textVisible
        } else if elapsedMS >= max(3000, minimumMS + 1000) || count >= 28 {
            state = .textPending
        } else {
            previousMatch = matched ? sample : nil
            matchTime = elapsedMS
            return nil
        }
        return VisualResponse(state: state, samples: count, elapsedMS: elapsedMS)
    }

    static func poll(
        isolation: isolated (any Actor)? = #isolation,
        minimumMS: Int,
        baseline: ScreenSample?,
        strictPixels: Bool = false,
        rawFrame: () async throws -> CGImage,
        recognize: (CGImage) async throws -> Bool
    ) async throws -> (CGImage, VisualResponse) {
        let start = ContinuousClock.now
        var monitor = Self(minimumMS: minimumMS, baseline: baseline)
        var cadence = AdaptiveCadence()
        var earliestConfirmation: ContinuousClock.Instant?
        try await Task.sleep(for: .milliseconds(max(0, minimumMS - 120)))
        while true {
            try Task.checkCancellation()
            let scanStart = ContinuousClock.now
            let candidate = try await rawFrame()
            let candidateAt = ContinuousClock.now
            let visible = try? await recognize(candidate)
            try Task.checkCancellation()
            if visible == true, let earliestConfirmation {
                try await Task.sleep(until: earliestConfirmation, clock: .continuous)
            }
            // Negative readings only reset confirmation. Refresh every
            // positive reading, and always return a post-OCR image.
            let frame = visible == false ? candidate : try await rawFrame()
            let checkedAt = ContinuousClock.now
            let sample = try ScreenSample(frame)
            let fresh = try visible == true && (strictPixels
                ? FrameFingerprint.samePixels(candidate, frame)
                : !sample.differs(from: ScreenSample(candidate)))
            let elapsed = start.duration(to: checkedAt).components
            let ms = Int(elapsed.seconds * 1000 + elapsed.attoseconds / 1_000_000_000_000_000)
            if let response = monitor.observe(sample, visible: visible.map { $0 && fresh }, elapsedMS: ms) {
                return (visible == false ? try await rawFrame() : frame, response)
            }
            // Include capture and OCR in the cadence. Separate both candidate
            // frames and their post-OCR confirmations by at least 100 ms.
            let interval = cadence.next(sample)
            if fresh {
                earliestConfirmation = max(checkedAt + .milliseconds(100), start + .milliseconds(minimumMS))
                try await Task.sleep(until: candidateAt + .milliseconds(100), clock: .continuous)
            } else {
                earliestConfirmation = nil
                try await Task.sleep(until: scanStart + .milliseconds(interval), clock: .continuous)
            }
        }
    }
}
