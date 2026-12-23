import Foundation

/// Recognition cost is part of the sampling interval. Respond quickly to
/// change, backing off only while the view stays the same.
struct AdaptiveCadence {
    private var previous: ScreenSample?
    private var quietChecks = 0

    mutating func next(_ sample: ScreenSample) -> Int {
        defer { previous = sample }
        if let previous, !sample.differs(from: previous) {
            quietChecks = min(3, quietChecks + 1)
        } else {
            quietChecks = 0
        }
        return [60, 100, 160, 240][quietChecks]
    }
}

/// An OCR candidate is only tentative. Its post-OCR image doubles as the
/// next candidate if it was captured late enough, after the input counter
/// advanced. The second read still needs its own fresh, identical image.
struct VisualStepWait {
    enum Decision: Equatable {
        case sampleAfter(Int)
        case confirmAfter(Int)
        case verifyFinalFrame
        case stop(VisualStepsReport.Reason)
    }

    private let baseline: ScreenSample
    private let scroll: Bool
    private var pending: (digest: Int, time: Int, goal: Bool)?
    private var miss: (digest: Int, time: Int)?
    private var cadence = AdaptiveCadence()

    init(baseline: ScreenSample, scroll: Bool) {
        self.baseline = baseline
        self.scroll = scroll
    }

    // A cached negative can only delay a check. Never use it to authorize
    // an action, and retry even unchanged pixels after a brief OCR miss.
    func skipRecognition(digest: Int, sampledAt: Int) -> Bool {
        guard let miss, digest == miss.digest else { return false }
        return sampledAt - miss.time < 500
    }

    mutating func check(
        _ sample: ScreenSample, digest: Int, elapsed: Int, sampledAt: Int, matches: Int, stop: Bool,
        loading: Bool, eventObserved: Bool, newContent: Bool
    ) -> Decision {
        if stop { return .stop(.stopText) }
        if matches > 1 { return .stop(.ambiguous) }
        if elapsed >= 3500 { return .stop(.timeout) }
        let delay = cadence.next(sample)
        let changed = sample.differs(from: baseline)
        let goal = matches == 1
        // A blinking caret alone cannot justify another scroll.
        let progress = scroll && newContent && sample.differs(
            from: baseline, threshold: 24, minimumPixels: max(12, sample.pixels.count / 4 / 250)
        )
        guard changed, !loading, goal || progress else {
            pending = nil
            if !skipRecognition(digest: digest, sampledAt: sampledAt) { miss = (digest, sampledAt) }
            if scroll && !changed && elapsed >= 900 { return .stop(.unchanged) }
            return .sampleAfter(delay)
        }

        miss = nil
        let spacing = goal ? 100 : 180
        let minimum = goal ? 250 : 300
        if let pending, pending.digest == digest, pending.goal == goal, eventObserved,
           sampledAt - pending.time >= spacing, sampledAt >= minimum {
            self.pending = nil
            return .verifyFinalFrame
        }
        pending = (digest, sampledAt, goal)
        return .confirmAfter(max(spacing, minimum - sampledAt))
    }
}
