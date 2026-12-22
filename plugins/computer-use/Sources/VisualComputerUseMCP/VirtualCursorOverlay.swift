@preconcurrency import AppKit
@preconcurrency import CoreGraphics
import Foundation

@MainActor
final class VirtualCursorOverlay: @unchecked Sendable {
    private final class OverlayWindow: NSWindow {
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
            if let cursor {
                activity?.draw(in: bounds, topInset: topInset, cursor: cursor)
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
    private var activity: DesktopActivity?
    private var dismissal: Task<Void, Never>?

    func begin(_ next: DesktopActivity) {
        dismissal?.cancel()
        dismissal = nil
        updateActivity(next)
    }

    func finish() {
        dismissal?.cancel()
        dismissal = Task { [weak self] in
            do {
                try await Task.sleep(for: .milliseconds(1200))
                try Task.checkCancellation()
                self?.updateActivity(.waiting)
                try await Task.sleep(for: .milliseconds(28_800))
                try Task.checkCancellation()
                self?.remove()
            } catch { /* A later action superseded this timer. */ }
        }
    }

    func remove() {
        dismissal?.cancel()
        dismissal = nil
        activity = nil
        hide()
    }

    private func updateActivity(_ next: DesktopActivity) {
        guard activity != next else { return }
        activity = next
        for surface in surfaces.values {
            surface.view.activity = next
            surface.view.needsDisplay = true
        }
    }

    init() {
        _ = NSApplication.shared
    }

    func show(
        cursor: PointDTO,
        trail: [PointDTO],
        displays: [DisplayDTO]
    ) {
        synchronizeSurfaces(displays: displays)
        for display in displays {
            guard let surface = surfaces[display.id] else { continue }
            surface.view.activity = activity
            surface.view.cursor = localPoint(cursor, display: display)
            surface.view.trail = trail.compactMap {
                localPoint($0, display: display)
            }
            surface.view.needsDisplay = true
            surface.view.displayIfNeeded()
            surface.window.orderFrontRegardless()
        }
    }

    func hide() {
        for surface in surfaces.values {
            surface.window.orderOut(nil)
        }
    }

    private func synchronizeSurfaces(displays: [DisplayDTO]) {
        let validIDs = Set(displays.map(\.id))
        for id in surfaces.keys where !validIDs.contains(id) {
            surfaces[id]?.window.close()
            surfaces.removeValue(forKey: id)
        }

        for display in displays where surfaces[display.id] == nil {
            guard let screen = NSScreen.screens.first(where: {
                ($0.deviceDescription[
                    NSDeviceDescriptionKey("NSScreenNumber")
                ] as? NSNumber)?.uint32Value == display.id
            }) else { continue }

            let window = OverlayWindow(
                contentRect: screen.frame,
                styleMask: [.borderless],
                backing: .buffered,
                defer: false,
                screen: screen
            )
            let view = CursorView(frame: NSRect(origin: .zero, size: screen.frame.size))
            view.topInset = max(24, screen.safeAreaInsets.top, screen.frame.maxY - screen.visibleFrame.maxY)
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
                .fullScreenAuxiliary,
                .stationary,
                .ignoresCycle
            ]
            window.sharingType = .none
            surfaces[display.id] = Surface(window: window, view: view)
        }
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
