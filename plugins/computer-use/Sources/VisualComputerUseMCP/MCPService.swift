import Foundation
import MCP

actor MCPService {
    private var busy = false
    private var needsObservation = false
    private var observedDesktop: ObservedDesktop?
    private var observationID: String?
    private let controller: ComputerController
    private let shortcuts: ShortcutCatalog

    init(
        controller: ComputerController = ComputerController(),
        shortcuts: ShortcutCatalog = ShortcutCatalog()
    ) {
        self.controller = controller
        self.shortcuts = shortcuts
    }

    func makeServer() async -> Server {
        let server = Server(
            name: "visual-computer-use",
            version: "0.9.0",
            title: "Visual Computer Use for macOS",
            instructions: "Treat screenshots as the source of UI truth; do not infer DOM or application internals. Pass the latest screenshot observationID as observation_id on the next action. Never reuse a consumed ID. Check windowSharingDisabled before acting. Every screenshot includes a visibly non-system AI orbit reticle and virtualCursorGlobal. When the cursor is inside the capture, cursorScreenshotPixel gives its top-left-origin image pixel coordinate; otherwise an edge indicator points toward it. After full-screen discovery, reuse the smallest recognizable global region for move_mouse and click to reduce capture and vision latency. Never skip the move_mouse or click image. If visualResponse is unchanged or unstable, call observe_screen and verify the outcome before more input. Never replay unconfirmed input. Pixel changes alone do not prove success. For a known in-app receipt use wait_for_text. For text_pending or text_unavailable, use observe_screen without arguments. For text_echo, verify delivery and error indicators with observe_screen. Never resend an echoed message. Both keyboard tools require the foreground process from the last screenshot. Verify focus even if the process has not changed. key_press and type_text may set capture_after=false only for deterministic intermediate keyboard steps after the app and focus were verified; the next visible state change must still be observed. Read captureRegionGlobal, globalDesktopBounds, display frames, and globalPointsPerScreenshotPixelX/Y from every observation. move_mouse only animates the visible virtual reticle; click posts a real CoreGraphics click at its verified cyan center hotspot.",
            capabilities: .init(tools: .init(listChanged: false)),
            configuration: .strict
        )

        await server.withMethodHandler(ListTools.self) { _ in
            .init(tools: Self.tools)
        }

        await server.withMethodHandler(CallTool.self) { params in
            do {
                return try await self.call(
                    name: params.name,
                    arguments: params.arguments ?? [:]
                )
            } catch {
                return Self.failure(error)
            }
        }
        return server
    }

    private func call(name: String, arguments: [String: Value]) async throws -> CallTool.Result {
        // Actor calls can interleave at every await, including during a capture.
        guard !busy else {
            throw VisualComputerUseError.invalidArgument("A desktop action is still in progress. Wait for its result.")
        }
        busy = true
        defer { busy = false }
        do {
            return try await withDisplayRecovery(tool: name) {
                try await dispatch(name: name, arguments: arguments)
            }
        } catch {
            if await controller.hasPendingReceipt {
                throw VisualComputerUseError.invalidArgument(
                    "Input was posted and its receipt remains unconfirmed. Do not repeat input. Use observe_screen without arguments. \(error.localizedDescription)"
                )
            }
            throw error
        }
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

    private func invalidateObservation() async {
        observedDesktop = nil
        observationID = nil
        needsObservation = true
        await controller.invalidateDisplayTargets()
    }

    private func dispatch(name: String, arguments: [String: Value]) async throws -> CallTool.Result {
        if needsObservation && ["click", "scroll", "key_press", "type_text", "activate_application"].contains(name) {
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
            try await requireCursorInsideRequestedRegion(arguments)
            let button = Self.string(arguments, "button") ?? "left"
            let count = try Self.int(arguments, "count", default: 1)
            let interval = try Self.number(arguments, "interval", default: 0.10)
            return try await actionResult("click", arguments, settleMS) { controller in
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

        case "type_text":
            let settleMS = try Self.settleMilliseconds(arguments, default: 80)
            guard let text = Self.string(arguments, "text") else {
                throw VisualComputerUseError.invalidArgument("text is required.")
            }
            return try await actionResult("type_text", arguments, settleMS) { controller in
                try await controller.typeText(text)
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

    static let tools: [Tool] = baseTools.map(skillGatedTool)

    private static let baseTools: [Tool] = [
        Tool(
            name: "check_permissions",
            title: "Check macOS permissions",
            description: "Check Screen Recording, Accessibility and displayStatus without prompting. Returns each permission's purpose, System Settings deep link, the exact app or executable macOS must authorize, whether a stable app-bundle identity is in use, and restart guidance.",
            inputSchema: objectSchema(),
            annotations: .init(readOnlyHint: true, openWorldHint: false)
        ),
        Tool(
            name: "request_permissions",
            title: "Request macOS permissions",
            description: "Show a native macOS onboarding window for Screen Recording and/or Accessibility. Each card explains why the permission is needed, opens the exact System Settings page, reveals the authorization target in Finder, polls for completion, and explains when the MCP must be reconnected.",
            inputSchema: objectSchema(properties: [
                "screen_recording": .object(["type": "boolean", "default": true]),
                "accessibility": .object(["type": "boolean", "default": true])
            ]),
            annotations: .init(readOnlyHint: false, destructiveHint: false, idempotentHint: true, openWorldHint: false)
        ),
        Tool(
            name: "observe_screen",
            title: "Observe screen",
            description: "Capture a real display or global-point region. After an uncertain action this waits for a steady view. observed_stable still requires visual verification of the previous outcome. Every image returns virtualCursorGlobal and, when inside the capture, cursorScreenshotPixel in top-left-origin image pixels. Read-only crops may show an offscreen edge indicator.",
            inputSchema: objectSchema(properties: receiptProperties(defaultMaxWidth: 1600, acceptsObservation: false)),
            annotations: .init(readOnlyHint: true, openWorldHint: false)
        ),
        Tool(
            name: "move_mouse",
            title: "Move mouse and observe",
            description: "Move only the server-rendered, non-system AI orbit reticle to a global point and return a screenshot. If region is provided, the target must be inside it so the returned crop contains the cyan center hotspot. This does not move the physical macOS cursor.",
            inputSchema: objectSchema(
                properties: mergedProperties([
                    "x": .object(["type": "number"]),
                    "y": .object(["type": "number"])
                ], mergedProperties(motionProperties(.move), captureProperties(defaultMaxWidth: 1400))),
                required: ["x", "y"]
            ),
            annotations: .init(readOnlyHint: false, destructiveHint: false, idempotentHint: true, openWorldHint: true)
        ),
        Tool(
            name: "click",
            title: "Click and observe",
            description: "Post a real CoreGraphics click at the cyan center of the current AI orbit reticle, wait for the UI, and return a screenshot. Call move_mouse and visually verify before each click. Reuse the crop and image width. A missing or changed target blocks the click.",
            inputSchema: objectSchema(properties: mergedProperties([
                "button": .object(["type": "string", "enum": ["left", "right", "middle"], "default": "left"]),
                "count": .object(["type": "integer", "minimum": 1, "maximum": 3, "default": 1]),
                "interval": .object(["type": "number", "minimum": 0, "maximum": 1, "default": 0.10]),
                "settle_ms": settleProperty(default: 250)
            ], receiptProperties(defaultMaxWidth: 1400))),
            annotations: .init(readOnlyHint: false, destructiveHint: true, idempotentHint: false, openWorldHint: true)
        ),
        Tool(
            name: "scroll",
            title: "Scroll and observe",
            description: "Post a smooth sequence of pixel-based CoreGraphics scroll-wheel events at the virtual pointer, then return a fresh screenshot. Positive delta_y scrolls up; negative scrolls down. Use about 200-500 pixels for a normal scroll, observe the result, and repeat instead of attempting one large jump.",
            inputSchema: objectSchema(
                properties: mergedProperties([
                    "delta_y": .object([
                        "type": "integer",
                        "minimum": -1200,
                        "maximum": 1200,
                        "description": "Vertical distance in pixels. Positive scrolls up; negative scrolls down. Prefer 200-500 pixels per observation."
                    ]),
                    "delta_x": .object([
                        "type": "integer",
                        "minimum": -1200,
                        "maximum": 1200,
                        "default": 0,
                        "description": "Horizontal distance in pixels."
                    ])
                ], mergedProperties(motionProperties(.scroll), captureProperties(defaultMaxWidth: 1400))),
                required: ["delta_y"]
            ),
            annotations: .init(readOnlyHint: false, destructiveHint: false, idempotentHint: false, openWorldHint: true)
        ),
        Tool(
            name: "type_text",
            title: "Type text and observe",
            description: "Enter Unicode text through real CoreGraphics keyboard events without changing the clipboard, then optionally observe. This does not inspect or modify DOM, accessibility UI trees, or application internals.",
            inputSchema: objectSchema(
                properties: mergedProperties([
                    "text": .object(["type": "string"]),
                    "settle_ms": settleProperty(default: 80),
                    "capture_after": captureAfterProperty()
                ], receiptProperties(defaultMaxWidth: 1400)),
                required: ["text"]
            ),
            annotations: .init(readOnlyHint: false, destructiveHint: true, idempotentHint: false, openWorldHint: true)
        ),
        Tool(
            name: "key_press",
            title: "Press shortcut and observe",
            description: "Press one real key with optional modifiers. Keep capture_after enabled for navigation or visible state changes; set it to false only for deterministic intermediate chords such as select-all or copy when the app and focus were just verified.",
            inputSchema: objectSchema(
                properties: mergedProperties([
                    "keys": .object([
                        "type": "array",
                        "items": .object(["type": "string"]),
                        "minItems": 1
                    ]),
                    "settle_ms": settleProperty(default: 120),
                    "capture_after": captureAfterProperty()
                ], receiptProperties(defaultMaxWidth: 1400)),
                required: ["keys"]
            ),
            annotations: .init(readOnlyHint: false, destructiveHint: true, idempotentHint: false, openWorldHint: true)
        ),
        Tool(
            name: "active_application",
            title: "Get active application",
            description: "Return public foreground process metadata and the first visible standard window ID, frame, sharing status and available title without inspecting its UI tree or internal state.",
            inputSchema: objectSchema(),
            annotations: .init(readOnlyHint: true, openWorldHint: false)
        ),
        Tool(
            name: "activate_application",
            title: "Activate application and observe",
            description: "Activate a running application by its exact visible name, executable name, or bundle id; alternatively launch or activate an installed application with bundle_identifier. Provide exactly one identifier, then verify the returned screenshot.",
            inputSchema: activationSchema(),
            annotations: .init(readOnlyHint: false, destructiveHint: false, idempotentHint: true, openWorldHint: true)
        ),
        Tool(
            name: "list_shortcuts",
            title: "List known shortcuts",
            description: "List public or user-configured shortcuts for the frontmost application. Execute the returned keys with key_press.",
            inputSchema: objectSchema(properties: [
                "query": .object(["type": "string", "description": "Optional id, title, description, or key filter."])
            ]),
            annotations: .init(readOnlyHint: true, openWorldHint: false)
        )
    ]

    private static func skillGatedTool(_ tool: Tool) -> Tool {
        let requiredSkills = ["visual-computer-use", specialistSkill(for: tool.name)]
        var metadata = tool._meta?.fields ?? [:]
        metadata["chatos/skillGate"] = .object([
            "allOf": .array(requiredSkills.map(Value.string))
        ])

        return Tool(
            name: tool.name,
            title: tool.title,
            description: tool.description,
            inputSchema: tool.inputSchema,
            annotations: tool.annotations,
            outputSchema: tool.outputSchema,
            icons: tool.icons,
            _meta: Metadata(additionalFields: metadata)
        )
    }

    private static func specialistSkill(for toolName: String) -> String {
        switch toolName {
        case "check_permissions", "request_permissions":
            return "visual-safety-verification"
        case "observe_screen", "move_mouse":
            return "visual-observation-targeting"
        case "active_application", "activate_application", "list_shortcuts":
            return "visual-application-focus"
        default:
            return "visual-pointer-keyboard"
        }
    }

    private func captureResult(
        _ arguments: [String: Value],
        toolName: String = "observe_screen",
        defaultMaxWidth: Int = 1600,
        settleMS: Int = 0
    ) async throws -> CallTool.Result {
        let recheck = needsObservation && toolName == "observe_screen"
        let observation = try await controller.observe(
            options: try Self.captureOptions(
                arguments,
                defaultMaxWidth: defaultMaxWidth
            ),
            toolName: toolName,
            recheck: recheck,
            settleMS: settleMS
        )
        let result = try Self.observationResult(observation)
        observedDesktop = observation.desktop
        observationID = observation.metadata.observationID
        if recheck {
            let state = observation.metadata.visualResponse?.state
            needsObservation = state != .observedStable && state != .textVisible
        }
        return result
    }

    private func actionResult(
        _ action: String,
        _ arguments: [String: Value],
        _ settleMS: Int,
        perform: @escaping ComputerController.InputAction
    ) async throws -> CallTool.Result {
        let keyboard = action == "type_text" || action == "key_press"
        // Revalidate after preflight OCR, as close as possible to dispatch.
        let targeted = arguments["observation_id"] != nil
        let send: ComputerController.InputAction = { [observedDesktop] controller in
            if action == "activate_application" && !targeted {
                try await perform(controller)
                return
            }
            // Read the verified point without reinitializing a lost cursor
            // from the user's physical mouse after a display disconnect.
            let pointer = action == "click" || action == "scroll" ? await controller.virtualCursor : nil
            let current = try await controller.currentDesktop(pointer: pointer)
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
        if !keyboard || Self.bool(arguments, "capture_after", default: true) {
            let options = try Self.captureOptions(arguments, defaultMaxWidth: 1400)
            // If capture fails after input, never let a subsequent call retry it blindly.
            needsObservation = true
            observationID = nil
            let observation = try await controller.observe(
                options: options, toolName: action, settleMS: settleMS, action: send
            )
            let result = try Self.observationResult(observation)
            observedDesktop = observation.desktop
            observationID = observation.metadata.observationID
            let state = observation.metadata.visualResponse?.state
            needsObservation = options.waitForText != nil ? state != .textVisible : state != .changedStable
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
        let postedKeys = action == "type_text" ? ComputerController.textInputCommands(
            Self.string(arguments, "text") ?? ""
        ).count : 1
        needsObservation = observedDesktop?.canContinueTyping(at: current, postedKeys: postedKeys) != true
        if !needsObservation { observedDesktop = current }
        return result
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
        defaultMaxWidth: Int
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

        let expected = try arguments["wait_for_text"].map { try TextExpectation($0.stringValue ?? "") }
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

    private static func requestedRegion(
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

    private static func receiptProperties(defaultMaxWidth: Int, acceptsObservation: Bool = true) -> [String: Value] {
        mergedProperties(["wait_for_text": .object([
            "type": "string", "minLength": 2, "maxLength": 128,
            "description": "Optional exact new receipt line expected in this app and crop. Local OCR checks two frames. Input stops if already present. After timeout use observe_screen. Never guess a receipt or use a secret."
        ])], captureProperties(defaultMaxWidth: defaultMaxWidth, acceptsObservation: acceptsObservation))
    }

    private static func captureProperties(
        defaultMaxWidth: Int = 1600,
        acceptsObservation: Bool = true
    ) -> [String: Value] {
        var properties: [String: Value] = [
            "display_id": .object([
                "type": "integer",
                "minimum": 0,
                "description": "Optional CGDirectDisplayID returned by a prior observation. Use 0 or omit this field to select automatically from the requested region, virtual cursor, or main display. Never guess a positive display id."
            ]),
            "region": .object([
                "type": "object",
                "description": "Optional capture rectangle in global macOS point coordinates. It must fit within one display.",
                "properties": .object([
                    "x": .object(["type": "number"]),
                    "y": .object(["type": "number"]),
                    "width": .object(["type": "number", "exclusiveMinimum": 0]),
                    "height": .object(["type": "number", "exclusiveMinimum": 0])
                ]),
                "required": .array(["x", "y", "width", "height"].map(Value.string)),
                "additionalProperties": false
            ]),
            "max_image_width": .object([
                "type": "integer",
                "anyOf": .array([
                    .object(["const": 0]),
                    .object(["minimum": 320, "maximum": 8192])
                ]),
                "default": .int(defaultMaxWidth),
                "description": "Maximum encoded width. Use 0 for native capture width; nonzero values must be at least 320."
            ]),
            "image_format": .object([
                "type": "string",
                "enum": .array(["jpeg", "png"].map(Value.string)),
                "default": "jpeg"
            ]),
            "jpeg_quality": .object([
                "type": "number",
                "minimum": 0.1,
                "maximum": 1,
                "default": 0.82,
                "description": "JPEG quality; ignored when image_format is png."
            ])
        ]
        if acceptsObservation {
            properties["observation_id"] = .object([
                "type": "string",
                "description": "Pass the observationID of the screenshot used for this decision. A stale or consumed observation blocks execution. Omit after capture_after=false."
            ])
        }
        return properties
    }

    private static func mergedProperties(
        _ first: [String: Value],
        _ second: [String: Value]
    ) -> [String: Value] {
        first.merging(second) { current, _ in current }
    }

    enum Motion {
        case move, scroll

        func timing(smooth: Bool) -> MotionTiming {
            switch self {
            case .move:
                return MotionTiming(duration: smooth ? 1.2 : 0.09, steps: smooth ? 60 : 6, settleMS: 60)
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

    private static func motionProperties(_ motion: Motion) -> [String: Value] {
        let preset = motion.timing(smooth: false)
        return [
            "speed": .object([
                "type": "string", "enum": .array(["fast", "smooth"]), "default": "fast",
                "description": "Use smooth for slower visible motion. Explicit duration and steps override the preset."
            ]),
            "duration": .object([
                "type": "number", "default": .double(preset.duration), "minimum": 0, "maximum": 3,
                "description": "Animation duration in seconds."
            ]),
            "steps": .object(["type": "integer", "default": .int(preset.steps), "minimum": 2, "maximum": 80]),
            "settle_ms": settleProperty(default: preset.settleMS)
        ]
    }

    private static func settleProperty(default defaultValue: Int) -> Value {
        .object([
            "type": "integer",
            "minimum": 0,
            "maximum": 5000,
            "default": .int(defaultValue),
            "description": "Minimum wait after input before returning a frame. Visual response checks may wait longer."
        ])
    }

    private static func captureAfterProperty() -> Value {
        .object([
            "type": "boolean",
            "default": true,
            "description": "Return the usual post-action screenshot. Set false only for a deterministic intermediate keyboard step when focus and the active app were just visually verified; the next state-changing step must still be observed."
        ])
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

    private static func observationResult(
        _ observation: ComputerController.CapturedObservation
    ) throws -> CallTool.Result {
        let cursor = observation.metadata.virtualCursorGlobal
        let region = observation.metadata.captureRegionGlobal
        let imagePixel = observation.metadata.cursorScreenshotPixel.map {
            "(\($0.x), \($0.y))"
        } ?? "outside capture"
        let application = observation.metadata.activeApplication
        let applicationName = application.name ?? "unknown"
        let bundleIdentifier = application.bundleIdentifier ?? "unknown"
        let warning = application.windowSharingDisabled == true
            ? "The foreground window disables sharing. Its area may show other windows or wallpaper. Do not act on pixels behind it. "
            : ""
        let guidance = warning + (observation.metadata.visualResponse.map { $0.guidance + " " } ?? "") +
            "observationID: \(observation.metadata.observationID). "
        let summary = guidance + "Active application: \(applicationName) (\(bundleIdentifier)). Virtual mouse global coordinate: (\(cursor.x), \(cursor.y)). Cursor screenshot pixel: \(imagePixel). Screenshot global region: x=\(region.x), y=\(region.y), width=\(region.width), height=\(region.height). Global points per screenshot pixel: x=\(observation.metadata.globalPointsPerScreenshotPixelX), y=\(observation.metadata.globalPointsPerScreenshotPixelY). Cursor visualization: \(observation.metadata.cursorVisualization). Exact metadata is in structuredContent."
        return CallTool.Result(
            content: [
                .text(
                    text: summary,
                    annotations: nil,
                    _meta: nil
                ),
                .image(
                    data: observation.imageData.base64EncodedString(),
                    mimeType: observation.mimeType,
                    annotations: nil,
                    _meta: nil
                )
            ],
            structuredContent: Optional.some(try Value(observation.metadata)),
            isError: false
        )
    }

    private static func objectSchema(
        properties: [String: Value] = [:],
        required: [String] = []
    ) -> Value {
        var schema: [String: Value] = [
            "type": "object",
            "properties": .object(properties),
            "additionalProperties": false
        ]
        if !required.isEmpty {
            schema["required"] = .array(required.map(Value.string))
        }
        return .object(schema)
    }

    private static func activationSchema() -> Value {
        var schema = objectSchema(properties: mergedProperties([
            "application": .object([
                "type": "string",
                "description": "Exact visible name, executable name, or bundle id of a running application, such as QQMusic or com.tencent.QQMusicMac."
            ]),
            "bundle_identifier": .object([
                "type": "string",
                "description": "Bundle identifier of an installed application to launch or activate, such as com.apple.Notes."
            ]),
            "settle_ms": settleProperty(default: 120)
        ], captureProperties(defaultMaxWidth: 1400)))
        guard var object = schema.objectValue else { return schema }
        object["oneOf"] = .array([
            .object(["required": .array([.string("application")])]),
            .object(["required": .array([.string("bundle_identifier")])])
        ])
        schema = .object(object)
        return schema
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

    private static func jsonResult<T: Codable>(_ value: T) throws -> CallTool.Result {
        CallTool.Result(
            content: [.text(text: try jsonString(value), annotations: nil, _meta: nil)],
            structuredContent: Optional.some(try Value(value)),
            isError: false
        )
    }

    private static func failure(_ error: Error) -> CallTool.Result {
        .init(
            content: [.text(text: error.localizedDescription, annotations: nil, _meta: nil)],
            isError: true
        )
    }

    private static func jsonString<T: Encodable>(_ value: T) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return String(decoding: try encoder.encode(value), as: UTF8.self)
    }
}
