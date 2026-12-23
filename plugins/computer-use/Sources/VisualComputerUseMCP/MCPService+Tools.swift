import MCP

extension MCPService {
    static let tools: [Tool] = (baseTools + WorkflowTools.tools).map(skillGatedTool)

    private static let baseTools: [Tool] = [
        VisualSteps.tool,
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
            inputSchema: objectSchema(properties: mergedProperties([
                "auto_learn": .object([
                    "type": "boolean",
                    "description": "Reset this worker's automatic demonstration. False disables learning until re-enabled. No replay on observation."
                ]),
                "keep_live": .object([
                    "type": "boolean",
                    "description": "For multi-step use only, opt in to local capture of this same crop between calls for up to 30 idle seconds. Use max_image_width=1400 to match actions. False closes the idle stream. No intervening frames are uploaded."
                ])
            ], receiptProperties(defaultMaxWidth: 1600, acceptsObservation: false))),
            annotations: .init(readOnlyHint: true, openWorldHint: false)
        ),
        Tool(
            name: "move_mouse",
            title: "Move mouse and observe",
            description: "Position the AI reticle at a global point and return a fresh screenshot. Fast mode skips animation. If region is provided, the target must be inside it. Verify the cyan hotspot in the returned image. The physical macOS cursor stays put.",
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
            description: "Click a visually verified hotspot and return a fresh screenshot. Use move_mouse first except for a supported navigation_label or listed navigation_target. Never use navigation options for consequential actions.",
            inputSchema: objectSchema(properties: mergedProperties([
                "button": .object(["type": "string", "enum": ["left", "right", "middle"], "default": "left"]),
                "count": .object(["type": "integer", "minimum": 1, "maximum": 3, "default": 1]),
                "interval": .object(["type": "number", "minimum": 0, "maximum": 1, "default": 0.10]),
                "navigation_label": .object([
                    "type": "string", "enum": .array(LabelNavigation.labels.map(Value.string)),
                    "description": "Only when navigationLabelReady=true. Use an exact visible tab or sidebar label and observation_id. Omit crop and size to reuse the latest image geometry. Verifies one click locally, with an optional navigation_next submenu. Never for writes, submissions, approvals or confirmations."
                ]),
                "navigation_next": .object([
                    "type": "string", "enum": .array(LabelNavigation.labels.map(Value.string)),
                    "description": "Optional second reversible navigation only. Use with navigation_label for a known submenu that appears only after the first click. Distinct same-language label. Never guess or use for dialogs or writes. If interrupted, observe without replaying."
                ]),
                "remember_navigation": .object([
                    "type": "boolean", "default": false,
                    "description": "Opt in after visually verifying move_mouse for repeated reversible navigation. Single left click with observation_id only. Never use for writes, sending, deletion or confirmation."
                ]),
                "navigation_target": .object([
                    "type": "object", "additionalProperties": false,
                    "properties": .object(["x": .object(["type": "number"]), "y": .object(["type": "number"])]),
                    "required": .array(["x", "y"]),
                    "description": "One point from navigationTargets in the latest verified screenshot. Requires observation_id. Repositions and locally verifies before a single reversible navigation click. Mutually exclusive with remember_navigation."
                ]),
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
            name: "select_file",
            title: "Select a file in a visible macOS Open panel",
            description: "With an authorized absolute file path and a fully visible focused macOS Open panel, verify the panel, open Go to Folder, enter once and accept one verified candidate. Stops with the file selected, before Open. No upload. On any interruption observe without repeating.",
            inputSchema: objectSchema(properties: [
                "path": .object(["type": "string", "minLength": 2, "maxLength": 128, "pattern": "^/"]),
                "observation_id": .object(["type": "string"])
            ], required: ["path", "observation_id"]),
            annotations: .init(readOnlyHint: false, destructiveHint: true, idempotentHint: false, openWorldHint: true),
            _meta: Metadata(additionalFields: ["chatos/requiredPermissions": ["computer.control"]])
        ),
        Tool(
            name: "enter_file_path",
            title: "Enter a macOS file picker path",
            description: "Only after key_press [\"/\"] opens a verified Go to Folder sheet with just / and filePickerPathReady=true. Enter an absolute local path once via system session input. Always returns an image on completion. Does not press Return, open or upload a file.",
            inputSchema: objectSchema(properties: [
                "path": .object(["type": "string", "minLength": 2, "maxLength": 128, "pattern": "^/"]),
                "observation_id": .object(["type": "string"])
            ], required: ["path", "observation_id"]),
            annotations: .init(readOnlyHint: false, destructiveHint: true, idempotentHint: false, openWorldHint: true)
        ),
        Tool(
            name: "type_text",
            title: "Type text and observe",
            description: "Enter Unicode text through real CoreGraphics keyboard events without changing the clipboard, then optionally observe. This does not inspect or modify DOM, accessibility UI trees, or application internals.",
            inputSchema: objectSchema(
                properties: mergedProperties([
                    "text": .object(["type": "string"]),
                    "verify_field": .object([
                        "type": "boolean", "default": false,
                        "description": "For an empty, focused, non-sensitive single-line field only. Pass observation_id and a tight field region. Verify the exact visible line twice. No wait_for_text, capture_after=false or file chooser."
                    ]),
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
            description: "Read foreground identity without a screenshot, or get the available window title. Fresh screenshots already report the process, window ID, frame and sharing status. This query cannot verify focus or refresh an observation.",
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
        case "check_permissions", "request_permissions", "workflow_upload", "workflow_commit", "workflow_verify",
             "workflow_learn", "workflow_manage", "workflow_find":
            return "visual-safety-verification"
        case "observe_screen", "move_mouse":
            return "visual-observation-targeting"
        case "active_application", "activate_application", "list_shortcuts":
            return "visual-application-focus"
        default:
            return "visual-pointer-keyboard"
        }
    }

    private static func receiptProperties(defaultMaxWidth: Int, acceptsObservation: Bool = true) -> [String: Value] {
        mergedProperties(["wait_for_text": .object([
            "type": "string", "minLength": 2, "maxLength": 128,
            "description": "Optional exact new receipt line expected in this app and crop. Local OCR checks two frames. Input stops if already present. A verified new outcome may save a local workflow. After timeout use observe_screen. Never guess a receipt or use a secret."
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
}
