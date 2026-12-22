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
    static let badgeSize = CGSize(width: 274, height: 48)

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

    @MainActor var background: NSColor {
        switch self {
        case .observing: .init(srgbRed: 0.10, green: 0.29, blue: 0.83, alpha: 1)
        case .operating: .init(srgbRed: 0.02, green: 0.43, blue: 0.28, alpha: 1)
        case .waiting: .init(srgbRed: 1, green: 0.76, blue: 0.31, alpha: 1)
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
        hasShadow = floating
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
    private let label = NSTextField(labelWithString: "")
    private var current: DesktopActivity?
    private var screenFrame: CGRect = .zero
    private var topInset: CGFloat = 0

    init() {
        let size = DesktopActivity.badgeSize
        let view = NSView(frame: NSRect(origin: .zero, size: size))
        view.wantsLayer = true
        view.layer?.cornerRadius = size.height / 2
        view.layer?.borderWidth = 1.5
        view.layer?.borderColor = NSColor.white.withAlphaComponent(0.7).cgColor
        label.font = .systemFont(ofSize: 18, weight: .semibold)
        label.alignment = .center
        label.frame = NSRect(x: 0, y: 11, width: size.width, height: 26)
        view.addSubview(label)
        panel = DesktopOverlayPanel(frame: view.frame, floating: true)
        panel.contentView = view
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
            label.stringValue = "ChatOS  ·  " + activity.title(chinese: chinese)
            label.textColor = activity == .waiting ? .black : .white
            panel.contentView?.layer?.backgroundColor = activity.background.cgColor
        }
        position(avoiding: cursor)
        if orderFront || !panel.isVisible { panel.orderFrontRegardless() }
    }

    func close() {
        panel.close()
    }
}
