import AppKit
import ChatOSConnector

@MainActor
struct ClipboardPasteTarget {
    let pid: pid_t
    let window: AXUIElement

    static func capture() -> Self? {
        guard NativePasteService.hasAccessibilityAccess,
              let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier,
              pid != ProcessInfo.processInfo.processIdentifier else { return nil }
        let application = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(application, 0.08)
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(application, kAXFocusedWindowAttribute as CFString, &value) == .success,
              let value, CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return Self(pid: pid, window: value as! AXUIElement)
    }

    func pasteWhenFocused(change: Int) {
        Task {
            for _ in 0..<20 {
                try? await Task.sleep(for: .milliseconds(25))
                guard let front = NSWorkspace.shared.frontmostApplication?.processIdentifier,
                      NSPasteboard.general.changeCount == change else { return }
                if front == ProcessInfo.processInfo.processIdentifier { continue }
                guard front == pid, let current = Self.capture(), current.pid == pid,
                      CFEqual(window, current.window),
                      NSPasteboard.general.changeCount == change else { return }
                NativePasteService.postPasteShortcut(to: pid)
                return
            }
        }
    }
}
