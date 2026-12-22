import MCP
import Testing
@testable import VisualComputerUseMCP

@Test func motionPresetsAndSchemaAgree() throws {
    for (name, motion, fast, smooth) in [
        ("move_mouse", MCPService.Motion.move,
         MCPService.MotionTiming(duration: 0, steps: 6, settleMS: 60),
         MCPService.MotionTiming(duration: 1.2, steps: 60, settleMS: 60)),
        ("scroll", .scroll,
         .init(duration: 0.12, steps: 8, settleMS: 180),
         .init(duration: 0.55, steps: 18, settleMS: 180))
    ] {
        #expect(try MCPService.motionTiming(motion, [:]) == fast)
        #expect(try MCPService.motionTiming(motion, ["speed": "fast"]) == fast)
        #expect(try MCPService.motionTiming(motion, ["speed": "smooth"]) == smooth)
        let tool = try #require(MCPService.tools.first { $0.name == name })
        let fields = try #require(tool.inputSchema.objectValue?["properties"]?.objectValue)
        #expect(fields["speed"]?.objectValue?["default"] == "fast")
        #expect(fields["duration"]?.objectValue?["default"] == .double(fast.duration))
        #expect(fields["steps"]?.objectValue?["default"] == .int(fast.steps))
        #expect(fields["settle_ms"]?.objectValue?["default"] == .int(fast.settleMS))
        #expect(fields["capture_after"] == nil)
    }
}

@Test func explicitMotionParametersOverrideOnlyTheSpecifiedSettings() throws {
    let animated = try MCPService.motionTiming(.move, ["duration": 0.09])
    #expect(animated == .init(duration: 0.09, steps: 6, settleMS: 60))
    let move = try MCPService.motionTiming(.move, ["speed": "smooth", "duration": 0])
    #expect(move == .init(duration: 0, steps: 60, settleMS: 60))
    let scroll = try MCPService.motionTiming(.scroll, ["steps": 2, "settle_ms": 0])
    #expect(scroll == .init(duration: 0.12, steps: 2, settleMS: 0))
}

@Test func invalidMotionSettingsFailBeforeInput() {
    let invalid: [[String: Value]] = [
        ["speed": "turbo"], ["speed": false], ["duration": -0.1], ["duration": 4],
        ["duration": .double(.nan)], ["steps": 1], ["steps": 81], ["steps": "6"],
        ["settle_ms": -1], ["settle_ms": 5001], ["settle_ms": "0"]
    ]
    for arguments in invalid {
        #expect(throws: VisualComputerUseError.self) {
            _ = try MCPService.motionTiming(.scroll, arguments)
        }
    }
}

@Test func deadlinesAreRelativeToAnimationStart() {
    let schedule = ComputerController.MotionSchedule(seconds: 0.09, count: 6)
    #expect(schedule.deadline(at: 0) == schedule.start)
    #expect(schedule.deadline(at: 3) == schedule.start + .milliseconds(54))
    #expect(schedule.deadline(at: 5) == schedule.start + .milliseconds(90))
    let instant = ComputerController.MotionSchedule(seconds: 0, count: 80)
    #expect(instant.deadline(at: 79) == instant.start)
}

@Test func boundaryTargetsRemainExactAndScrollPreservesBothDirections() throws {
    let target = PointDTO(x: 0, y: 0)
    for speed in ["fast", "smooth"] {
        let move = try MCPService.motionTiming(.move, ["speed": .string(speed)])
        let points = ComputerController.virtualTrajectory(
            from: PointDTO(x: 1024, y: 512), to: target, steps: move.steps
        )
        #expect(points.last == target)
        let scroll = try MCPService.motionTiming(.scroll, ["speed": .string(speed)])
        for total in [Int32(-1200), -1, 0, 1, 350, 1200] {
            let deltas = ComputerController.smoothScrollDeltas(total: total, steps: scroll.steps)
            #expect(deltas.count == scroll.steps)
            #expect(deltas.reduce(0, +) == total)
        }
    }
}
