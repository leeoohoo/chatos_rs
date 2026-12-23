import MCP
import Testing
@testable import VisualComputerUseMCP

@Test func distinguishesSleepingInactiveAndDisconnectedDisplays() {
    for (online, sleeping, expected) in [
        ([UInt32(9)], true, DisplayUnavailable.asleep),
        ([9], false, .inactive),
        ([], false, .offline)
    ] {
        #expect(throws: expected) {
            try ComputerController.activeDisplays(active: { [] }, online: { online }, asleep: { _ in sleeping })
        }
    }
}

@Test func onlyDrawableActiveDisplaysAreTargets() throws {
    let displays = try ComputerController.activeDisplays(
        active: { [1, 2, 3] },
        online: { Issue.record("No fallback query on an active desktop"); return [] },
        asleep: { $0 == 1 },
        describe: { id in
            #expect(id != 1)
            return DisplayDTO(
                id: id, isMain: false,
                frame: .init(x: -800, y: 0, width: id == 2 ? 0 : 800, height: 600),
                nativePixelWidth: 800, nativePixelHeight: 600,
                nativePixelsPerPointX: 1, nativePixelsPerPointY: 1
            )
        }
    )
    #expect(displays.map(\.id) == [3])
}

@Test func observationRecoversWhenCaptureLagsDisplayWake() async throws {
    let service = MCPService()
    var attempts = 0
    _ = try await service.withDisplayRecovery(tool: "observe_screen") {
        attempts += 1
        if attempts == 1 { throw DisplayUnavailable.asleep }
        if attempts == 2 { throw DisplayUnavailable.captureNotReady }
        return CallTool.Result(content: [])
    }
    #expect(attempts == 3)
}

@Test func unavailableDisplayEventuallyStopsObservation() async {
    let service = MCPService()
    var attempts = 0
    await #expect(throws: DisplayUnavailable.asleep) {
        try await service.withDisplayRecovery(tool: "observe_screen") {
            attempts += 1
            throw DisplayUnavailable.asleep
        }
    }
    #expect(attempts == 4)
}

@Test func displayRecoveryNeverReplaysAnAction() async {
    let service = MCPService()
    for tool in ["click", "key_press", "type_text", "enter_file_path", "run_visual_steps", "scroll", "activate_application", "move_mouse"] {
        var attempts = 0
        await #expect(throws: DisplayUnavailable.inactive) {
            try await service.withDisplayRecovery(tool: tool) {
                attempts += 1
                throw DisplayUnavailable.inactive
            }
        }
        #expect(attempts == 1)
    }
}

@Test func observationDoesNotRetryAnInvalidDisplayID() async {
    let service = MCPService()
    var attempts = 0
    await #expect(throws: VisualComputerUseError.self) {
        try await service.withDisplayRecovery(tool: "observe_screen") {
            attempts += 1
            throw VisualComputerUseError.displayNotFound(999)
        }
    }
    #expect(attempts == 1)
}
