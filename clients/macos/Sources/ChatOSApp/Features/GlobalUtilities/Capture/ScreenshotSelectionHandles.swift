import AppKit

struct ScreenshotSelectionDrag {
    enum Handle: CaseIterable {
        case move, left, right, top, bottom, topLeft, topRight, bottomLeft, bottomRight

        var left: Bool { self == .left || self == .topLeft || self == .bottomLeft }
        var right: Bool { self == .right || self == .topRight || self == .bottomRight }
        var top: Bool { self == .top || self == .topLeft || self == .topRight }
        var bottom: Bool { self == .bottom || self == .bottomLeft || self == .bottomRight }

        func center(in rect: CGRect) -> CGPoint {
            CGPoint(x: left ? rect.minX : right ? rect.maxX : rect.midX,
                    y: bottom ? rect.minY : top ? rect.maxY : rect.midY)
        }

        @MainActor var cursor: NSCursor {
            if self == .move { return .openHand }
            if #available(macOS 15, *) {
                let position: NSCursor.FrameResizePosition = switch self {
                case .topLeft: .topLeft
                case .topRight: .topRight
                case .bottomLeft: .bottomLeft
                case .bottomRight: .bottomRight
                case .top: .top
                case .bottom: .bottom
                case .left: .left
                case .right: .right
                case .move: .top
                }
                return .frameResize(position: position, directions: .all)
            }
            if (left || right) && (top || bottom) { return .crosshair }
            return left || right ? .resizeLeftRight : .resizeUpDown
        }
    }

    let handle: Handle
    let start: CGPoint
    let initial: CGRect

    static func handle(at point: CGPoint, in rect: CGRect) -> Handle? {
        guard rect.insetBy(dx: -6, dy: -6).contains(point) else { return nil }
        // Leave a draggable center even for very small selections.
        let x = min(6, rect.width / 4)
        let y = min(6, rect.height / 4)
        let left = point.x <= rect.minX + x
        let right = point.x >= rect.maxX - x
        if point.y <= rect.minY + y { return left ? .bottomLeft : right ? .bottomRight : .bottom }
        if point.y >= rect.maxY - y { return left ? .topLeft : right ? .topRight : .top }
        return left ? .left : right ? .right : .move
    }

    func rect(at point: CGPoint, within bounds: CGRect) -> CGRect {
        let dx = (point.x - start.x).rounded()
        let dy = (point.y - start.y).rounded()
        if handle == .move {
            return CGRect(x: min(max(initial.minX + dx, bounds.minX), bounds.maxX - initial.width),
                          y: min(max(initial.minY + dy, bounds.minY), bounds.maxY - initial.height),
                          width: initial.width, height: initial.height)
        }
        var x = initial.minX, y = initial.minY
        var maxX = initial.maxX, maxY = initial.maxY
        if handle.left { x = min(max(x + dx, bounds.minX), maxX - 4) }
        if handle.right { maxX = max(min(maxX + dx, bounds.maxX), x + 4) }
        if handle.bottom { y = min(max(y + dy, bounds.minY), maxY - 4) }
        if handle.top { maxY = max(min(maxY + dy, bounds.maxY), y + 4) }
        return CGRect(x: x, y: y, width: maxX - x, height: maxY - y)
    }
}

/// A sibling of the drawing canvas so the dimming, handles and size badge never enter an export.
@MainActor
final class ScreenshotSelectionHandles: NSView {
    var onCancel: (() -> Void)?
    var onDragStateChanged: ((Bool) -> Void)?
    var canAdjust: () -> Bool = { true }
    var moveMode = true {
        didSet { window?.invalidateCursorRects(for: self) }
    }

    private let canvas: ScreenshotAnnotationView
    private var drag: ScreenshotSelectionDrag?
    var isDragging: Bool { drag != nil }
    private var rect: CGRect { canvas.selectionRect }

    init(canvas: ScreenshotAnnotationView) {
        self.canvas = canvas
        super.init(frame: canvas.frame)
        wantsLayer = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func hitTest(_ point: NSPoint) -> NSView? {
        let local = convert(point, from: superview)
        guard bounds.contains(local) else { return nil }
        guard let handle = ScreenshotSelectionDrag.handle(at: local, in: rect) else { return self }
        if !canAdjust() { return self }
        if rect.contains(local), canvas.pickPoint != nil { return nil }
        if !moveMode, !NSEvent.modifierFlags.contains(.option) {
            if handle == .move { return nil }
            // Keep small images drawable. Their handles also extend outside the frame.
            if (rect.width < 24 || rect.height < 24), rect.contains(local) { return nil }
        }
        return self
    }

    override func resetCursorRects() {
        if moveMode { addCursorRect(rect, cursor: .openHand) }
        for handle in ScreenshotSelectionDrag.Handle.allCases where handle != .move {
            let center = handle.center(in: rect)
            let width: CGFloat = handle.left || handle.right ? 12 : max(0, rect.width - 12)
            let height: CGFloat = handle.top || handle.bottom ? 12 : max(0, rect.height - 12)
            addCursorRect(CGRect(x: center.x - width / 2, y: center.y - height / 2,
                                 width: width, height: height), cursor: handle.cursor)
        }
    }

    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        guard let handle = ScreenshotSelectionDrag.handle(at: point, in: rect) else {
            onCancel?()
            return
        }
        guard canAdjust() else { return }
        canvas.commitActiveTextEditing()
        drag = ScreenshotSelectionDrag(handle: handle, start: point, initial: rect)
        onDragStateChanged?(true)
        if handle == .move { NSCursor.closedHand.set() }
        needsDisplay = true
    }

    override func mouseDragged(with event: NSEvent) {
        guard let drag else { return }
        let point = convert(event.locationInWindow, from: nil)
        let next = drag.rect(at: point, within: bounds)
        if next != rect {
            canvas.selectionRect = next
            needsDisplay = true
        }
    }

    override func mouseUp(with event: NSEvent) {
        guard let drag else { return }
        mouseDragged(with: event)
        self.drag = nil
        drag.handle.cursor.set()
        window?.invalidateCursorRects(for: canvas)
        window?.invalidateCursorRects(for: self)
        onDragStateChanged?(false)
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        let mask = NSBezierPath(rect: bounds)
        mask.appendRect(rect)
        mask.windingRule = .evenOdd
        NSColor.black.withAlphaComponent(0.42).setFill()
        mask.fill()

        NSColor.controlAccentColor.setStroke()
        let border = NSBezierPath(rect: rect.insetBy(dx: 0.5, dy: 0.5))
        border.lineWidth = 1.5
        border.stroke()
        for handle in ScreenshotSelectionDrag.Handle.allCases where handle != .move {
            if !handle.top && !handle.bottom && rect.height < 26 { continue }
            if !handle.left && !handle.right && rect.width < 26 { continue }
            let center = handle.center(in: rect)
            let dot = NSBezierPath(ovalIn: CGRect(x: center.x - 4, y: center.y - 4, width: 8, height: 8))
            NSColor.white.setFill()
            dot.fill()
            dot.lineWidth = 1.5
            dot.stroke()
        }
        if isDragging {
            let label = "\(Int(rect.width)) × \(Int(rect.height))"
            let attributes: [NSAttributedString.Key: Any] = [
                .font: NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .semibold),
                .foregroundColor: NSColor.white
            ]
            let size = label.size(withAttributes: attributes)
            let badge = CGRect(x: min(rect.minX + 8, bounds.maxX - size.width - 24),
                               y: max(8, rect.maxY + 10 + size.height + 8 < bounds.maxY
                                      ? rect.maxY + 10 : rect.maxY - size.height - 16),
                               width: size.width + 16, height: size.height + 8)
            NSColor.black.withAlphaComponent(0.75).setFill()
            NSBezierPath(roundedRect: badge, xRadius: 6, yRadius: 6).fill()
            label.draw(at: CGPoint(x: badge.minX + 8, y: badge.minY + 4), withAttributes: attributes)
        }
    }
}
