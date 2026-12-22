import AppKit

enum DesktopActivity: Equatable {
    case observing, operating, waiting

    init?(tool: String) {
        switch tool {
        case "observe_screen": self = .observing
        case "move_mouse", "click", "scroll", "type_text", "key_press", "activate_application":
            self = .operating
        default: return nil
        }
    }

    func title(chinese: Bool) -> String {
        switch self {
        case .observing: chinese ? "AI 观察中" : "AI viewing"
        case .operating: chinese ? "AI 操作中" : "AI acting"
        case .waiting: chinese ? "AI 等待中" : "AI waiting"
        }
    }
}

// One ChatOS worker owns the desktop between tool calls. Only the end of
// that session releases it, even when the next model response takes minutes.
struct DesktopActivitySession {
    private var tool: DesktopActivity?
    private var waitingAt: ContinuousClock.Instant?

    mutating func begin(_ activity: DesktopActivity) {
        tool = activity
        waitingAt = nil
    }

    mutating func finishTool(at now: ContinuousClock.Instant = .now) -> ContinuousClock.Instant {
        let deadline = now + .milliseconds(1200)
        waitingAt = deadline
        return deadline
    }

    func activity(at now: ContinuousClock.Instant = .now) -> DesktopActivity? {
        guard let tool else { return nil }
        if let waitingAt, now >= waitingAt { return .waiting }
        return tool
    }

    mutating func end() {
        self = .init()
    }
}

extension DesktopActivity {
    static func badgeFrame(in bounds: CGRect, topInset: CGFloat, cursor: CGPoint?) -> CGRect {
        var frame = CGRect(x: (bounds.midX - 79).rounded(), y: bounds.maxY - topInset - 40, width: 158, height: 32)
        if let cursor, frame.insetBy(dx: -30, dy: -30).contains(cursor) {
            frame.origin.x = cursor.x < bounds.midX ? bounds.maxX - frame.width - 12 : bounds.minX + 12
        }
        return frame
    }

    // Draw on the same non-interactive, excluded surface as the virtual cursor.
    // Do not start or retain a capture stream just to display the status.
    @MainActor func draw(in bounds: CGRect, topInset: CGFloat, cursor: CGPoint?) {
        let rect = Self.badgeFrame(in: bounds, topInset: topInset, cursor: cursor)
        let pill = NSBezierPath(roundedRect: rect, xRadius: 16, yRadius: 16)
        NSColor(srgbRed: 0.07, green: 0.09, blue: 0.14, alpha: 0.96).setFill()
        pill.fill()
        NSColor.white.withAlphaComponent(0.22).setStroke()
        pill.lineWidth = 1
        pill.stroke()
        let accent: NSColor = switch self {
        case .observing: .init(srgbRed: 0.40, green: 0.78, blue: 1, alpha: 1)
        case .operating: .init(srgbRed: 0.29, green: 0.94, blue: 0.77, alpha: 1)
        case .waiting: .init(srgbRed: 1, green: 0.76, blue: 0.38, alpha: 1)
        }
        accent.setFill()
        let label = title(chinese: Locale.preferredLanguages.first?.hasPrefix("zh") == true)
        let text = NSAttributedString(string: "ChatOS  ·  " + label, attributes: [
            .foregroundColor: NSColor.white, .font: NSFont.systemFont(ofSize: 12, weight: .semibold)
        ])
        let size = text.size()
        let left = (rect.midX - (size.width + 15) / 2).rounded()
        NSBezierPath(ovalIn: CGRect(x: left, y: rect.midY - 4, width: 8, height: 8)).fill()
        text.draw(at: CGPoint(x: left + 15, y: (rect.midY - size.height / 2).rounded()))
    }
}
