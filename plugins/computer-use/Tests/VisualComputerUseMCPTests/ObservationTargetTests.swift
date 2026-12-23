import CoreGraphics
import Foundation
import MCP
import Testing
@testable import VisualComputerUseMCP

@Test func matchingDraftIsNotADeliveryReceipt() throws {
    let target = ReceiptTarget(pid: 42, windowID: 77, action: "click")
    let result = VisualResponse(state: .textVisible, samples: 4, elapsedMS: 310)
    let draft = try TextExpectation("A short note")
    let typed = try TextExpectation("A  short note").hashValue
    func app(_ id: UInt32 = 77, restricted: Bool = false) -> ActiveApplicationDTO {
        .init(name: nil, bundleIdentifier: nil, processIdentifier: 42, windowID: id,
              windowFrame: nil, windowSharingDisabled: restricted, windowTitle: nil)
    }
    let echo = target.classify(result, app: app(), expected: draft, typedLineHash: typed)
    #expect(echo.state == .textEcho)
    #expect(echo.guidance.contains("Do not resend"))
    #expect(echo.elapsedMS == 310 && echo.samples == 4)
    #expect(target.classify(result, app: app(78), expected: draft, typedLineHash: typed).state == .textPending)
    #expect(target.classify(result, app: app(restricted: true), expected: draft, typedLineHash: typed).state == .textPending)
    let status = try TextExpectation("Message delivered")
    #expect(target.classify(result, app: app(), expected: status, typedLineHash: typed) == result)
    let typing = ReceiptTarget(pid: 42, windowID: 77, action: "type_text")
    #expect(typing.classify(result, app: app(), expected: draft, typedLineHash: typed) == result)
}

@Test func observationTokenRejectsOutOfOrderAndConsumedResults() throws {
    let id = UUID().uuidString
    try MCPService.requireCurrentObservation(.string(id), current: id)
    try MCPService.requireCurrentObservation(nil, current: nil)
    for stale in [Value.string("previous"), .int(1), .string("")] {
        #expect(throws: VisualComputerUseError.self) {
            try MCPService.requireCurrentObservation(stale, current: id)
        }
    }
    #expect(throws: VisualComputerUseError.self) {
        try MCPService.requireCurrentObservation(.string(id), current: nil)
    }
    let workflows = ["workflow_run", "workflow_upload", "workflow_commit", "workflow_verify"]
    let allowed = ["move_mouse", "click", "scroll", "type_text", "enter_file_path", "select_file", "run_visual_steps",
                   "key_press", "activate_application", "workflow_learn"] + workflows
    for tool in MCPService.tools {
        let fields = try #require(tool.inputSchema.objectValue?["properties"]?.objectValue)
        #expect((fields["observation_id"] != nil) == allowed.contains(tool.name))
        if workflows.contains(tool.name) {
            #expect(tool.inputSchema.objectValue?["required"]?.arrayValue?.contains("observation_id") == true)
        }
    }
}

@Test func switchingWindowsWithinTheSameApplicationInvalidatesInput() throws {
    func target(window: UInt32? = 5, display: UInt32 = 2, session: UInt64 = 7, input: UInt64 = 1, pointer: UInt64 = 0) -> ObservedDesktop {
        ObservedDesktop(
            app: .init(name: "Test", bundleIdentifier: nil, processIdentifier: 42, windowID: window, windowFrame: nil, windowSharingDisabled: nil, windowTitle: "Draft"),
            displays: [.init(
                id: display, isMain: true, frame: .init(x: 0, y: 0, width: 800, height: 600),
                nativePixelWidth: 800, nativePixelHeight: 600, nativePixelsPerPointX: 1, nativePixelsPerPointY: 1
            )],
            revision: .init(session: session, input: input, pointer: pointer)
        )
    }
    let original = target()
    try original.validate(target())
    #expect(original.canContinueTyping(at: target(input: 2), postedKeys: 1))
    #expect(!original.canContinueTyping(at: target(input: 3), postedKeys: 1))
    #expect(!original.canContinueTyping(at: target(pointer: 1), postedKeys: 1))
    for changed in [target(window: 6), target(window: nil), target(display: 3), target(session: 8), target(input: 2), target(pointer: 1)] {
        #expect(throws: VisualComputerUseError.self) { try original.validate(changed) }
    }
}

@Test func untitledDialogWinsOverTheDocumentBehindIt() {
    func window(_ id: Int, _ layer: Int, _ owner: Int, _ title: String) -> [String: Any] {
        [
            kCGWindowOwnerPID as String: NSNumber(value: owner),
            kCGWindowLayer as String: NSNumber(value: layer),
            kCGWindowNumber as String: NSNumber(value: id),
            kCGWindowName as String: title
        ]
    }
    let windows = [window(1, 0, 9, "Other"), window(2, 5, 42, "Overlay"), window(3, 0, 42, ""), window(4, 0, 42, "Draft")]
    let front = ComputerController.applicationDTO(name: "App", bundle: nil, pid: 42, windows: windows)
    #expect(front.windowID == 3 && front.windowTitle == nil)
    #expect(ComputerController.applicationDTO(name: nil, bundle: nil, pid: 11, windows: windows).windowID == nil)
}

@Test func hiddenForegroundContentCannotAuthorizeInputThroughTheWindow() throws {
    func target(sharing: UInt32, x: CGFloat = 20) -> ObservedDesktop {
        let app = ComputerController.applicationDTO(name: "App", bundle: nil, pid: 42, windows: [[
            kCGWindowOwnerPID as String: 42, kCGWindowLayer as String: 0,
            kCGWindowNumber as String: 9, kCGWindowName as String: "Document",
            kCGWindowSharingState as String: sharing,
            kCGWindowBounds as String: CGRect(x: x, y: 40, width: 400, height: 300).dictionaryRepresentation
        ]])
        #expect(app.windowTitle == (sharing == 0 ? nil : "Document"))
        return ObservedDesktop(app: app, displays: [], revision: .init(session: 0, input: 0, pointer: 0))
    }
    let hidden = target(sharing: 0)
    let visible = target(sharing: 1)
    #expect(throws: VisualComputerUseError.self) { try hidden.validate(hidden) }
    #expect(throws: VisualComputerUseError.self) { try hidden.validate(hidden, pointer: .init(x: 128, y: 96)) }
    #expect(throws: VisualComputerUseError.self) { try hidden.validate(visible) }
    #expect(throws: VisualComputerUseError.self) { try visible.validate(target(sharing: 1, x: 30)) }
    try hidden.validate(hidden, activating: true)
    try hidden.validate(hidden, pointer: .init(x: 50, y: 10))
    try visible.validate(visible)
}

@Test func sharedTitleBarCannotAuthorizeProtectedContent() throws {
    func window(_ id: Int, _ frame: CGRect, shared: Bool, owner: Int = 42) -> [String: Any] {
        [
            kCGWindowOwnerPID as String: owner, kCGWindowNumber as String: id,
            kCGWindowBounds as String: frame.dictionaryRepresentation, kCGWindowLayer as String: 0,
            kCGWindowSharingState as String: shared ? 1 : 0
        ]
    }
    let bar = window(1, CGRect(x: -2560, y: 0, width: 2560, height: 32), shared: true)
    let body = window(2, CGRect(x: -2560, y: 30, width: 2560, height: 1570), shared: false)
    let sheet = window(3, CGRect(x: -1900, y: 210, width: 640, height: 560), shared: true)
    let app = ComputerController.applicationDTO(name: nil, bundle: nil, pid: 42, windows: [bar, body])
    #expect(app.windowSharingDisabled == true && app.windowID == 2)
    let document = window(5, CGRect(x: -2560, y: 32, width: 2560, height: 1568), shared: true)
    let active = ComputerController.applicationDTO(name: nil, bundle: nil, pid: 42, windows: [bar, document])
    #expect(active.windowID == 5 && active.windowSharingDisabled == false)
    let offset = window(6, CGRect(x: -2560, y: 80, width: 2560, height: 1520), shared: true)
    #expect(ComputerController.applicationDTO(name: nil, bundle: nil, pid: 42, windows: [bar, offset]).windowID == 1)
    #expect(ComputerController.applicationDTO(name: nil, bundle: nil, pid: 42, windows: [sheet, bar, document]).windowID == 3)
    let target = ObservedDesktop(app: app, displays: [], revision: .init(session: 0, input: 0, pointer: 0))
    #expect(throws: VisualComputerUseError.self) { try target.validate(target) }

    let dialog = ComputerController.applicationDTO(name: nil, bundle: nil, pid: 42, windows: [sheet, bar, body])
    #expect(dialog.windowSharingDisabled == false && dialog.windowID == 3)
    try ComputerController.validatePointer(.init(x: -1800, y: 250), windows: [sheet, bar, body])
    try ComputerController.validatePointer(.init(x: -500, y: 14), windows: [sheet, bar, body])
    let other = window(4, CGRect(x: 0, y: 0, width: 900, height: 800), shared: true, owner: 99)
    #expect(throws: VisualComputerUseError.self) {
        try ComputerController.validatePointer(.init(x: -500, y: 350), windows: [other, sheet, bar, body])
    }
}
