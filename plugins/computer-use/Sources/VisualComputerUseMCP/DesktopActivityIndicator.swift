import AppKit

enum DesktopActivity: Equatable {
    case observing, operating, waiting

    init?(tool: String) {
        switch tool {
        case "observe_screen", "workflow_verify": self = .observing
        case "workflow_run", "workflow_upload", "workflow_commit",
             "move_mouse", "click", "scroll", "type_text", "enter_file_path", "select_file", "run_visual_steps", "key_press", "activate_application":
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
    static let badgeSize = CGSize(width: 158, height: 32)

    static func badgeFrame(in bounds: CGRect, topInset: CGFloat, cursor: CGPoint?) -> CGRect {
        let size = badgeSize
        var frame = CGRect(
            x: (bounds.midX - size.width / 2).rounded(),
            y: bounds.maxY - topInset - 24 - size.height,
            width: size.width, height: size.height
        )
        // Keep the badge near the same landmark when the reticle approaches.
        let clearance: CGFloat = 30
        if let cursor, frame.insetBy(dx: -clearance, dy: -clearance).contains(cursor) {
            frame.origin.y -= frame.height + 2 * clearance
        }
        return frame
    }

    @MainActor func badgeImage(chinese: Bool) -> NSImage {
        let label = title(chinese: chinese)
        return NSImage(size: Self.badgeSize, flipped: false) { [activity = self] rect in
            let pill = NSBezierPath(roundedRect: rect, xRadius: 16, yRadius: 16)
            NSColor(srgbRed: 0.07, green: 0.09, blue: 0.14, alpha: 0.96).setFill()
            pill.fill()
            NSColor.white.withAlphaComponent(0.22).setStroke()
            pill.lineWidth = 1
            pill.stroke()
            let accent: NSColor = switch activity {
            case .observing: .init(srgbRed: 0.40, green: 0.78, blue: 1, alpha: 1)
            case .operating: .init(srgbRed: 0.29, green: 0.94, blue: 0.77, alpha: 1)
            case .waiting: .init(srgbRed: 1, green: 0.76, blue: 0.38, alpha: 1)
            }
            accent.setFill()
            let text = NSAttributedString(string: "ChatOS  ·  " + label, attributes: [
                .foregroundColor: NSColor.white, .font: NSFont.systemFont(ofSize: 12, weight: .semibold)
            ])
            let size = text.size()
            let left = (rect.midX - (size.width + 15) / 2).rounded()
            NSBezierPath(ovalIn: CGRect(x: left, y: rect.midY - 4, width: 8, height: 8)).fill()
            text.draw(at: CGPoint(x: left + 15, y: (rect.midY - size.height / 2).rounded()))
            return true
        }
    }
}

// Both panels stay passive and are excluded from the plugin's desktop capture.
@MainActor
final class DesktopOverlayPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    convenience init(frame: NSRect, floating: Bool) {
        self.init(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel],
                  backing: .buffered, defer: false)
        isReleasedWhenClosed = false
        hidesOnDeactivate = false
        isFloatingPanel = floating
        isOpaque = false
        backgroundColor = .clear
        animationBehavior = .none
        ignoresMouseEvents = true
        acceptsMouseMovedEvents = false
        hasShadow = false
        level = .screenSaver
        collectionBehavior = [
            .canJoinAllSpaces, .canJoinAllApplications, .fullScreenAuxiliary, .stationary, .ignoresCycle
        ]
        sharingType = .none
    }
}

// The user relies on this panel even while the cursor surface is idle or redrawing.
@MainActor
final class DesktopActivityIndicator {
    private let panel: DesktopOverlayPanel
    private let badge = NSImageView(frame: NSRect(origin: .zero, size: DesktopActivity.badgeSize))
    private var current: DesktopActivity?
    private var screenFrame: CGRect = .zero
    private var topInset: CGFloat = 0

    init() {
        panel = DesktopOverlayPanel(frame: badge.frame, floating: true)
        badge.imageScaling = .scaleNone
        panel.contentView = badge
    }

    func updateScreen(_ screen: NSScreen) {
        screenFrame = screen.frame
        topInset = max(26, screen.safeAreaInsets.top, screen.frame.maxY - screen.visibleFrame.maxY)
    }

    func position(avoiding cursor: CGPoint?) {
        let local = DesktopActivity.badgeFrame(
            in: CGRect(origin: .zero, size: screenFrame.size), topInset: topInset, cursor: cursor
        )
        let frame = local.offsetBy(dx: screenFrame.minX, dy: screenFrame.minY)
        if panel.frame != frame { panel.setFrame(frame, display: true) }
    }

    func show(_ activity: DesktopActivity, avoiding cursor: CGPoint?, orderFront: Bool) {
        if current != activity {
            current = activity
            let chinese = Locale.preferredLanguages.first?.hasPrefix("zh") == true
            badge.image = activity.badgeImage(chinese: chinese)
        }
        position(avoiding: cursor)
        if orderFront || !panel.isVisible { panel.orderFrontRegardless() }
    }

    func close() {
        panel.close()
    }
}
