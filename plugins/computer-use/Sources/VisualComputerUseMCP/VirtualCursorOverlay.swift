@preconcurrency import AppKit
@preconcurrency import CoreGraphics
import Foundation

@MainActor
final class VirtualCursorOverlay: NSObject {
    private final class OverlayWindow: NSPanel {
        override var canBecomeKey: Bool { false }
        override var canBecomeMain: Bool { false }
    }

    private final class CursorView: NSView {
        var activity: DesktopActivity?
        var topInset: CGFloat = 30
        var cursor: CGPoint?
        var trail: [CGPoint] = []

        override var isOpaque: Bool { false }

        override func draw(_ dirtyRect: NSRect) {
            super.draw(dirtyRect)
            guard let context = NSGraphicsContext.current?.cgContext else { return }
            Self.drawTrail(trail, in: context)
            activity?.draw(in: bounds, topInset: topInset, cursor: cursor)
            if let cursor {
                Self.drawPointer(at: cursor, in: context)
            }
        }

        private static func drawTrail(
            _ points: [CGPoint],
            in context: CGContext
        ) {
            CursorArtwork.drawTrail(points, in: context)
        }

        private static func drawPointer(
            at point: CGPoint,
            in context: CGContext
        ) {
            CursorArtwork.drawPointer(at: point, size: 27, in: context)
        }
    }

    private struct Surface {
        let window: NSWindow
        let view: CursorView
    }

    private var surfaces: [UInt32: Surface] = [:]
    private var session = DesktopActivitySession()
    private var waitingTransition: Task<Void, Never>?

    override init() {
        super.init()
        _ = NSApplication.shared
        NotificationCenter.default.addObserver(
            self, selector: #selector(screensChanged(_:)),
            name: NSApplication.didChangeScreenParametersNotification, object: nil
        )
        NSWorkspace.shared.notificationCenter.addObserver(
            self, selector: #selector(screensChanged(_:)),
            name: NSWorkspace.activeSpaceDidChangeNotification, object: nil
        )
    }

    func begin(_ next: DesktopActivity) {
        waitingTransition?.cancel()
        waitingTransition = nil
        session.begin(next)
        // Show the badge before the first capture or input, even without a reticle.
        if surfaces.isEmpty { synchronizeSurfaces() }
        refreshActivity()
    }

    func finishTool() {
        waitingTransition?.cancel()
        let deadline = session.finishTool()
        waitingTransition = Task { [weak self] in
            do {
                try await Task.sleep(until: deadline, clock: .continuous)
                try Task.checkCancellation()
                self?.refreshActivity()
            } catch { /* A later action superseded this timer. */ }
        }
    }

    func endSession() {
        waitingTransition?.cancel()
        waitingTransition = nil
        session.end()
        for surface in surfaces.values { surface.window.close() }
        surfaces.removeAll()
    }

    private func refreshActivity(orderFront: Bool = false) {
        guard let activity = session.activity() else { return }
        for surface in surfaces.values {
            surface.view.activity = activity
            surface.view.needsDisplay = true
            if orderFront || !surface.window.isVisible {
                surface.view.displayIfNeeded()
                surface.window.orderFrontRegardless()
            }
        }
    }

    @objc private func screensChanged(_ notification: Notification) {
        guard session.activity() != nil else { return }
        synchronizeSurfaces()
        refreshActivity(orderFront: true)
    }

    func show(
        cursor: PointDTO,
        trail: [PointDTO],
        displays: [DisplayDTO]
    ) {
        if displays.contains(where: { surfaces[$0.id] == nil }) {
            synchronizeSurfaces()
            refreshActivity()
        }
        for display in displays {
            guard let surface = surfaces[display.id] else { continue }
            surface.view.cursor = localPoint(cursor, display: display)
            surface.view.trail = trail.compactMap {
                localPoint($0, display: display)
            }
            surface.view.needsDisplay = true
            surface.view.displayIfNeeded()
            surface.window.orderFrontRegardless()
        }
    }

    private func synchronizeSurfaces() {
        var validIDs = Set<UInt32>()
        for screen in NSScreen.screens {
            guard let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber
            else { continue }
            let id = number.uint32Value
            validIDs.insert(id)
            let surface = surfaces[id] ?? makeSurface(on: screen)
            if surface.window.frame != screen.frame {
                surface.window.setFrame(screen.frame, display: false)
                surface.view.cursor = nil
                surface.view.trail = []
            }
            surface.view.topInset = max(24, screen.safeAreaInsets.top, screen.frame.maxY - screen.visibleFrame.maxY)
            surfaces[id] = surface
        }
        for id in surfaces.keys where !validIDs.contains(id) {
            surfaces[id]?.window.close()
            surfaces.removeValue(forKey: id)
        }
    }

    private func makeSurface(on screen: NSScreen) -> Surface {
        let window = OverlayWindow(
            contentRect: screen.frame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.hidesOnDeactivate = false
        window.animationBehavior = .none
        let view = CursorView(frame: NSRect(origin: .zero, size: screen.frame.size))
        view.wantsLayer = true
        view.layer?.backgroundColor = NSColor.clear.cgColor
        window.contentView = view
        window.backgroundColor = .clear
        window.isOpaque = false
        window.hasShadow = false
        window.ignoresMouseEvents = true
        window.acceptsMouseMovedEvents = false
        window.level = .screenSaver
        window.collectionBehavior = [
            .canJoinAllSpaces,
            .canJoinAllApplications,
            .fullScreenAuxiliary,
            .stationary,
            .ignoresCycle
        ]
        window.sharingType = .none
        return Surface(window: window, view: view)
    }

    private func localPoint(
        _ point: PointDTO,
        display: DisplayDTO
    ) -> CGPoint? {
        guard ComputerController.contains(display.frame, point) else { return nil }
        return CGPoint(
            x: point.x - display.frame.x,
            y: display.frame.height - (point.y - display.frame.y)
        )
    }
}
