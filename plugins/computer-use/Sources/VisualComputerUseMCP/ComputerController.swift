@preconcurrency import ApplicationServices
@preconcurrency import CoreGraphics
@preconcurrency import ScreenCaptureKit
import Foundation

actor ComputerController {
    enum TextInputCommand: Sendable, Equatable {
        case unicode([UniChar])
        case key(CGKeyCode)
    }

    enum ScreenshotFormat: String, Sendable {
        case png
        case jpeg

        var mimeType: String {
            switch self {
            case .png: "image/png"
            case .jpeg: "image/jpeg"
            }
        }
    }

    struct ObservationOptions: Sendable {
        let displayID: UInt32?
        let region: RectDTO?
        let maxImageWidth: Int
        let format: ScreenshotFormat
        let jpegQuality: Double
        let waitForText: TextExpectation?
    }

    struct CapturedObservation: Sendable {
        var metadata: ObservationDTO
        let desktop: ObservedDesktop
        let imageData: Data
        let mimeType: String
        var beforeNavigation: CGImage? = nil
        var workflowFrame: CGImage? = nil
    }

    private let eventSource = CGEventSource(stateID: .hidSystemState)
    private let iso8601 = ISO8601DateFormatter()
    private var clickTarget: ClickTarget?
    private var labelReference: LabelNavigation?
    private var navigationHistory = NavigationHistory()
    private var streamPolicy = StreamPolicy()
    let idleCapture = IdleCapture()
    private struct PendingReceipt {
        let display: DisplayDTO
        let region: RectDTO
        let width: Int
        let text: TextExpectation
        let target: ReceiptTarget
        let baseline: ScreenSample
    }

    private var input = InputDispatch<PendingReceipt>()
    // A process-local comparison only. Never retain the typed string.
    private var typedLineHash: Int?
    var hasPendingReceipt: Bool { input.pending != nil }
    private(set) var virtualCursor: PointDTO?
    private var virtualCursorTrail: [PointDTO] = []
    private var cursorOverlay: VirtualCursorOverlay?

    init(cursorOverlay: VirtualCursorOverlay? = nil) {
        self.cursorOverlay = cursorOverlay
    }

    func permissions(onboardingPresented: Bool = false) -> PermissionDTO {
        PermissionSupport.diagnostics(
            onboardingPresented: onboardingPresented
        )
    }

    func requestPermissions(
        screenRecording: Bool,
        accessibility: Bool
    ) async -> PermissionDTO {
        var requested = Set<MacPermissionKind>()
        if screenRecording { requested.insert(.screenRecording) }
        if accessibility { requested.insert(.accessibility) }
        guard !requested.isEmpty else {
            return permissions()
        }
        await PermissionOnboarding.present(requestedPermissions: requested)
        return permissions(onboardingPresented: true)
    }

    func displays() throws -> [DisplayDTO] { try Self.activeDisplays() }

    func clearVirtualCursorTrail() { virtualCursorTrail = [] }

    func invalidateDisplayTargets() {
        // Keep any pending receipt bound to its original display and region.
        clickTarget = nil
        labelReference = nil
        navigationHistory = .init()
        streamPolicy = .init()
        virtualCursor = nil
        clearVirtualCursorTrail()
    }

    func mousePosition() throws -> PointDTO {
        guard let event = CGEvent(source: nil) else {
            throw VisualComputerUseError.eventCreationFailed("mouse-position")
        }
        return PointDTO(x: event.location.x, y: event.location.y)
    }

    func teachingView() async throws -> WorkflowView {
        // A local OCR probe must not consume the reticle or the navigation
        // reference which the model just verified in its own observation.
        let state = (clickTarget, labelReference, navigationHistory)
        defer { (clickTarget, labelReference, navigationHistory) = state }
        return try await sample(recognize: true)
    }

    typealias InputAction = @Sendable (ComputerController) async throws -> Void

    func observe(
        options: ObservationOptions,
        toolName: String,
        recheck: Bool = false,
        keepLive: Bool? = nil,
        settleMS: Int = 0,
        navigation: (mode: NavigationClick, desktop: ObservedDesktop)? = nil,
        previousFrame: CGImage? = nil,
        filePath: FilePickerPath? = nil,
        steps: (plan: VisualSteps, desktop: ObservedDesktop)? = nil,
        workflowSample: Bool = false,
        learning: LearningCapture? = nil,
        action: InputAction? = nil
    ) async throws -> CapturedObservation {
        guard CGPreflightScreenCaptureAccess() else {
            throw VisualComputerUseError.screenCapturePermissionRequired
        }
        let reference = labelReference
        labelReference = nil
        var options = options
        if let steps {
            guard let reference, input.pending == nil else { throw LabelNavigation.unavailable }
            options = try reference.options(for: options, observationID: steps.plan.id)
            clickTarget = nil
        }
        if case let .label(_, id, _) = navigation?.mode {
            guard let reference, clickTarget == nil else { throw LabelNavigation.unavailable }
            options = try reference.options(for: options, observationID: id)
            navigationHistory = .init()
            clickTarget = nil
        }
        if navigation == nil && toolName != "move_mouse" { navigationHistory = .init() }
        if case let .revisit(point) = navigation?.mode {
            let verified = try navigationHistory.take(point)
            _ = try await moveVirtualCursor(to: point, duration: 0, steps: 2)
            try await wait(milliseconds: 60)
            // The fresh pre-dispatch frame below must match both the verified
            // hotspot and its wider context before a real event is posted.
            clickTarget = verified
        }
        let pending = toolName == "observe_screen" ? input.pending : nil
        if toolName == "observe_screen" { clickTarget = nil }
        let expected = options.waitForText ?? pending?.text
        if let pending, (options.displayID != nil && options.displayID != pending.display.id)
            || (options.region != nil && options.region != pending.region) {
            throw VisualComputerUseError.invalidArgument("Omit region and display_id to recheck the original receipt area.")
        }

        // Prepare the display list while the app settles. Do not sample pixels
        // until the delay has elapsed and the current display bounds are known.
        // Keep discovery close to capture even for long, caller-supplied delays.
        let delay = action == nil ? settleMS : 0
        let overlapMS = min(delay, 250)
        try await wait(milliseconds: delay - overlapMS)
        let readyDisplays = overlapMS == 0 ? try displays() : nil
        async let shareable = SCShareableContent.excludingDesktopWindows(
            false,
            onScreenWindowsOnly: true
        )
        try await wait(milliseconds: overlapMS)
        try Task.checkCancellation()
        let allDisplays = try readyDisplays ?? displays()
        var cursor = try virtualCursorPosition(in: allDisplays)
        if let filePath {
            // Keep the reticle away from both the path and the candidate row.
            let header = filePath.sheet.header
            cursor = try await moveVirtualCursor(
                to: .init(x: header.x + header.width - 45, y: header.y + 51), duration: 0, steps: 2
            )
        }
        let selected: DisplayDTO
        if let displayID = pending?.display.id ?? options.displayID {
            guard let match = allDisplays.first(where: { $0.id == displayID }) else {
                throw VisualComputerUseError.displayNotFound(displayID)
            }
            selected = match
        } else if let region = options.region,
                  let containingDisplay = allDisplays.first(where: {
                      Self.contains($0.frame, region)
                  }) {
            selected = containingDisplay
        } else if let underCursor = allDisplays.first(where: { Self.contains($0.frame, cursor) }) {
            selected = underCursor
        } else if let main = allDisplays.first(where: \.isMain) ?? allDisplays.first {
            selected = main
        } else {
            throw DisplayUnavailable.inactive
        }

        let captureRegion = pending?.region ?? options.region ?? selected.frame
        if let pending, pending.display != selected {
            throw VisualComputerUseError.invalidArgument("The display layout changed. Restore it before verifying the pending receipt.")
        }
        guard captureRegion.width > 0, captureRegion.height > 0 else {
            throw VisualComputerUseError.invalidArgument(
                "region width and height must be greater than zero."
            )
        }
        guard Self.contains(selected.frame, captureRegion) else {
            throw VisualComputerUseError.invalidArgument(
                "region must be fully contained within one active display."
            )
        }

        await showCursorOverlay(
            cursor: cursor,
            trail: virtualCursorTrail,
            displays: allDisplays
        )

        let displaySpaceRegion = CGRect(
            x: captureRegion.x - selected.frame.x,
            y: captureRegion.y - selected.frame.y,
            width: captureRegion.width,
            height: captureRegion.height
        )
        let nativeWidth = max(
            1,
            Int((captureRegion.width * selected.nativePixelsPerPointX).rounded())
        )
        let targetWidth: Int
        if let pending {
            targetWidth = pending.width
        } else if options.maxImageWidth > 0 {
            targetWidth = min(options.maxImageWidth, nativeWidth)
        } else {
            targetWidth = nativeWidth
        }
        let targetHeight = max(
            1,
            Int(
                (captureRegion.height * Double(targetWidth) / captureRegion.width)
                    .rounded()
            )
        )
        guard #available(macOS 14.0, *) else {
            // CGDisplayCreateImage enters a private WindowServer path that can
            // terminate a sandboxed Plugin process instead of returning an
            // error. Keep the failure recoverable on older systems.
            throw VisualComputerUseError.screenCaptureFailed(selected.id)
        }
        let content: SCShareableContent
        do {
            content = try await shareable
        } catch {
            Self.logCaptureFailure(error, displayID: selected.id)
            throw VisualComputerUseError.screenCaptureFailed(selected.id)
        }
        guard let display = content.displays.first(where: { $0.displayID == selected.id }) else {
            throw DisplayUnavailable.captureNotReady
        }
        // Both capture paths and the stream lease use the same exclusions.
        let excluded = content.windows.filter {
            $0.owningApplication?.processID == ProcessInfo.processInfo.processIdentifier || PetOverlay.excluded($0)
        }
        let filter = SCContentFilter(display: display, excludingWindows: excluded)
        let configuration = SCStreamConfiguration()
        configuration.sourceRect = displaySpaceRegion
        configuration.width = targetWidth
        configuration.height = targetHeight
        configuration.showsCursor = false
        configuration.capturesAudio = false
        configuration.ignoreShadowsSingleWindow = true
        var counts = FrameCounts()
        let key = CaptureKey(display: selected, region: captureRegion, width: targetWidth, height: targetHeight,
                             exclusions: excluded.map(\.windowID).sorted())
        let enabled = ProcessInfo.processInfo.environment["COMPUTER_USE_DISABLE_STREAM"] != "1"
        if !enabled || keepLive == false { await idleCapture.stop() }
        let checkout = await idleCapture.take(for: key)
        let resumed = checkout?.stream as? LiveCapture
        let continuous = keepLive == true || resumed != nil
        let live: LiveCapture?
        if enabled && (continuous || ((steps != nil || action != nil || recheck) &&
            streamPolicy.shouldTry(display: selected, region: captureRegion))) {
            counts.streamAttempted = true
            counts.streamReused = resumed != nil
            configuration.queueDepth = 3
            configuration.minimumFrameInterval = CMTime(value: 1, timescale: 60)
            configuration.pixelFormat = kCVPixelFormatType_32BGRA
            live = resumed ?? (try? LiveCapture(filter: filter, configuration: configuration))
        } else {
            live = nil
        }
        defer {
            if !counts.liveWhileWaiting { live?.close() }
            if !continuous { streamPolicy.record(counts) }
        }

        var revision = DesktopRevision.current()
        let initialSession = revision.session
        let rawFrame: () async throws -> CGImage = {
            try Task.checkCancellation()
            revision = DesktopRevision.current()
            if let image = try await live?.nextImage() {
                counts.streamed += 1
                return image
            }
            counts.snapshots += 1
            do {
                return try await SCScreenshotManager.captureImage(
                    contentFilter: filter, configuration: configuration
                )
            } catch {
                try Task.checkCancellation()
                Self.logCaptureFailure(error, displayID: selected.id)
                throw VisualComputerUseError.screenCaptureFailed(selected.id)
            }
        }

        let captured: CGImage
        var response: VisualResponse?
        var verifiedNavigation: ClickTarget?
        var beforeNavigation: CGImage?
        var stepResult: VisualSteps.Result?
        if let steps, let reference {
            try input.begin(nil)
            defer { input.finish() }
            let run = try await steps.plan.run(
                reference: reference, display: selected, region: captureRegion,
                original: steps.desktop, cursor: cursor, learning: learning, rawFrame: rawFrame,
                desktop: { try await self.currentDesktop(pointer: $0, navigation: $0 != nil) },
                aim: { point in
                    _ = try await self.moveVirtualCursor(to: point, duration: 0, steps: 2)
                    try await self.wait(milliseconds: 60)
                },
                send: { try await self.postVisualStep($0) }
            )
            stepResult = run
            captured = run.frame
            cursor = run.cursor
        } else if let action, let filePath {
            clickTarget = nil
            try input.begin(nil)
            defer { input.finish() }
            (captured, response) = try await filePath.run(rawFrame: rawFrame) {
                try await action(self)
                input.didPost()
            }
        } else if let action {
            if let navigation, case let .label(label, _, next) = navigation.mode {
                guard let reference else { throw LabelNavigation.unavailable }
                try navigation.desktop.validate(try await currentDesktop(pointer: nil))
                let frame = try await rawFrame()
                let patch = try reference.verifiedWindow(in: frame, display: selected)
                let matches = try await LabelNavigation.recognize(label, in: patch, excluding: next)
                let point = try reference.point(for: matches)
                let verified = try ClickTarget(frame: frame, region: captureRegion, display: selected,
                                               cursor: point, processID: navigation.desktop.pid)
                if let previousFrame {
                    try NavigationPair.requireNewHotspot(verified, in: frame, previous: previousFrame, region: captureRegion)
                }
                if next != nil { beforeNavigation = frame }
                cursor = try await moveVirtualCursor(to: point, duration: 0, steps: 2)
                try await wait(milliseconds: 60)
                clickTarget = verified
            }
            let target = clickTarget
            clickTarget = nil
            var receiptToWatch: PendingReceipt?
            (captured, response) = try await ResponseMonitor.run(
                minimumMS: settleMS,
                rawFrame: rawFrame,
                lastView: checkout?.view,
                recognize: expected.map { $0.isVisible(in:) },
                fieldOccupied: expected?.strictField == true ? expected?.fieldOccupied(in:) : nil,
                frameReady: {
                    // HID counters may lag the first painted response. Never
                    // relabel an old frame or forgive a later pointer event.
                    guard let navigation else { return true }
                    return revision.followsSingleClick(from: navigation.desktop.revision)
                },
                validate: { frame in
                    learning?.before(frame, region: captureRegion, revision: revision)
                    guard toolName == "click" || expected != nil else { return }
                    let app = await self.activeApplication()
                    let pid = app.processIdentifier
                    if toolName == "click" {
                        let current = try ClickTarget(
                            frame: frame, region: captureRegion, display: selected, cursor: cursor, processID: pid
                        )
                        guard target?.matches(current) == true, try displays().contains(selected) else {
                            throw VisualComputerUseError.invalidArgument(
                                "Click not sent. The verified target is missing or changed. Call observe_screen, then move_mouse and verify the new target."
                            )
                        }
                        if case .label = navigation?.mode {
                            // Re-capture after OCR and reticle movement. The full visible
                            // window, not just the hotspot, must still match the last image.
                            guard let reference else { throw LabelNavigation.unavailable }
                            _ = try reference.verifiedWindow(in: frame, display: selected)
                        } else if navigation != nil {
                            guard let target, target.matchesNavigation(current) else {
                                throw VisualComputerUseError.invalidArgument(
                                    "Navigation context missing or changed. No click sent. Observe and verify with move_mouse."
                                )
                            }
                            verifiedNavigation = target
                        }
                    }
                    // Field verification is scoped to this call. Never retain a typed
                    // value as a pending receipt or require the user to type it again.
                    if let expected, !expected.strictField {
                        guard let pid else {
                            throw VisualComputerUseError.invalidArgument("Input not sent. Verify the foreground application.")
                        }
                        receiptToWatch = try PendingReceipt(
                            display: selected, region: captureRegion, width: targetWidth,
                            text: expected, target: ReceiptTarget(pid: pid, windowID: app.windowID, action: toolName),
                            baseline: ScreenSample(frame)
                        )
                    }
                },
                perform: {
                    try input.begin(receiptToWatch)
                    defer { input.finish() }
                    try await action(self)
                    if expected != nil && !input.posted {
                        throw VisualComputerUseError.invalidArgument("No input was posted. Check the requested action.")
                    }
                }
            )
        } else if let expected {
            (captured, response) = try await TextResponseMonitor.poll(
                minimumMS: 0, baseline: pending?.baseline, rawFrame: rawFrame, recognize: expected.isVisible(in:)
            )
        } else if recheck {
            (captured, response) = try await ResponseMonitor.recheck.poll(rawFrame: rawFrame)
        } else {
            captured = try await rawFrame()
            response = nil
        }
        if expected?.strictField == true { response = response?.asFieldResult() }
        let capturedAt = iso8601.string(from: Date())
        let foregroundApplication = await activeApplication()
        if let receipt = input.pending, let result = response, let expected {
            response = receipt.target.classify(
                result, app: foregroundApplication, expected: expected, typedLineHash: typedLineHash
            )
        }
        guard try displays().contains(selected) else {
            throw VisualComputerUseError.displayNotFound(selected.id)
        }

        // The first receipt of a verified pair stays inside this call. It needs
        // the raw image for verification, but no reticle rendering or encoding.
        let imageData = try beforeNavigation == nil && !workflowSample ? Self.renderObservation(
            captured, region: captureRegion, width: targetWidth, height: targetHeight,
            cursor: cursor, trail: virtualCursorTrail, options: options
        ) : Data()

        // An echo completes the OCR lookup, but the service keeps input
        // locked until a separate read-only status check has settled.
        if response?.state == .textVisible || response?.state == .textEcho { input.confirm() }
        if toolName == "move_mouse" {
            clickTarget = try ClickTarget(
                frame: captured, region: captureRegion, display: selected,
                cursor: cursor, processID: foregroundApplication.processIdentifier
            )
        }
        let desktop = ObservedDesktop(app: foregroundApplication, displays: allDisplays, revision: revision)
        learning?.after(captured, region: captureRegion, desktop: desktop, response: response)
        var metadata = ObservationDTO(
            observationID: UUID().uuidString,
            coordinateSystem: "Global macOS display points and screenshot pixels both use a top-left origin; x grows right and y grows down. Screenshot pixel (imageX,imageY) maps to globalX = captureRegionGlobal.x + imageX * globalPointsPerScreenshotPixelX and globalY = captureRegionGlobal.y + imageY * globalPointsPerScreenshotPixelY. cursorScreenshotPixel is the cursor's direct image coordinate when visible. click uses virtualCursorGlobal.",
            activeApplication: foregroundApplication,
            globalDesktopBounds: Self.desktopBounds(allDisplays),
            selectedDisplay: selected,
            displays: allDisplays,
            captureRegionGlobal: captureRegion,
            virtualCursorGlobal: cursor,
            cursorScreenshotPixel: Self.screenshotPixel(
                for: cursor,
                captureRegion: captureRegion,
                screenshotWidth: targetWidth,
                screenshotHeight: targetHeight
            ),
            virtualCursorIsInCaptureRegion: Self.contains(captureRegion, cursor),
            cursorVisualization: Self.contains(captureRegion, cursor)
                ? "ai-orbit-reticle-with-cyan-hotspot"
                : "offscreen-edge-indicator",
            screenshotPixelWidth: targetWidth,
            screenshotPixelHeight: targetHeight,
            globalPointsPerScreenshotPixelX: captureRegion.width / Double(targetWidth),
            globalPointsPerScreenshotPixelY: captureRegion.height / Double(targetHeight),
            imageFormat: options.format.rawValue,
            encodedByteCount: imageData.count,
            cursorMarkerIncluded: true,
            capturedAt: capturedAt,
            frameCounts: counts,
            visualResponse: response
        )
        if let run = stepResult {
            guard run.desktop == desktop, run.desktop == (try await currentDesktop(pointer: nil)) else {
                throw VisualComputerUseError.invalidArgument(
                    "Desktop changed after \(run.report.actionsPosted) actions. Do not replay. Call observe_screen."
                )
            }
            metadata.visualSteps = run.report
        }
        if let navigation, let verifiedNavigation {
            metadata.navigationTargets = navigationHistory.finish(
                mode: navigation.mode, target: verifiedNavigation, original: navigation.desktop, current: desktop,
                response: response?.state, frame: captured, region: captureRegion, display: selected
            )
        }
        if expected == nil, virtualCursorTrail.isEmpty, input.pending == nil,
           stepResult == nil || stepResult?.report.reason == .verified {
            labelReference = LabelNavigation(metadata: metadata, frame: captured)
            if labelReference != nil {
                if toolName != "move_mouse" { metadata.navigationLabelReady = true }
                metadata.visualStepsReady = true
            }
        }
        if continuous, let live, input.pending == nil, revision.session == initialSession,
           stepResult == nil || stepResult?.report.reason == .verified,
           [.none, .observedStable, .changedStable, .textVisible, .fieldVisible].contains(response?.state),
           let view = try? ScreenSample(captured) {
            counts.liveWhileWaiting = await idleCapture.park(
                live, key: key, desktop: desktop, view: view, continuing: checkout?.desktop
            )
            metadata.frameCounts = counts
        }
        return CapturedObservation(
            metadata: metadata,
            desktop: desktop,
            imageData: imageData,
            mimeType: options.format.mimeType,
            beforeNavigation: beforeNavigation, workflowFrame: workflowSample ? captured : nil
        )
    }

    func moveVirtualCursor(
        to target: PointDTO,
        duration: Double,
        steps: Int
    ) async throws -> PointDTO {
        clickTarget = nil
        navigationHistory.clearOffers()
        let allDisplays = try displays()
        guard allDisplays.contains(where: { Self.contains($0.frame, target) }) else {
            throw VisualComputerUseError.pointOutsideDisplays(target.x, target.y)
        }
        let start = try virtualCursorPosition(in: allDisplays)
        let trajectory = Self.virtualTrajectory(
            from: start,
            to: target,
            steps: steps
        )
        let schedule = MotionSchedule(seconds: duration, count: trajectory.count)
        for (index, point) in trajectory.enumerated() {
            try await schedule.waitForStep(index)
            // Late intermediate frames have no input side effects. Always draw the endpoint.
            if index + 1 < trajectory.count && schedule.deadline(at: index + 1) <= .now {
                continue
            }
            virtualCursor = point
            // An instant move has no visible path. A synthetic trail can cover
            // neighboring controls in the verification image.
            virtualCursorTrail = duration > 0 ? Array(trajectory.prefix(index + 1)) : []
            await showCursorOverlay(
                cursor: point,
                trail: virtualCursorTrail,
                displays: allDisplays
            )
        }
        return target
    }

    func currentVirtualCursor() throws -> PointDTO {
        try virtualCursorPosition(in: displays())
    }

    func click(button: String, count: Int, interval: Double) async throws -> PointDTO {
        try requireAccessibility()
        // A disconnected display must never redirect a verified click to the physical cursor.
        guard let point = virtualCursor, try displays().contains(where: { Self.contains($0.frame, point) }) else {
            throw VisualComputerUseError.invalidArgument("Click not sent. Observe the display and move_mouse again.")
        }
        let mapping = try Self.mouseButton(button)
        let safeCount = min(max(count, 1), 3)
        let safeInterval = min(max(interval, 0), 1)

        for clickIndex in 1...safeCount {
            // A bubble can move between taps of a multi-click.
            if clickIndex > 1 { try PetOverlay.validate(point, windows: Self.onScreenWindows()) }
            guard let down = CGEvent(
                mouseEventSource: eventSource,
                mouseType: mapping.down,
                mouseCursorPosition: CGPoint(x: point.x, y: point.y),
                mouseButton: mapping.button
            ), let up = CGEvent(
                mouseEventSource: eventSource,
                mouseType: mapping.up,
                mouseCursorPosition: CGPoint(x: point.x, y: point.y),
                mouseButton: mapping.button
            ) else {
                throw VisualComputerUseError.eventCreationFailed("mouse-click")
            }
            down.setIntegerValueField(.mouseEventClickState, value: Int64(clickIndex))
            up.setIntegerValueField(.mouseEventClickState, value: Int64(clickIndex))
            try Keyboard.ModifierState.current.requireReleased()
            down.flags = []
            up.flags = []
            try postHIDPair(down, up)

            if clickIndex < safeCount && safeInterval > 0 {
                try await Task.sleep(nanoseconds: UInt64(safeInterval * 1_000_000_000))
            }
        }
        clearVirtualCursorTrail()
        await showCursorOverlay(
            cursor: point,
            trail: [],
            displays: try displays()
        )
        return point
    }

    // One event per local step so extra physical activity cannot be mistaken for our own.
    func postVisualStep(_ action: VisualSteps.Action) async throws {
        guard action.point == virtualCursor else { throw LabelNavigation.unavailable }
        switch action {
        case .click:
            _ = try await click(button: "left", count: 1, interval: 0)
        case .scroll(let point, let delta):
            try requireAccessibility()
            guard let event = CGEvent(scrollWheelEvent2Source: eventSource, units: .pixel, wheelCount: 1,
                                      wheel1: delta, wheel2: 0, wheel3: 0) else {
                throw VisualComputerUseError.eventCreationFailed("scroll")
            }
            event.location = CGPoint(x: point.x, y: point.y)
            event.flags = []
            try Keyboard.ModifierState.current.requireReleased()
            try Task.checkCancellation()
            event.post(tap: .cghidEventTap)
            input.didPost()
        }
    }

    func scroll(
        deltaX: Int32,
        deltaY: Int32,
        duration: Double,
        steps: Int
    ) async throws {
        try requireAccessibility()
        let allDisplays = try displays()
        guard let point = virtualCursor, allDisplays.contains(where: { Self.contains($0.frame, point) }) else {
            throw VisualComputerUseError.invalidArgument("Scroll not sent. Observe the display and move_mouse again.")
        }
        clearVirtualCursorTrail()
        await showCursorOverlay(
            cursor: point,
            trail: [],
            displays: allDisplays
        )
        let safeSteps = min(max(steps, 2), 80)
        let xDeltas = Self.smoothScrollDeltas(total: deltaX, steps: safeSteps)
        let yDeltas = Self.smoothScrollDeltas(total: deltaY, steps: safeSteps)

        let schedule = MotionSchedule(seconds: duration, count: safeSteps)
        for index in 0..<safeSteps {
            try await schedule.waitForStep(index)
            let stepX = xDeltas[index]
            let stepY = yDeltas[index]
            if stepX != 0 || stepY != 0 {
                try PetOverlay.validate(point, windows: Self.onScreenWindows())
                guard let event = CGEvent(
                    scrollWheelEvent2Source: eventSource,
                    units: .pixel,
                    wheelCount: 2,
                    wheel1: stepY,
                    wheel2: stepX,
                    wheel3: 0
                ) else {
                    throw VisualComputerUseError.eventCreationFailed("scroll")
                }
                event.location = CGPoint(x: point.x, y: point.y)
                event.post(tap: .cghidEventTap)
                input.didPost()
            }
        }
    }

    func typeText(_ text: Keyboard.TextInput, target: ObservedDesktop) async throws {
        clickTarget = nil
        navigationHistory = .init()
        try requireAccessibility()
        _ = try displays()
        clearVirtualCursorTrail()
        typedLineHash = text.lineHash
        try await Keyboard.sendText(
            text.commands, target: target,
            current: { try await self.currentDesktop(pointer: nil) },
            post: { pid, down, up in
                // Only the process verified from the screenshot may receive text.
                // Never retry via the global HID stream if delivery is uncertain.
                down.postToPid(pid)
                up.postToPid(pid)
                self.input.didPost()
            }
        )
    }

    func wait(milliseconds: Int) async throws {
        let safeMilliseconds = min(max(milliseconds, 0), 5_000)
        if safeMilliseconds > 0 {
            try await Task.sleep(
                nanoseconds: UInt64(safeMilliseconds) * 1_000_000
            )
        }
    }

    func pressKeys(_ keys: [String]) throws {
        clickTarget = nil
        navigationHistory = .init()
        try requireAccessibility()
        _ = try displays()
        clearVirtualCursorTrail()
        let shortcut = try Keyboard.parseShortcut(keys)
        try Keyboard.events(for: shortcut).dispatch(post: postHIDPair)
    }

    private func postHIDPair(_ down: CGEvent, _ up: CGEvent) throws {
        // No cancellation point or throwing work between down, up and commit.
        try Task.checkCancellation()
        down.post(tap: .cghidEventTap)
        up.post(tap: .cghidEventTap)
        input.didPost()
    }

    func requireAccessibility() throws {
        guard AXIsProcessTrusted() else {
            throw VisualComputerUseError.accessibilityPermissionRequired
        }
    }

    private func virtualCursorPosition(
        in allDisplays: [DisplayDTO]
    ) throws -> PointDTO {
        if let virtualCursor,
           allDisplays.contains(where: { Self.contains($0.frame, virtualCursor) }) {
            return virtualCursor
        }
        if let physical = try? mousePosition(),
           allDisplays.contains(where: { Self.contains($0.frame, physical) }) {
            virtualCursor = physical
            return physical
        }
        guard let display = allDisplays.first(where: \.isMain) ?? allDisplays.first else {
            throw DisplayUnavailable.inactive
        }
        let center = PointDTO(
            x: display.frame.x + display.frame.width / 2,
            y: display.frame.y + display.frame.height / 2
        )
        virtualCursor = center
        return center
    }

    private func showCursorOverlay(
        cursor: PointDTO,
        trail: [PointDTO],
        displays: [DisplayDTO]
    ) async {
        let overlay: VirtualCursorOverlay
        if let cursorOverlay {
            overlay = cursorOverlay
        } else {
            overlay = await MainActor.run { VirtualCursorOverlay() }
            cursorOverlay = overlay
        }
        await overlay.show(
            cursor: cursor,
            trail: trail,
            displays: displays
        )
    }

}
