import Foundation

extension ComputerController {
    // Anchor all deadlines to the same instant so rendering and timer overshoot
    // are charged to this animation, instead of being added at every step.
    struct MotionSchedule {
        let start = ContinuousClock.now
        let duration: Duration
        let count: Int

        init(seconds: Double, count: Int) {
            self.duration = .seconds(min(max(seconds, 0), 3))
            self.count = count
        }

        func deadline(at index: Int) -> ContinuousClock.Instant {
            start + duration * index / (count - 1)
        }

        func waitForStep(_ index: Int) async throws {
            try Task.checkCancellation()
            guard index > 0, duration > .zero else { return }
            let target = deadline(at: index)
            if target > .now {
                try await Task.sleep(until: target, tolerance: .milliseconds(1), clock: .continuous)
            }
        }
    }
}
