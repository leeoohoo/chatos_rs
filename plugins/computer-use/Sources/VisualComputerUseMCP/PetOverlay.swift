@preconcurrency import AppKit
@preconcurrency import ScreenCaptureKit

/// Only the character and compact status bubbles are decorative. ChatOS
/// also owns quick chat, approvals and the workbench. Never filter by PID
/// alone or mask a rectangle of screen pixels.
enum PetOverlay {
    static let bundle = "com.chatos.swift-client"

    static func matches(owner: String?, title: String?, layer: Int, size: CGSize) -> Bool {
        guard owner == bundle, size.width > 0, size.height > 0 else { return false }
        let floating = Int(CGWindowLevelForKey(.floatingWindow))
        switch title {
        case "ChatOS Pet":
            return layer == floating
        case "ChatOS Activity", "ChatOS Running Tasks":
            // The same panel expands into an interactive task inspector.
            return (layer == floating || layer == floating + 1) &&
                size == CGSize(width: 310, height: 112)
        default:
            return false
        }
    }

    static func excluded(_ window: SCWindow) -> Bool {
        matches(owner: window.owningApplication?.bundleIdentifier, title: window.title,
                layer: window.windowLayer, size: window.frame.size)
    }

    // Excluding a window from ScreenCaptureKit does not make it transparent
    // to real input. Resolve the live stack, not the last capture's bounds.
    static func validate(_ point: PointDTO, windows: [[String: Any]],
                         owner: (pid_t) -> String? = { NSRunningApplication(processIdentifier: $0)?.bundleIdentifier }) throws {
        let location = CGPoint(x: point.x, y: point.y)
        for window in windows {
            guard let layer = (window[kCGWindowLayer as String] as? NSNumber)?.intValue, layer > 0,
                  let box = window[kCGWindowBounds as String] as? NSDictionary,
                  let frame = CGRect(dictionaryRepresentation: box), frame.contains(location),
                  let pid = (window[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value,
                  let title = window[kCGWindowName as String] as? String, title.hasPrefix("ChatOS "),
                  matches(owner: owner(pid), title: title, layer: layer, size: frame.size) else { continue }
            throw VisualComputerUseError.invalidArgument(
                "ChatOS pet covers the target on the physical display. Input stopped. Observe again after it moves."
            )
        }
    }
}
