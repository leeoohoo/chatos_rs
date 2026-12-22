@preconcurrency import AppKit
@preconcurrency import ApplicationServices
@preconcurrency import CoreGraphics
@preconcurrency import ImageIO
@preconcurrency import ScreenCaptureKit
import Foundation
import UniformTypeIdentifiers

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
        let metadata: ObservationDTO
        let desktop: ObservedDesktop
        let imageData: Data
        let mimeType: String
    }

    private let eventSource = CGEventSource(stateID: .hidSystemState)
    private let iso8601 = ISO8601DateFormatter()
    private var clickTarget: ClickTarget?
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

    func activeApplication() async -> ActiveApplicationDTO {
        await MainActor.run {
            Self.applicationDTO(NSWorkspace.shared.frontmostApplication)
        }
    }

    func activateApplication(bundleIdentifier: String) async throws -> ActiveApplicationDTO {
        virtualCursorTrail = []
        return try await Self.activateApplicationOnMain(
            bundleIdentifier: bundleIdentifier
        )
    }

    func activateApplication(named applicationName: String) async throws -> ActiveApplicationDTO {
        virtualCursorTrail = []
        return try await Self.activateApplicationOnMain(
            named: applicationName
        )
    }

    @MainActor
    private static func activateApplicationOnMain(
        named applicationName: String
    ) async throws -> ActiveApplicationDTO {
        let query = applicationName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else {
            throw VisualComputerUseError.invalidArgument("application must not be empty.")
        }

        let matches = NSWorkspace.shared.runningApplications.filter { application in
            !application.isTerminated && application.activationPolicy == .regular &&
                applicationMatches(
                    query,
                    name: application.localizedName,
                    bundleIdentifier: application.bundleIdentifier,
                    executableName: application.executableURL?.lastPathComponent,
                    bundleName: application.bundleURL?.lastPathComponent
                )
        }
        guard !matches.isEmpty else {
            throw VisualComputerUseError.invalidArgument(
                "No running application matches '\(query)'. Use bundle_identifier to launch an installed application."
            )
        }

        let bundleIdentifiers = Set(matches.compactMap(\.bundleIdentifier))
        guard matches.count == 1 || bundleIdentifiers.count == 1 else {
            let candidates = matches.map {
                "\($0.localizedName ?? "unknown") (\($0.bundleIdentifier ?? "pid \($0.processIdentifier)"))"
            }.sorted().joined(separator: ", ")
            throw VisualComputerUseError.invalidArgument(
                "Application name '\(query)' is ambiguous. Use bundle_identifier. Matches: \(candidates)."
            )
        }

        let application = matches[0]
        return try await activateRunningApplication(
            application,
            identifier: application.bundleIdentifier ?? query
        )
    }

    @MainActor
    private static func activateApplicationOnMain(
        bundleIdentifier: String
    ) async throws -> ActiveApplicationDTO {
        if NSWorkspace.shared.frontmostApplication?.bundleIdentifier == bundleIdentifier {
            return applicationDTO(NSWorkspace.shared.frontmostApplication)
        }

        if let application = NSRunningApplication.runningApplications(
            withBundleIdentifier: bundleIdentifier
        ).first {
            return try await activateRunningApplication(
                application,
                identifier: bundleIdentifier
            )
        }

        guard let url = NSWorkspace.shared.urlForApplication(
            withBundleIdentifier: bundleIdentifier
        ) else {
            throw VisualComputerUseError.applicationNotFound(bundleIdentifier)
        }

        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        let application: NSRunningApplication = try await withCheckedThrowingContinuation {
            continuation in
            NSWorkspace.shared.openApplication(at: url, configuration: configuration) {
                application, error in
                if let error {
                    continuation.resume(throwing: error)
                } else if let application {
                    continuation.resume(returning: application)
                } else {
                    continuation.resume(
                        throwing: VisualComputerUseError.applicationActivationFailed(
                            bundleIdentifier
                        )
                    )
                }
            }
        }
        return try await waitForFrontmost(
            application,
            bundleIdentifier: bundleIdentifier
        )
    }

    @MainActor
    private static func activateRunningApplication(
        _ application: NSRunningApplication,
        identifier: String
    ) async throws -> ActiveApplicationDTO {
        var activationAccepted = false
        for _ in 0..<3 {
            if application.activate(options: [.activateAllWindows]) {
                activationAccepted = true
                break
            }
            try await Task.sleep(nanoseconds: 40_000_000)
        }
        guard activationAccepted else {
            throw VisualComputerUseError.applicationActivationFailed(identifier)
        }
        return try await waitForFrontmost(
            application,
            bundleIdentifier: application.bundleIdentifier
        )
    }

    @MainActor
    private static func waitForFrontmost(
        _ application: NSRunningApplication,
        bundleIdentifier: String?
    ) async throws -> ActiveApplicationDTO {
        for attempt in 0..<40 {
            if let frontmost = NSWorkspace.shared.frontmostApplication,
               frontmost.processIdentifier == application.processIdentifier ||
                (bundleIdentifier != nil && frontmost.bundleIdentifier == bundleIdentifier) {
                return applicationDTO(frontmost)
            }
            if application.isTerminated {
                break
            }
            if attempt > 0 && attempt.isMultiple(of: 8) {
                _ = application.activate(options: [.activateAllWindows])
            }
            try await Task.sleep(nanoseconds: 25_000_000)
        }
        throw VisualComputerUseError.applicationActivationFailed(
            bundleIdentifier ?? application.localizedName ?? "pid \(application.processIdentifier)"
        )
    }

    static func applicationMatches(
        _ query: String,
        name: String?,
        bundleIdentifier: String?,
        executableName: String?,
        bundleName: String?
    ) -> Bool {
        let normalizedQuery = normalizedApplicationName(query)
        return [name, bundleIdentifier, executableName, bundleName]
            .compactMap { $0 }
            .contains { normalizedApplicationName($0) == normalizedQuery }
    }

    private static func normalizedApplicationName(_ value: String) -> String {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        let withoutAppSuffix = trimmed.lowercased().hasSuffix(".app")
            ? String(trimmed.dropLast(4))
            : trimmed
        return withoutAppSuffix.folding(
            options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive],
            locale: .current
        )
    }

    func displays() throws -> [DisplayDTO] {
        try Self.activeDisplays()
    }

    func invalidateDisplayTargets() {
        // Keep any pending receipt bound to its original display and region.
        clickTarget = nil
        virtualCursor = nil
        virtualCursorTrail = []
    }

    func mousePosition() throws -> PointDTO {
        guard let event = CGEvent(source: nil) else {
            throw VisualComputerUseError.eventCreationFailed("mouse-position")
        }
        return PointDTO(x: event.location.x, y: event.location.y)
    }

    typealias InputAction = @Sendable (ComputerController) async throws -> Void

    func observe(
        options: ObservationOptions,
        toolName: String,
        recheck: Bool = false,
        settleMS: Int = 0,
        action: InputAction? = nil
    ) async throws -> CapturedObservation {
        guard CGPreflightScreenCaptureAccess() else {
            throw VisualComputerUseError.screenCapturePermissionRequired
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
        let cursor = try virtualCursorPosition(in: allDisplays)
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
        // Exclude our own overlay even on systems that ignore NSWindow.sharingType.
        let ownWindows = content.windows.filter {
            $0.owningApplication?.processID == ProcessInfo.processInfo.processIdentifier
        }
        let filter = SCContentFilter(display: display, excludingWindows: ownWindows)
        let configuration = SCStreamConfiguration()
        configuration.sourceRect = displaySpaceRegion
        configuration.width = targetWidth
        configuration.height = targetHeight
        configuration.showsCursor = false
        configuration.capturesAudio = false
        configuration.ignoreShadowsSingleWindow = true
        var counts = FrameCounts()
        let live: LiveCapture?
        if (action != nil || recheck),
           ProcessInfo.processInfo.environment["COMPUTER_USE_DISABLE_STREAM"] != "1" {
            configuration.queueDepth = 3
            configuration.minimumFrameInterval = CMTime(value: 1, timescale: 60)
            configuration.pixelFormat = kCVPixelFormatType_32BGRA
            live = try? LiveCapture(filter: filter, configuration: configuration)
        } else {
            live = nil
        }
        defer { live?.close() }

        var revision = DesktopRevision.current()
        func rawFrame() async throws -> CGImage {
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
        if let action {
            let target = clickTarget
            clickTarget = nil
            var receiptToWatch: PendingReceipt?
            (captured, response) = try await ResponseMonitor.run(
                minimumMS: settleMS,
                rawFrame: rawFrame,
                recognize: expected.map { $0.isVisible(in:) },
                validate: { frame in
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
                    }
                    if let expected {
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
                    if receiptToWatch != nil && !input.posted {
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

        guard let rendered = Self.render(
            image: captured,
            width: targetWidth,
            height: targetHeight,
            cursor: cursor,
            cursorTrail: virtualCursorTrail,
            captureRegion: captureRegion,
            includeCursorMarker: true
        ) else {
            throw VisualComputerUseError.imageEncodingFailed
        }
        guard let imageData = Self.encodedData(
            from: rendered,
            format: options.format,
            jpegQuality: options.jpegQuality
        ) else {
            throw VisualComputerUseError.invalidEncodedImage
        }

        // An echo completes the OCR lookup, but the service keeps input
        // locked until a separate read-only status check has settled.
        if response?.state == .textVisible || response?.state == .textEcho { input.confirm() }
        if toolName == "move_mouse" {
            clickTarget = try ClickTarget(
                frame: captured, region: captureRegion, display: selected,
                cursor: cursor, processID: foregroundApplication.processIdentifier
            )
        }
        let metadata = ObservationDTO(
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
        return CapturedObservation(
            metadata: metadata,
            desktop: ObservedDesktop(app: foregroundApplication, displays: allDisplays, revision: revision),
            imageData: imageData,
            mimeType: options.format.mimeType
        )
    }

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

    func moveVirtualCursor(
        to target: PointDTO,
        duration: Double,
        steps: Int
    ) async throws -> PointDTO {
        clickTarget = nil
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
            virtualCursorTrail = Array(trajectory.prefix(index + 1))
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
            try postPair(down, up)

            if clickIndex < safeCount && safeInterval > 0 {
                try await Task.sleep(nanoseconds: UInt64(safeInterval * 1_000_000_000))
            }
        }
        virtualCursorTrail = []
        await showCursorOverlay(
            cursor: point,
            trail: [],
            displays: try displays()
        )
        return point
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
        virtualCursorTrail = []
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

    func typeText(_ text: String) throws {
        clickTarget = nil
        try requireAccessibility()
        _ = try displays()
        virtualCursorTrail = []
        typedLineHash = text.utf16.count <= 128 ? try? TextExpectation(text).hashValue : nil
        for command in Self.textInputCommands(text) {
            switch command {
            case .unicode(let units):
                try postUnicode(units)
            case .key(let keyCode):
                try postKey(keyCode)
            }
        }
    }

    static func textInputCommands(
        _ text: String,
        maxUnicodeUnits: Int = 24
    ) -> [TextInputCommand] {
        let safeLimit = max(1, maxUnicodeUnits)
        var commands: [TextInputCommand] = []
        var buffered: [UniChar] = []

        func flush() {
            guard !buffered.isEmpty else { return }
            commands.append(.unicode(buffered))
            buffered.removeAll(keepingCapacity: true)
        }

        for character in text {
            switch character {
            case "\n", "\r", "\r\n":
                flush()
                commands.append(.key(36))
            case "\t":
                flush()
                commands.append(.key(48))
            default:
                let units = Array(String(character).utf16)
                if !buffered.isEmpty && buffered.count + units.count > safeLimit {
                    flush()
                }
                buffered.append(contentsOf: units)
                if buffered.count >= safeLimit {
                    flush()
                }
            }
        }
        flush()
        return commands
    }

    private func postUnicode(_ units: [UniChar]) throws {
        guard !units.isEmpty else { return }
        guard let down = CGEvent(
            keyboardEventSource: eventSource,
            virtualKey: 0,
            keyDown: true
        ), let up = CGEvent(
            keyboardEventSource: eventSource,
            virtualKey: 0,
            keyDown: false
        ) else {
            throw VisualComputerUseError.eventCreationFailed("unicode-keyboard")
        }
        units.withUnsafeBufferPointer { buffer in
            down.keyboardSetUnicodeString(
                stringLength: buffer.count,
                unicodeString: buffer.baseAddress
            )
            up.keyboardSetUnicodeString(
                stringLength: buffer.count,
                unicodeString: buffer.baseAddress
            )
        }
        try postPair(down, up)
    }

    private func postKey(_ keyCode: CGKeyCode) throws {
        guard let down = CGEvent(
            keyboardEventSource: eventSource,
            virtualKey: keyCode,
            keyDown: true
        ), let up = CGEvent(
            keyboardEventSource: eventSource,
            virtualKey: keyCode,
            keyDown: false
        ) else {
            throw VisualComputerUseError.eventCreationFailed("text-control-key")
        }
        try postPair(down, up)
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
        try requireAccessibility()
        _ = try displays()
        virtualCursorTrail = []
        let shortcut = try Keyboard.parseShortcut(keys)
        guard let down = CGEvent(
            keyboardEventSource: eventSource,
            virtualKey: shortcut.keyCode,
            keyDown: true
        ), let up = CGEvent(
            keyboardEventSource: eventSource,
            virtualKey: shortcut.keyCode,
            keyDown: false
        ) else {
            throw VisualComputerUseError.eventCreationFailed("keyboard-shortcut")
        }
        down.flags = shortcut.flags
        up.flags = shortcut.flags
        try postPair(down, up)
    }

    private func postPair(_ down: CGEvent, _ up: CGEvent) throws {
        // No cancellation point or throwing work between down, up and commit.
        try Task.checkCancellation()
        down.post(tap: .cghidEventTap)
        up.post(tap: .cghidEventTap)
        input.didPost()
    }

    private func requireAccessibility() throws {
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
