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

/// An unchanged loader may outlast the ordinary pixel-settling interval.
/// Only independent observations of the same goal can complete a step.
struct VisualStepWait {
    enum Decision: Equatable {
        case sampleAfter(Int)
        case advance
        case stop(VisualStepsReport.Reason)
    }

    private let baseline: ScreenSample
    private let scroll: Bool
    private var firstMatch: (sample: ScreenSample, time: Int)?
    private var firstMiss: (sample: ScreenSample, time: Int)?
    private var cadence = AdaptiveCadence()

    init(baseline: ScreenSample, scroll: Bool) {
        self.baseline = baseline
        self.scroll = scroll
    }

    mutating func check(
        _ sample: ScreenSample, elapsed: Int, sampledAt: Int, matches: Int, stop: Bool,
        fresh: Bool, eventObserved: Bool, newContent: Bool
    ) -> Decision {
        if stop { return .stop(.stopText) }
        if matches > 1 { return .stop(.ambiguous) }
        if elapsed >= 3500 { return .stop(.timeout) }
        let delay = cadence.next(sample)
        let changed = sample.differs(from: baseline)
        guard fresh, eventObserved, changed else {
            firstMatch = nil
            firstMiss = nil
            if scroll && !changed && elapsed >= 900 { return .stop(.unchanged) }
            return .sampleAfter(delay)
        }

        if matches == 1 {
            firstMiss = nil
            if let firstMatch, !firstMatch.sample.differs(from: sample) {
                if sampledAt - firstMatch.time >= 100 && sampledAt >= 250 { return .advance }
            } else {
                firstMatch = (sample, sampledAt)
            }
            return .sampleAfter(max(100, 250 - sampledAt))
        }
        firstMatch = nil
        // Another scroll needs a substantial, stable change. A blinking caret
        // or a transient animation is insufficient evidence that content moved.
        let moved = sample.differs(from: baseline, threshold: 24,
                                   minimumPixels: max(12, sample.pixels.count / 4 / 250))
        if scroll && moved && newContent {
            if let firstMiss, !firstMiss.sample.differs(from: sample) {
                if sampledAt - firstMiss.time >= 180 && sampledAt >= 300 { return .advance }
            } else {
                firstMiss = (sample, sampledAt)
            }
            return .sampleAfter(max(180, 300 - sampledAt))
        } else {
            firstMiss = nil
        }
        return .sampleAfter(delay)
    }
}
