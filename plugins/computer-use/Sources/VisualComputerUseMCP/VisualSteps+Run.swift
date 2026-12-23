@preconcurrency import CoreGraphics
import Foundation

extension VisualSteps {
    enum Action: Equatable {
        case click(PointDTO)
        case scroll(PointDTO, Int32)

        var point: PointDTO {
            switch self {
            case .click(let p), .scroll(let p, _): p
            }
        }
    }

    struct Result {
        let frame: CGImage
        let report: VisualStepsReport
        let cursor: PointDTO
        let desktop: ObservedDesktop
    }

    private struct VerifiedView {
        let frame: CGImage
        let lines: [String]
        let matches: [LabelNavigation.Match]?
    }

    private var limit: Int {
        switch route {
        case .navigate(let labels): labels.count
        case .scroll(_, let count): count
        }
    }

    /// The expected line for a non-final navigation is the next, newly
    /// revealed label. It must subsequently pass the independent hit test.
    private func goal(after index: Int) throws -> TextExpectation {
        if case .navigate(let labels) = route, index + 1 < labels.count {
            return try TextExpectation(labels[index + 1])
        }
        return expected
    }

    private func checkedDesktop(
        _ desktop: ObservedDesktop, after initial: ObservedDesktop, posted: Int, allowLag: Bool = false
    ) throws -> Bool {
        let start = initial.revision
        let current = desktop.revision
        let count = current.pointer &- start.pointer
        guard initial.sameDestination(as: desktop), desktop.sharingDisabled == false,
              current.input == start.input, count == posted || (allowLag && posted > 0 && count == posted - 1) else {
            throw LabelNavigation.unavailable
        }
        return count == posted
    }

    func run(
        isolation: isolated (any Actor)? = #isolation,
        reference: LabelNavigation, display: DisplayDTO, region: RectDTO,
        original: ObservedDesktop, cursor: PointDTO, learning: LearningCapture? = nil,
        rawFrame: () async throws -> CGImage,
        desktop: (PointDTO?) async throws -> ObservedDesktop,
        aim: (PointDTO) async throws -> Void,
        send: (Action) async throws -> Void,
        lines: (CGImage, Bool) async throws -> [String] = TextExpectation.readLines(in:chinese:),
        locate: (String, CGImage, String?) async throws -> [LabelNavigation.Match] = {
            try await LabelNavigation.recognize($0, in: $1, excluding: $2, uniqueLineVerified: true)
        },
        now: () -> ContinuousClock.Instant = { .now },
        sleep: (Int) async throws -> Void = { try await Task.sleep(for: .milliseconds($0)) }
    ) async throws -> Result {
        let start = now()
        var posted = 0
        var point = cursor
        var anchor = reference
        var previous: CGImage?
        var current = original
        var verified: VerifiedView?
        func elapsed(_ since: ContinuousClock.Instant) -> Int {
            let d = since.duration(to: now()).components
            return Int(d.seconds * 1000 + d.attoseconds / 1_000_000_000_000_000)
        }
        func finish(_ frame: CGImage, _ reason: VisualStepsReport.Reason) -> Result {
            Result(frame: frame, report: .init(reason: reason, actionsPosted: posted, elapsedMS: elapsed(start)),
                   cursor: point, desktop: current)
        }

        // Never return a pre-recognition frame when stopping. If the foreground
        // changed the error path returns no screenshot of the new window.
        func stopSafely(_ reason: VisualStepsReport.Reason) async throws -> Result {
            try Task.checkCancellation()
            let latest = try await rawFrame()
            current = try await desktop(nil)
            _ = try checkedDesktop(current, after: original, posted: posted, allowLag: true)
            return finish(latest, reason)
        }

        do {
            while posted < limit {
                try Task.checkCancellation()
                current = try await desktop(nil)
                _ = try checkedDesktop(current, after: original, posted: posted)
                let before: CGImage
                if let verified { before = verified.frame } else { before = try await rawFrame() }
                let patch = try anchor.verifiedWindow(in: before, display: display)
                if posted == 0 { learning?.before(before, region: region, revision: current.revision) }
                let next = try goal(after: posted)
                // A verified final image is also the next step's starting view.
                // The independent pre-dispatch capture below is mandatory.
                let content: [String]
                if let verified {
                    content = verified.lines
                } else if let read = try? await lines(patch, chinese) {
                    content = read
                } else {
                    return try await stopSafely(.recognitionUnavailable)
                }
                try Task.checkCancellation()
                if let stop, content.contains(where: stop.matches) { return try await stopSafely(.stopText) }
                if content.contains(where: Self.loadingLine) { return try await stopSafely(.interrupted) }
                let present = content.filter(expected.matches).count
                if present > 0 {
                    guard present == 1 else { return try await stopSafely(.ambiguous) }
                    try await sleep(100)
                    let second = try await rawFrame()
                    let window = try anchor.verifiedWindow(in: second, display: display)
                    guard let again = try? await lines(window, chinese) else {
                        return try await stopSafely(.recognitionUnavailable)
                    }
                    let fresh = try await rawFrame()
                    _ = try anchor.verifiedWindow(in: fresh, display: display)
                    current = try await desktop(nil)
                    _ = try checkedDesktop(current, after: original, posted: posted)
                    if let stop, again.contains(where: stop.matches) { return finish(fresh, .stopText) }
                    guard elapsed(start) < 12000 else { return finish(fresh, .timeout) }
                    guard !again.contains(where: Self.loadingLine) else { return finish(fresh, .interrupted) }
                    return finish(fresh, again.filter(expected.matches).count == 1 ? .verified : .ambiguous)
                }
                if content.contains(where: next.matches) { return try await stopSafely(.ambiguous) }

                let action: Action
                let previousLines: Set<String>
                switch route {
                case .navigate(let labels):
                    guard content.filter({ $0 == labels[posted] }).count == 1 else {
                        return try await stopSafely(.ambiguous)
                    }
                    let following = posted + 1 < labels.count ? labels[posted + 1] : nil
                    let matches: [LabelNavigation.Match]
                    if let ready = verified?.matches {
                        matches = ready
                    } else if let located = try? await locate(labels[posted], patch, following) {
                        matches = located
                    } else {
                        return try await stopSafely(.recognitionUnavailable)
                    }
                    guard let target = try? anchor.point(for: matches) else { return try await stopSafely(.ambiguous) }
                    if let previous {
                        let hit = try ClickTarget(frame: before, region: region, display: display,
                                                  cursor: target, processID: original.pid)
                        try NavigationPair.requireNewHotspot(hit, in: before, previous: previous, region: region)
                    }
                    try await aim(target)
                    point = target
                    action = .click(target)
                    previousLines = []
                case .scroll(let delta, _):
                    guard ComputerController.contains(region, point) else { throw LabelNavigation.unavailable }
                    action = .scroll(point, delta)
                    previousLines = Set(content)
                }

                // OCR and movement may both have taken time. Recheck pixels,
                // window hit, counters and cancellation immediately before input.
                let baseline = try ScreenSample(patch)
                let fresh = try await rawFrame()
                guard (try? anchor.verifiedWindow(in: fresh, display: display)) != nil else {
                    return try await stopSafely(.interrupted)
                }
                current = try await desktop(point)
                _ = try checkedDesktop(current, after: original, posted: posted)
                guard elapsed(start) < 12000 else { return finish(fresh, .timeout) }
                try Task.checkCancellation()
                try await send(action)
                posted += 1
                let stepStart = now()
                let scroll: Bool
                if case .scroll = action { scroll = true } else { scroll = false }
                var wait = VisualStepWait(baseline: baseline, scroll: scroll)
                var acknowledged = false
                var waitForCounterUntil = 0
                var pendingLocation: (digest: Int, matches: [LabelNavigation.Match])?
                try await sleep(100)
                polling: while true {
                    // macOS can paint the new UI hundreds of milliseconds before
                    // its HID counters catch up. Poll the counter without paying
                    // for repeated captures and OCR of the same candidate.
                    while true {
                        try Task.checkCancellation()
                        current = try await desktop(nil)
                        acknowledged = try checkedDesktop(current, after: original, posted: posted, allowLag: !acknowledged)
                        let remaining = waitForCounterUntil - elapsed(stepStart)
                        if acknowledged || remaining <= 0 { break }
                        try await sleep(min(25, remaining))
                    }
                    let frame = try await rawFrame()
                    let sampledAt = elapsed(stepStart)
                    if sampledAt >= 3500 || elapsed(start) >= 12000 { return finish(frame, .timeout) }
                    let window = try anchor.visibleWindow(in: frame)
                    guard let digest = FrameFingerprint.digest(window) else { throw LabelNavigation.unavailable }
                    let read: [String]
                    if wait.skipRecognition(digest: digest, sampledAt: sampledAt) {
                        read = []
                    } else if let transcript = try? await lines(window, chinese) {
                        read = transcript
                    } else {
                        return try await stopSafely(.recognitionUnavailable)
                    }
                    try Task.checkCancellation()
                    let found = read.filter(next.matches).count
                    let blocked = stop.map { read.contains(where: $0.matches) } ?? false
                    let decision = try wait.check(
                        ScreenSample(window), digest: digest, elapsed: elapsed(stepStart), sampledAt: sampledAt,
                        matches: found, stop: blocked, loading: read.contains(where: Self.loadingLine),
                        eventObserved: acknowledged, newContent: scroll && read.contains { !previousLines.contains($0) }
                    )
                    if elapsed(start) >= 12000 { return try await stopSafely(.timeout) }
                    switch decision {
                    case .sampleAfter(let delay):
                        waitForCounterUntil = 0
                        pendingLocation = nil
                        try await sleep(max(0, sampledAt + delay - elapsed(stepStart)))
                    case .confirmAfter(let delay):
                        let due = sampledAt + delay
                        // Continue observing even when the counter never updates.
                        waitForCounterUntil = min(3500, due + 240)
                        // Use the wait to locate, never aim or click. Only the
                        // immediately following identical view may use these boxes.
                        if pendingLocation?.digest != digest { pendingLocation = nil }
                        if pendingLocation == nil, case .navigate(let labels) = route, posted < labels.count,
                           read.filter({ $0 == labels[posted] }).count == 1,
                           !read.contains(where: expected.matches) {
                            let following = posted + 1 < labels.count ? labels[posted + 1] : nil
                            guard let matches = try? await locate(labels[posted], window, following) else {
                                return try await stopSafely(.recognitionUnavailable)
                            }
                            pendingLocation = (digest, matches)
                        }
                        try await sleep(max(0, due - elapsed(stepStart)))
                    case .stop(let reason):
                        return try await stopSafely(reason)
                    case .verifyFinalFrame:
                        let latest = try await rawFrame()
                        current = try await desktop(nil)
                        _ = try checkedDesktop(current, after: original, posted: posted)
                        guard elapsed(stepStart) < 3500, elapsed(start) < 12000 else { return finish(latest, .timeout) }
                        let final = try anchor.visibleWindow(in: latest)
                        guard FrameFingerprint.digest(final) == digest else {
                            // An update during the second scan invalidates both
                            // reads. Never advance on a stale match.
                            pendingLocation = nil
                            continue polling
                        }
                        if found == 1 && (scroll || posted == limit) { return finish(latest, .verified) }
                        if posted == limit { return finish(latest, .limit) }
                        verified = VerifiedView(frame: latest, lines: read,
                            matches: pendingLocation?.digest == digest ? pendingLocation?.matches : nil)
                        previous = before
                        anchor = try anchor.advancing(to: latest, cursor: point)
                        break polling
                    }
                }
            }
            throw LabelNavigation.unavailable
        } catch let error as DisplayUnavailable {
            throw error
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw VisualComputerUseError.invalidArgument(
                "Visual steps stopped after \(posted) completed input dispatches. The last input may have been sent. Target or input could not be verified. Do not replay. Call observe_screen."
            )
        }
    }
}
