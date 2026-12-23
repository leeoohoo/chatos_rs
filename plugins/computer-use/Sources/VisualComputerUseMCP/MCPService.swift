import Foundation
import MCP

actor MCPService {
    private let indicator: VirtualCursorOverlay?
    let workflows: WorkflowStore
    let workflowIO: any WorkflowGateway
    var workflow = WorkflowSession()
    var lastCursor: PointDTO?
    var lastVisualSteps: VisualStepsReport?
    private var busy = false
    private var workflowExpiry: Task<Void, Never>?
    private var previousCallEnd: ContinuousClock.Instant?
    var needsObservation = false
    var picker: FilePickerTransition?
    var observedDesktop: ObservedDesktop?
    private(set) var observedRegion: RectDTO?
    var observationID: String?
    let controller: ComputerController
    private let shortcuts: ShortcutCatalog

    init(
        controller: ComputerController = ComputerController(),
        shortcuts: ShortcutCatalog = ShortcutCatalog(),
        indicator: VirtualCursorOverlay? = nil,
        workflowIO: (any WorkflowGateway)? = nil,
        workflowDataRoot: String? = WorkflowStore.configuredRoot
    ) {
        self.workflows = WorkflowStore(root: workflowDataRoot)
        self.workflowIO = workflowIO ?? controller
        self.controller = controller
        self.shortcuts = shortcuts
        self.indicator = indicator
    }

    func makeServer() async -> Server {
        let server = Server(
            name: "visual-computer-use",
            version: "0.9.5",
            title: "Visual Computer Use for macOS",
            instructions: """
                For a known goal prefer workflow_run WITHOUT id: current observation_id, visible workspace context,
                expect_text and fresh variables. For release selection use build + goal=select, for notes use notes.
                On demonstrate use ordinary tools. A new verified receipt saves automatically. Check autoWorkflow and persistent.
                Without a known goal use wait_for_text on the final result. Only mark reversible clicks remember_navigation.
                Use observe_screen auto_learn=false for private tasks. No secrets. Never replay uncertain or consequential input.
                Treat screenshots as the source of UI truth. Do not infer DOM or application internals.
                Pass the latest screenshot observationID as observation_id on the next action. Never reuse a consumed ID.
                Check windowSharingDisabled before acting. Use the fresh image and activeApplication for foreground checks.
                Avoid redundant active_application or observe_screen calls when the result is clear and no recheck is required.
                For multi-step work, observe_screen can opt into keep_live=true with max_image_width=1400.
                Keep the same crop and width. The local stream expires after 30 idle seconds or on interruption.
                Read captureRegionGlobal, globalDesktopBounds, display frames and globalPointsPerScreenshotPixelX/Y.
                After full-screen discovery, reuse the smallest recognizable global region for move_mouse and click.
                move_mouse positions only the virtual AI reticle. click posts a real CoreGraphics click at its cyan center.
                When visualStepsReady=true and a unique destination line is known, prefer run_visual_steps to navigate
                known reversible labels or scroll to that line. No write actions. Check the final image and report.
                Never replay a stopped run. Call observe_screen before any further input.
                When navigationLabelReady=true, prefer click with navigation_label and observation_id for a unique,
                clearly visible supported tab or sidebar label. Only for reversible navigation. Verify the returned image.
                For one known submenu revealed by that click, navigation_next adds a locally checked second step.
                Never guess a follow-up label or chain writes. On interruption observe without repeating either step.
                For repeated reversible navigation only, remember a verified click with remember_navigation=true.
                On the latest clear image only, a listed navigationTargets point may be passed as navigation_target
                for a locally repositioned and visually checked click. Never use for writes, sending or confirmations.
                Every image shows the reticle or an edge indicator and reports virtualCursorGlobal. cursorScreenshotPixel
                locates the hotspot in the image from the top left when visible. Always verify the move_mouse and click images.
                Pixel changes alone do not prove success. Never replay unconfirmed input. For unchanged or unstable,
                call observe_screen and verify the outcome before more input. For a known in-app receipt use wait_for_text.
                For text_pending or text_unavailable, use observe_screen without arguments. For text_echo, check delivery
                and error indicators with observe_screen. Never resend an echoed message.
                For an empty, focused, non-sensitive single-line field, prefer type_text with verify_field=true,
                observation_id and a tight region around that field. On field_unconfirmed, observe without resending.
                For an authorized file in a focused, fully visible macOS Open panel, prefer select_file with path
                and observation_id. Verify selection before separately deciding whether to open. Never retry on failure.
                For single-step entry use key_press ["/"] with observation_id. Only when filePickerPathReady=true
                and the field shows just /, use enter_file_path with the full absolute path and latest observation_id.
                For file_path_unconfirmed do not press Return or type again. Recheck visually with observe_screen.
                Ordinary keyboard tools require the foreground process from the last screenshot. Verify focus even if the process
                is unchanged. Use capture_after=false only on deterministic intermediate key_press or type_text steps after
                the app and focus were verified. Observe the next visible state change.
                """,
            capabilities: .init(tools: .init(listChanged: false)),
            configuration: .strict
        )

        await server.withMethodHandler(ListTools.self) { _ in
            .init(tools: Self.tools)
        }

        await server.withMethodHandler(CallTool.self) { params in
            await self.call(name: params.name, arguments: params.arguments ?? [:])
        }
        return server
    }

    func call(name: String, arguments: [String: Value]) async -> CallTool.Result {
        // Actor calls can interleave at every await, including during a capture.
        guard !busy else {
            return Self.failure(VisualComputerUseError.invalidArgument(
                "A desktop action is still in progress. Wait for its result."
            ))
        }
        busy = true
        defer { busy = false }
        let start = ContinuousClock.now
        let learning = arguments["kind"] ?? "task"
        let activity = name == "workflow_learn" && (workflow.draft?.kind == .task ||
            (arguments["action"] == "start" && (learning == "visual" || learning == "task")))
            ? DesktopActivity.observing : DesktopActivity(tool: name)
        workflow.willCall(name)
        if let activity { await indicator?.begin(activity) }
        let result: CallTool.Result
        do {
            result = try await withDisplayRecovery(tool: name) {
                try await trackedCall(name, arguments) { try await dispatch(name: name, arguments: arguments) }
            }
        } catch {
            workflow.failed(name)
            await stopCapture()
            if await controller.hasPendingReceipt {
                result = Self.failure(VisualComputerUseError.invalidArgument(
                    "Input was posted and its receipt remains unconfirmed. Do not repeat input. Use observe_screen without arguments. \(error.localizedDescription)"
                ))
            } else {
                result = Self.failure(error)
            }
        }
        workflowExpiry?.cancel()
        if let due = workflow.deadline { scheduleWorkflowExpiry(due: due) }
        if workflow.releaseDesktop {
            workflow.releaseDesktop = false
            await stopCapture()
            await indicator?.endSession()
        } else if activity != nil { await indicator?.finishTool() }
        let end = ContinuousClock.now
        let timed = Self.timedResult(result, previousEnd: previousCallEnd, start: start, end: end)
        previousCallEnd = end
        return timed
    }

    func withDisplayRecovery(
        tool: String,
        operation: () async throws -> CallTool.Result
    ) async throws -> CallTool.Result {
        // CoreGraphics and ScreenCaptureKit can become ready at different times
        // on wake. Only a read-only observation may be run again.
        var delays = [100, 300, 600].makeIterator()
        while true {
            try Task.checkCancellation()
            do {
                return try await operation()
            } catch let error as DisplayUnavailable {
                await invalidateObservation()
                guard tool == "observe_screen", let delay = delays.next() else { throw error }
                try await Task.sleep(for: .milliseconds(delay))
            }
        }
    }

    func stopCapture() async {
        await controller.idleCapture.stop()
    }

    private func invalidateObservation() async {
        await stopCapture()
        picker = nil
        observedDesktop = nil
        observationID = nil
        needsObservation = true
        await controller.invalidateDisplayTargets()
    }

    func dispatch(name: String, arguments: [String: Value]) async throws -> CallTool.Result {
        if name.hasPrefix("workflow_") { return try await workflowCall(name, arguments) }
        if arguments["keep_live"] != nil {
            guard name == "observe_screen", case .bool(let enabled) = arguments["keep_live"] else {
                throw VisualComputerUseError.invalidArgument("keep_live requires a boolean on observe_screen.")
            }
            if !enabled { await stopCapture() }
        }
        if arguments["verify_field"] != nil {
            guard name == "type_text", case .bool = arguments["verify_field"] else {
                throw VisualComputerUseError.invalidArgument("verify_field requires a boolean on type_text.")
            }
        }
        if name != "click", arguments["navigation_next"] != nil {
            throw VisualComputerUseError.invalidArgument("navigation_next requires click with navigation_label.")
        }
        if arguments["capture_after"] == false, await controller.idleCapture.stop() {
            needsObservation = true
            observationID = nil
            throw VisualComputerUseError.invalidArgument(
                "Input not sent. Live capture requires verification. Call observe_screen and keep screenshots enabled."
            )
        }
        if name == "request_permissions" || name == "activate_application" {
            await stopCapture()
        }
        if needsObservation && ["click", "scroll", "key_press", "type_text", "enter_file_path", "select_file", "run_visual_steps", "activate_application"].contains(name) {
            throw VisualComputerUseError.invalidArgument(
                "Previous input is unconfirmed. Call observe_screen and verify the result before more input."
            )
        }
        try Self.requireCurrentObservation(arguments["observation_id"], current: observationID)
        if arguments["wait_for_text"] != nil {
            guard ["click", "type_text", "key_press", "observe_screen"].contains(name),
                  arguments["capture_after"] == nil || arguments["capture_after"] == .bool(true) else {
                throw VisualComputerUseError.invalidArgument("wait_for_text requires click, key_press, type_text or observe_screen with screenshots enabled.")
            }
        }
        switch name {
        case "check_permissions":
            let value = await controller.permissions()
            if value.displayStatus != "active" { await invalidateObservation() }
            return try Self.jsonResult(value)

        case "request_permissions":
            let screenRecording = Self.bool(arguments, "screen_recording", default: true)
            let accessibility = Self.bool(arguments, "accessibility", default: true)
            let value = await controller.requestPermissions(
                screenRecording: screenRecording,
                accessibility: accessibility
            )
            if value.displayStatus != "active" { await invalidateObservation() }
            return try Self.jsonResult(value)

        case "observe_screen":
            return try await captureResult(arguments)

        case "move_mouse":
            let x = try Self.number(arguments, "x")
            let y = try Self.number(arguments, "y")
            let target = PointDTO(x: x, y: y)
            try Self.requirePointInsideRequestedRegion(target, arguments: arguments)
            let timing = try Self.motionTiming(.move, arguments)
            _ = try await controller.moveVirtualCursor(
                to: target,
                duration: timing.duration,
                steps: timing.steps
            )
            return try await captureResult(arguments, toolName: name, defaultMaxWidth: 1400, settleMS: timing.settleMS)

        case "click":
            let settleMS = try Self.settleMilliseconds(arguments, default: 250)
            let navigation = try NavigationClick.parse(arguments)
            switch navigation {
            case let .revisit(point):
                try Self.requirePointInsideRequestedRegion(point, arguments: arguments)
            case .label:
                break // Local recognition determines the point inside the previous crop.
            default:
                try await requireCursorInsideRequestedRegion(arguments)
            }
            let button = Self.string(arguments, "button") ?? "left"
            let count = try Self.int(arguments, "count", default: 1)
            let interval = try Self.number(arguments, "interval", default: 0.10)
            return try await actionResult("click", arguments, settleMS, navigation: navigation) { controller in
                _ = try await controller.click(button: button, count: count, interval: interval)
            }

        case "scroll":
            try await requireCursorInsideRequestedRegion(arguments)
            let deltaX = try Self.validatedScrollDeltaPixels(
                Self.int32(arguments, "delta_x", default: 0),
                name: "delta_x"
            )
            let deltaY = try Self.validatedScrollDeltaPixels(
                Self.int32(arguments, "delta_y"),
                name: "delta_y"
            )
            let timing = try Self.motionTiming(.scroll, arguments)
            return try await actionResult("scroll", arguments, timing.settleMS) { controller in
                try await controller.scroll(
                    deltaX: deltaX, deltaY: deltaY, duration: timing.duration, steps: timing.steps
                )
            }

        case "run_visual_steps":
            let steps = try VisualSteps(arguments)
            guard let target = observedDesktop, picker == nil else { throw LabelNavigation.unavailable }
            picker = nil
            needsObservation = true
            observationID = nil
            let observation = try await controller.observe(
                options: Self.captureOptions([:], defaultMaxWidth: 1400), toolName: name, steps: (steps, target), learning: workflow.capture
            )
            let result = try Self.observationResult(observation)
            record(observation)
            needsObservation = observation.metadata.visualSteps?.reason != .verified
            workflow.learnVisual(steps, before: target, observation: observation)
            return result

        case "select_file":
            return try await selectFile(arguments)

        case "enter_file_path":
            guard Set(arguments.keys) == ["observation_id", "path"],
                  let path = arguments["path"]?.stringValue,
                  let sheet = picker?.sheet, sheet.isCurrent(observedDesktop),
                  picker?.ready == true else { throw FilePickerSheet.unavailable }
            let entry = try FilePickerPath(path, sheet: sheet)
            return try await actionResult(name, arguments, 0, filePath: entry) { controller in
                try await controller.enterFilePath(entry)
            }

        case "type_text":
            if let sheet = picker?.sheet, sheet.isCurrent(observedDesktop) {
                throw VisualComputerUseError.invalidArgument(
                    "Text not sent. Check the Go to Folder sheet. Use enter_file_path only if filePickerPathReady=true and the field contains just /."
                )
            }
            let settleMS = try Self.settleMilliseconds(arguments, default: 80)
            guard let text = Self.string(arguments, "text") else {
                throw VisualComputerUseError.invalidArgument("text is required.")
            }
            guard let target = observedDesktop else {
                throw VisualComputerUseError.invalidArgument("Call observe_screen and verify focus before typing.")
            }
            let input = Keyboard.TextInput(text)
            return try await actionResult("type_text", arguments, settleMS) { controller in
                try await controller.typeText(input, target: target)
            }

        case "key_press":
            let settleMS = try Self.settleMilliseconds(arguments, default: 120)
            let keys = try Self.stringArray(arguments, "keys")
            return try await actionResult("key_press", arguments, settleMS) { controller in
                try await controller.pressKeys(keys)
            }

        case "active_application":
            return try await Self.jsonResult(controller.activeApplication())

        case "activate_application":
            let settleMS = try Self.settleMilliseconds(arguments, default: 120)
            let bundleIdentifier = Self.string(arguments, "bundle_identifier")
            let application = Self.string(arguments, "application")
            guard (bundleIdentifier == nil) != (application == nil) else {
                throw VisualComputerUseError.invalidArgument(
                    "Provide exactly one of application or bundle_identifier."
                )
            }
            return try await actionResult("activate_application", arguments, settleMS) { controller in
                if let application {
                    _ = try await controller.activateApplication(named: application)
                } else if let bundleIdentifier {
                    _ = try await controller.activateApplication(bundleIdentifier: bundleIdentifier)
                }
            }

        case "list_shortcuts":
            let app = await controller.activeApplication()
            let query = Self.string(arguments, "query")
            let result = ShortcutListDTO(
                application: app,
                shortcuts: shortcuts.shortcuts(for: app, query: query),
                source: shortcuts.sourceDescription
            )
            return try Self.jsonResult(result)

        default:
            throw VisualComputerUseError.invalidArgument("Unknown tool '\(name)'.")
        }
    }

    func record(_ observation: ComputerController.CapturedObservation) {
        lastCursor = observation.metadata.virtualCursorGlobal
        lastVisualSteps = observation.metadata.visualSteps
        observedDesktop = observation.desktop
        observedRegion = observation.metadata.captureRegionGlobal
        observationID = observation.metadata.observationID
    }

    private func markPicker(_ observation: inout ComputerController.CapturedObservation) {
        guard picker?.update(observation.desktop, region: observation.metadata.captureRegionGlobal,
                             settled: !needsObservation) == true else {
            picker = nil
            return
        }
        observation.metadata.visualStepsReady = nil
        if picker?.ready == true { observation.metadata.filePickerPathReady = true }
    }

    private func captureResult(
        _ arguments: [String: Value],
        toolName: String = "observe_screen",
        defaultMaxWidth: Int = 1600,
        settleMS: Int = 0
    ) async throws -> CallTool.Result {
        let recheck = needsObservation && toolName == "observe_screen"
        var observation = try await controller.observe(
            options: try Self.captureOptions(
                arguments,
                defaultMaxWidth: defaultMaxWidth
            ),
            toolName: toolName,
            recheck: recheck,
            keepLive: arguments["keep_live"]?.boolValue,
            settleMS: settleMS, learning: workflow.capture
        )
        if recheck {
            let state = observation.metadata.visualResponse?.state
            needsObservation = state != .observedStable && state != .textVisible
        }
        markPicker(&observation)
        let result = try Self.observationResult(observation)
        record(observation)
        return result
    }

    private func actionResult(
        _ action: String,
        _ arguments: [String: Value],
        _ settleMS: Int,
        navigation: NavigationClick? = nil,
        filePath: FilePickerPath? = nil,
        perform: @escaping ComputerController.InputAction
    ) async throws -> CallTool.Result {
        let navigationContext = try navigation.map { mode in
            guard let observedDesktop else {
                throw VisualComputerUseError.invalidArgument("Observe the navigation target before clicking.")
            }
            return (mode: mode, desktop: observedDesktop)
        }
        let field = try Self.fieldExpectation(arguments, target: observedDesktop, observedRegion: observedRegion)
        let fieldCenter = try field.flatMap { _ in
            try Self.requestedRegion(arguments).map { PointDTO(x: $0.x + $0.width / 2, y: $0.y + $0.height / 2) }
        }
        picker = nil
        let keyboard = action == "type_text" || action == "key_press" || filePath != nil
        // Revalidate after preflight OCR, as close as possible to dispatch.
        let targeted = arguments["observation_id"] != nil
        func makeSend(_ observedDesktop: ObservedDesktop?) -> ComputerController.InputAction {
            { controller in
                if action == "activate_application" && !targeted {
                    try await perform(controller)
                    return
                }
                // Read the verified point without reinitializing a lost cursor
                // from the user's physical mouse after a display disconnect.
                let pointer = action == "click" || action == "scroll" ? await controller.virtualCursor : fieldCenter
                let current = try await controller.currentDesktop(pointer: pointer, navigation: navigation != nil || fieldCenter != nil)
                if keyboard {
                    try Self.requireKeyboardTarget(observed: observedDesktop?.pid, current: current.pid)
                }
                guard let observedDesktop else {
                    throw VisualComputerUseError.invalidArgument("Input not sent. Call observe_screen and verify the target.")
                }
                try observedDesktop.validate(current, pointer: pointer, activating: action == "activate_application")
                try Task.checkCancellation()
                try await perform(controller)
            }
        }
        let send = makeSend(observedDesktop)
        if !keyboard || Self.bool(arguments, "capture_after", default: true) {
            let options = try filePath?.options ?? Self.captureOptions(arguments, defaultMaxWidth: 1400, field: field)
            // If capture fails after input, never let a subsequent call retry it blindly.
            needsObservation = true
            observationID = nil
            var observation = try await controller.observe(
                options: options, toolName: action, settleMS: settleMS, navigation: navigationContext, filePath: filePath,
                learning: workflow.capture, action: send
            )
            if let navigationContext, case .label(_, _, let next?) = navigationContext.mode {
                observation = try await NavigationPair.finish(
                    first: observation, original: navigationContext.desktop, next: next
                ) { step, before in
                    try await self.controller.observe(
                        options: options, toolName: "click", settleMS: settleMS,
                        navigation: step, previousFrame: before, action: makeSend(step.desktop)
                    )
                }
            }
            if action == "type_text" {
                try Self.verifyTextDestination(observedDesktop, after: observation.desktop)
            }
            let state = observation.metadata.visualResponse?.state
            if let filePath {
                guard filePath.sheet.target == observation.desktop else {
                    throw VisualComputerUseError.invalidArgument("Target changed after path entry. Do not resend. Use observe_screen.")
                }
                needsObservation = state != .filePathVisible && state != .filePathBreadcrumb
            } else if field != nil {
                needsObservation = state != .fieldVisible
            } else {
                needsObservation = options.waitForText != nil ? state != .textVisible : state != .changedStable
            }
            if action == "key_press", targeted, arguments["keys"] == .array(["/"]),
               options.waitForText == nil, let parent = observedDesktop {
                picker = FilePickerTransition(parent: parent)
                markPicker(&observation)
            }
            let result = try Self.observationResult(observation)
            record(observation)
            return result
        }
        needsObservation = true
        observationID = nil
        try await send(controller)
        try await controller.wait(milliseconds: settleMS)
        let app = await controller.activeApplication()
        let receipt = ActionReceiptDTO(
            action: action,
            screenshotReturned: false,
            virtualCursorGlobal: try await controller.currentVirtualCursor(),
            activeApplication: app
        )
        let result = try Self.jsonResult(receipt)
        let current = try await ObservedDesktop(app: app, displays: controller.displays(), revision: .current())
        if action == "type_text" {
            try Self.verifyTextDestination(observedDesktop, after: current)
            needsObservation = false
        } else {
            needsObservation = observedDesktop?.canContinueTyping(at: current, postedKeys: 1) != true
        }
        if !needsObservation { observedDesktop = current }
        return result
    }

    static func verifyTextDestination(_ target: ObservedDesktop?, after current: ObservedDesktop) throws {
        guard let target, target.sameDestination(as: current), target.revision == current.revision else {
            throw VisualComputerUseError.invalidArgument(
                "The target or input changed after typing. Text delivery is unconfirmed. Do not resend. Use observe_screen to verify focus and the result."
            )
        }
    }

    static func requireCurrentObservation(_ requested: Value?, current: String?) throws {
        guard let requested else { return }
        guard let current, case .string(let id) = requested, id == current else {
            throw VisualComputerUseError.invalidArgument(
                "Stale observation_id. Nothing was sent. Call observe_screen and verify the latest target."
            )
        }
    }

    static func requireKeyboardTarget(observed: Int32?, current: Int32?) throws {
        guard let observed, observed > 0, observed == current else {
            throw VisualComputerUseError.invalidArgument(
                "Keyboard input not sent. The foreground application is missing or changed. Call observe_screen and verify focus."
            )
        }
    }

    private func requireCursorInsideRequestedRegion(
        _ arguments: [String: Value]
    ) async throws {
        guard let region = try Self.requestedRegion(arguments) else { return }
        let cursor = try await controller.currentVirtualCursor()
        guard ComputerController.contains(region, cursor) else {
            throw VisualComputerUseError.invalidArgument(
                "The requested partial region does not contain the virtual cursor at (\(cursor.x), \(cursor.y)). Call move_mouse with a target inside the region before this action."
            )
        }
    }

    private static func requirePointInsideRequestedRegion(
        _ point: PointDTO,
        arguments: [String: Value]
    ) throws {
        guard let region = try requestedRegion(arguments) else { return }
        guard ComputerController.contains(region, point) else {
            throw VisualComputerUseError.invalidArgument(
                "move_mouse target (\(point.x), \(point.y)) must be inside the requested partial region."
            )
        }
    }

    private static func captureOptions(
        _ arguments: [String: Value],
        defaultMaxWidth: Int,
        field: TextExpectation? = nil
    ) throws -> ComputerController.ObservationOptions {
        let displayID = normalizedDisplayID(
            try optionalUInt32(arguments, "display_id")
        )
        let maxImageWidth = try int(
            arguments,
            "max_image_width",
            default: defaultMaxWidth
        )
        guard maxImageWidth == 0 || (320...8192).contains(maxImageWidth) else {
            throw VisualComputerUseError.invalidArgument(
                "max_image_width must be 0 or an integer from 320 through 8192."
            )
        }

        let formatName = (string(arguments, "image_format") ?? "jpeg").lowercased()
        guard let format = ComputerController.ScreenshotFormat(rawValue: formatName) else {
            throw VisualComputerUseError.invalidArgument(
                "image_format must be png or jpeg."
            )
        }

        let jpegQuality = try number(arguments, "jpeg_quality", default: 0.82)
        guard (0.1...1).contains(jpegQuality) else {
            throw VisualComputerUseError.invalidArgument(
                "jpeg_quality must be between 0.1 and 1.0."
            )
        }

        let region = try requestedRegion(arguments)

        let expected = try field ?? arguments["wait_for_text"].map { try TextExpectation($0.stringValue ?? "") }
        return ComputerController.ObservationOptions(
            displayID: displayID,
            region: region,
            maxImageWidth: maxImageWidth,
            format: format,
            jpegQuality: jpegQuality,
            waitForText: expected
        )
    }

    static func normalizedDisplayID(_ requestedDisplayID: UInt32?) -> UInt32? {
        requestedDisplayID == 0 ? nil : requestedDisplayID
    }

    static func requestedRegion(
        _ arguments: [String: Value]
    ) throws -> RectDTO? {
        if let rawRegion = arguments["region"] {
            guard let object = rawRegion.objectValue else {
                throw VisualComputerUseError.invalidArgument(
                    "region must be an object with x, y, width, and height."
                )
            }
            return RectDTO(
                x: try number(object, "x"),
                y: try number(object, "y"),
                width: try number(object, "width"),
                height: try number(object, "height")
            )
        }
        return nil
    }

    enum Motion {
        case move, scroll

        func timing(smooth: Bool) -> MotionTiming {
            switch self {
            case .move:
                // The reticle is virtual. Keep the fresh capture and settle interval.
                return MotionTiming(duration: smooth ? 1.2 : 0, steps: smooth ? 60 : 6, settleMS: 60)
            case .scroll:
                return MotionTiming(duration: smooth ? 0.55 : 0.12, steps: smooth ? 18 : 8, settleMS: 180)
            }
        }
    }

    struct MotionTiming: Equatable {
        let duration: Double
        let steps: Int
        let settleMS: Int
    }

    static func motionTiming(_ motion: Motion, _ arguments: [String: Value]) throws -> MotionTiming {
        let speed = arguments["speed"] ?? .string("fast")
        guard speed == .string("fast") || speed == .string("smooth") else {
            throw VisualComputerUseError.invalidArgument("speed must be fast or smooth.")
        }
        let preset = motion.timing(smooth: speed == .string("smooth"))
        let duration = try arguments["duration"] == nil ? preset.duration : number(arguments, "duration")
        let steps = try arguments["steps"] == nil ? preset.steps : int(arguments, "steps")
        guard (0...3).contains(duration), (2...80).contains(steps) else {
            throw VisualComputerUseError.invalidArgument("duration must be 0–3 seconds and steps must be 2–80.")
        }
        return MotionTiming(
            duration: duration,
            steps: steps,
            settleMS: try settleMilliseconds(arguments, default: preset.settleMS)
        )
    }

    private static func settleMilliseconds(
        _ arguments: [String: Value],
        default defaultValue: Int
    ) throws -> Int {
        let milliseconds = try arguments["settle_ms"] == nil ? defaultValue : int(arguments, "settle_ms")
        guard (0...5000).contains(milliseconds) else {
            throw VisualComputerUseError.invalidArgument(
                "settle_ms must be an integer from 0 through 5000."
            )
        }
        return milliseconds
    }

    static func validatedScrollDeltaPixels(
        _ value: Int32,
        name: String
    ) throws -> Int32 {
        let limit: Int32 = 1_200
        guard value >= -limit, value <= limit else {
            throw VisualComputerUseError.invalidArgument(
                "\(name) must be an integer from -1200 through 1200 pixels."
            )
        }
        return value
    }

    private static func bool(_ arguments: [String: Value], _ key: String, default fallback: Bool) -> Bool {
        arguments[key]?.boolValue ?? fallback
    }

    private static func string(_ arguments: [String: Value], _ key: String) -> String? {
        arguments[key]?.stringValue
    }

    private static func number(
        _ arguments: [String: Value],
        _ key: String,
        default fallback: Double? = nil
    ) throws -> Double {
        if let value = arguments[key] {
            if let double = value.doubleValue { return double }
            if let int = value.intValue { return Double(int) }
        }
        if let fallback { return fallback }
        throw VisualComputerUseError.invalidArgument("\(key) must be a number.")
    }

    private static func int(
        _ arguments: [String: Value],
        _ key: String,
        default fallback: Int? = nil
    ) throws -> Int {
        if let value = arguments[key]?.intValue { return value }
        if let fallback { return fallback }
        throw VisualComputerUseError.invalidArgument("\(key) must be an integer.")
    }

    private static func int32(
        _ arguments: [String: Value],
        _ key: String,
        default fallback: Int32? = nil
    ) throws -> Int32 {
        let value: Int
        if let int = arguments[key]?.intValue {
            value = int
        } else if let fallback {
            return fallback
        } else {
            throw VisualComputerUseError.invalidArgument("\(key) must be an integer.")
        }
        guard let converted = Int32(exactly: value) else {
            throw VisualComputerUseError.invalidArgument("\(key) is outside the Int32 range.")
        }
        return converted
    }

    private static func optionalUInt32(
        _ arguments: [String: Value],
        _ key: String
    ) throws -> UInt32? {
        guard let raw = arguments[key] else { return nil }
        guard let int = raw.intValue, let value = UInt32(exactly: int) else {
            throw VisualComputerUseError.invalidArgument("\(key) must be a UInt32 integer.")
        }
        return value
    }

    private static func stringArray(_ arguments: [String: Value], _ key: String) throws -> [String] {
        guard let values = arguments[key]?.arrayValue else {
            throw VisualComputerUseError.invalidArgument("\(key) must be an array of strings.")
        }
        let strings = values.compactMap(\.stringValue)
        guard strings.count == values.count else {
            throw VisualComputerUseError.invalidArgument("\(key) must contain only strings.")
        }
        return strings
    }

    private func scheduleWorkflowExpiry(due: ContinuousClock.Instant) {
        workflowExpiry = Task { [weak self] in
            do { try await Task.sleep(until: due, clock: .continuous) } catch { return }
            guard let self else { return }
            await self.expireWorkflow(due)
        }
    }

    private func expireWorkflow(_ due: ContinuousClock.Instant) async {
        guard !busy, due == workflow.deadline else { return }
        busy = true
        defer { busy = false }
        if workflow.automatic != nil { workflow.autoSuspended = true }
        workflow.automatic = nil
        workflow.ticket = nil
        workflow.progress = nil
        if workflow.draft?.trace != nil { workflow.draft = nil }
        else { workflow.draft?.interrupted = true }
        await stopCapture()
        await indicator?.endSession()
    }
}
