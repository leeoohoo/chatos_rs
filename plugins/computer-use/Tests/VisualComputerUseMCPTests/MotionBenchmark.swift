import Foundation
import Testing
@testable import VisualComputerUseMCP

// Measure only the scheduler and settle delay. No overlay, screen access, or real input.
@Test(.enabled(if: ProcessInfo.processInfo.environment["COMPUTER_USE_BENCHMARK"] == "1"))
func benchmarkMotionSchedule() async throws {
    let controller = ComputerController()
    for motion in [MCPService.Motion.move, .scroll] {
        for speed in ["fast", "smooth"] {
            let timing = try MCPService.motionTiming(motion, ["speed": .string(speed)])
            var samples = [Double]()
            for _ in 0..<30 {
                let schedule = ComputerController.MotionSchedule(seconds: timing.duration, count: timing.steps)
                for index in 0..<timing.steps {
                    try await schedule.waitForStep(index)
                }
                try await controller.wait(milliseconds: timing.settleMS)
                let elapsed = schedule.start.duration(to: .now).components
                samples.append(Double(elapsed.seconds) * 1000 + Double(elapsed.attoseconds) / 1e15)
            }
            samples.sort()
            let median = (samples[14] + samples[15]) / 2
            print("\(motion) \(speed) n=30 median=\(median) ms p95=\(samples[28]) ms")
            if speed == "fast" {
                let target = motion == .move ? 180.0 : 350.0
                #expect(median <= target)
            }
        }
    }
}
