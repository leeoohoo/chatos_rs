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
        original: ObservedDesktop, cursor: PointDTO,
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
        var verifiedLines: [String]?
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
                let before = try await rawFrame()
                let patch = try anchor.verifiedWindow(in: before, display: display)
                let next = try goal(after: posted)
                // Reuse a verified transcript only after a byte-for-byte match
                // against the post-OCR window at the end of the previous step.
                let content: [String]
                if let verifiedLines {
                    content = verifiedLines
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
                    guard let matches = try? await locate(labels[posted], patch, following) else {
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
                try await sleep(100)
                polling: while true {
                    try Task.checkCancellation()
                    current = try await desktop(nil)
                    let ready = try checkedDesktop(current, after: original, posted: posted, allowLag: true)
                    let frame = try await rawFrame()
                    let scanStart = now()
                    let sampledAt = elapsed(stepStart)
                    let window = try anchor.visibleWindow(in: frame)
                    guard let read = try? await lines(window, chinese) else {
                        return try await stopSafely(.recognitionUnavailable)
                    }
                    try Task.checkCancellation()
                    let latest = try await rawFrame()
                    current = try await desktop(nil)
                    _ = try checkedDesktop(current, after: original, posted: posted, allowLag: true)
                    guard elapsed(start) < 12000 else { return finish(latest, .timeout) }
                    let confirmedWindow = try anchor.visibleWindow(in: latest)
                    let sample = try ScreenSample(confirmedWindow)
                    let found = read.filter(next.matches).count
                    let blocked = stop.map { read.contains(where: $0.matches) } ?? false
                    let decision = wait.check(
                        sample, elapsed: elapsed(stepStart), sampledAt: sampledAt, matches: found, stop: blocked,
                        fresh: !read.contains(where: Self.loadingLine) && FrameFingerprint.samePixels(window, confirmedWindow),
                        eventObserved: ready,
                        newContent: scroll && read.contains { !previousLines.contains($0) }
                    )
                    switch decision {
                    case .sampleAfter(let delay):
                        try await sleep(max(0, delay - elapsed(scanStart)))
                    case .stop(let reason):
                        return finish(latest, reason)
                    case .advance:
                        if found == 1 && (scroll || posted == limit) { return finish(latest, .verified) }
                        if posted == limit { return finish(latest, .limit) }
                        verifiedLines = read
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
