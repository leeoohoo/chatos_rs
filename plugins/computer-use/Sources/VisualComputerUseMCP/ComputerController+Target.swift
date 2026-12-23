@preconcurrency import AppKit
import CoreGraphics
import os

/// Only count input events. We never listen to or store key or pointer contents.
struct DesktopRevision: Equatable, Sendable {
    let session: UInt64
    let input: UInt64
    let pointer: UInt64
    private static let generation = OSAllocatedUnfairLock(initialState: UInt64(0))

    @MainActor static func startMonitoring() {
        // These observers live for the entire MCP process. A display can wake
        // with the very same ID and dimensions as the previous desktop.
        let workspace = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.screensDidSleepNotification, NSWorkspace.screensDidWakeNotification,
                     NSWorkspace.sessionDidResignActiveNotification, NSWorkspace.sessionDidBecomeActiveNotification,
                     NSWorkspace.willSleepNotification,
                     NSWorkspace.activeSpaceDidChangeNotification, NSWorkspace.didActivateApplicationNotification] {
            _ = workspace.addObserver(forName: name, object: nil, queue: nil) { _ in
                generation.withLock { $0 &+= 1 }
            }
        }
        _ = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: nil
        ) { _ in generation.withLock { $0 &+= 1 } }
    }

    static func current() -> Self {
        let events: [CGEventType] = [.leftMouseDown, .rightMouseDown, .otherMouseDown, .scrollWheel]
        let count = events.reduce(UInt64(0)) {
            $0 + UInt64(CGEventSource.counterForEventType(.hidSystemState, eventType: $1))
        }
        return Self(
            session: generation.withLock { $0 },
            input: UInt64(CGEventSource.counterForEventType(.hidSystemState, eventType: .keyDown)),
            pointer: count
        )
    }

    func followsSingleClick(from before: Self) -> Bool {
        session == before.session && input == before.input && pointer == before.pointer &+ 1
    }
}

struct ObservedDesktop: Equatable, Sendable {
    let bundle: String?
    let pid: Int32?
    let window: UInt32?
    let barIDs: [UInt32]?
    let frame: RectDTO?
    let sharingDisabled: Bool?
    let displays: [DisplayDTO]
    let revision: DesktopRevision

    init(app: ActiveApplicationDTO, displays: [DisplayDTO], revision: DesktopRevision) {
        bundle = app.bundleIdentifier
        pid = app.processIdentifier
        window = app.windowID
        barIDs = app.windowBarIDs
        frame = app.windowFrame
        sharingDisabled = app.windowSharingDisabled
        self.displays = displays.sorted { $0.id < $1.id }
        self.revision = revision
    }

    func sameDestination(as other: Self) -> Bool {
        pid != nil && pid == other.pid && bundle == other.bundle && window == other.window &&
            barIDs == other.barIDs && frame == other.frame && sharingDisabled == other.sharingDisabled &&
            displays == other.displays && revision.session == other.revision.session
    }

    func canContinueTyping(at other: Self, postedKeys: Int) -> Bool {
        // Depending on event routing macOS may count our own key-downs.
        // Do not adopt additional activity as a verified keyboard target.
        sameDestination(as: other) && other.revision.pointer == revision.pointer &&
            (other.revision.input &- revision.input) <= UInt64(postedKeys)
    }

    private func isOutsideWindow(_ pointer: PointDTO?) -> Bool {
        guard let pointer, let frame else { return false }
        return !ComputerController.contains(frame, pointer)
    }

    func validate(_ current: Self, pointer: PointDTO? = nil, activating: Bool = false) throws {
        // The menu bar and controls outside the restricted window can remain visible.
        if !activating, current.sharingDisabled == true, !current.isOutsideWindow(pointer) {
            throw VisualComputerUseError.invalidArgument(
                "Input not sent. The foreground window disables sharing. Screenshots may show the desktop behind it. Verify a visible target with observe_screen."
            )
        }
        guard sameDestination(as: current), revision == current.revision else {
            throw VisualComputerUseError.invalidArgument(
                "Input not sent. \(sameDestination(as: current) ? "Keyboard or pointer activity was detected." : "The application, window or desktop changed.") Call observe_screen and verify the target again."
            )
        }
    }
}

extension ComputerController {
    static func navigationHit(
        _ point: PointDTO, app: ActiveApplicationDTO, primaryHeight: Double,
        windowAt: (NSPoint) -> Int
    ) -> Bool {
        // AppKit hit testing excludes transparent, non-interactive surfaces
        // (including the full-display Dock surface) and uses bottom-left coordinates.
        guard let id = app.windowID, id > 0, app.windowSharingDisabled == false,
              let frame = app.windowFrame, contains(frame, point) else { return false }
        return windowAt(NSPoint(x: point.x, y: primaryHeight - point.y)) == Int(id)
    }

    func currentDesktop(pointer: PointDTO?, navigation: Bool = false) async throws -> ObservedDesktop {
        let app = try await MainActor.run {
            let windows = Self.onScreenWindows()
            if let pointer { try Self.validatePointer(pointer, windows: windows) }
            let app = Self.applicationDTO(NSWorkspace.shared.frontmostApplication, windows: windows)
            if navigation {
                guard let pointer, Self.navigationHit(
                    pointer, app: app, primaryHeight: CGDisplayBounds(CGMainDisplayID()).height,
                    windowAt: { NSWindow.windowNumber(at: $0, belowWindowWithWindowNumber: 0) }
                ) else {
                    throw VisualComputerUseError.invalidArgument(
                        "Navigation requires an unobscured foreground window. No click sent. Call observe_screen."
                    )
                }
            }
            return app
        }
        return try ObservedDesktop(app: app, displays: displays(), revision: .current())
    }
}
