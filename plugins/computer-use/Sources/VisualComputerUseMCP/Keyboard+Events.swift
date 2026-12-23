@preconcurrency import CoreGraphics
import Foundation

extension Keyboard {
    struct TextInput: Sendable {
        let commands: [ComputerController.TextInputCommand]
        let lineHash: Int?

        init(_ text: String) {
            commands = ComputerController.textInputCommands(text)
            lineHash = text.utf16.count <= 128 ? try? TextExpectation(text).hashValue : nil
        }
    }

    struct ModifierState {
        let hardware: CGEventFlags
        let session: CGEventFlags

        static var current: Self {
            Self(hardware: CGEventSource.flagsState(.hidSystemState),
                 session: CGEventSource.flagsState(.combinedSessionState))
        }

        func requireReleased() throws {
            let modifiers: CGEventFlags = [.maskCommand, .maskControl, .maskAlternate, .maskShift, .maskSecondaryFn]
            guard hardware.union(session).intersection(modifiers).isEmpty else {
                throw VisualComputerUseError.invalidArgument(
                    "Input blocked by an active modifier. Wait for release and use observe_screen to verify focus."
                )
            }
        }
    }

    struct EventPair {
        let down: CGEvent
        let up: CGEvent

        func dispatch(
            state: ModifierState = .current,
            post: (CGEvent, CGEvent) throws -> Void
        ) throws {
            try state.requireReleased()
            try post(down, up)
        }
    }

    static func events(for command: ComputerController.TextInputCommand) throws -> EventPair {
        switch command {
        case .unicode(let units):
            // macOS key code 0 is ANSI A. Avoid presenting literal text as
            // a physical letter to global shortcuts or key-code based handlers.
            return try makePair(key: .max, flags: [], units: units)
        case .key(let code):
            return try makePair(key: code, flags: [])
        }
    }

    // A remote Open panel needs a valid, non-letter carrier for Unicode.
    // Only the explicit file picker action may use this event pair.
    static func filePickerEvents(suffix: [UniChar]) throws -> EventPair {
        try makePair(key: 49, flags: [], units: suffix)
    }

    static func events(for shortcut: ParsedShortcut) throws -> EventPair {
        try makePair(key: shortcut.keyCode, flags: shortcut.flags)
    }

    // Never share a shortcut's event source with subsequent text or post
    // synthetic modifier releases for keys the user may be holding.
    private static func makePair(key: CGKeyCode, flags: CGEventFlags, units: [UniChar]? = nil) throws -> EventPair {
        guard let source = CGEventSource(stateID: .privateState),
              let down = CGEvent(keyboardEventSource: source, virtualKey: key, keyDown: true),
              let up = CGEvent(keyboardEventSource: source, virtualKey: key, keyDown: false) else {
            throw VisualComputerUseError.eventCreationFailed("keyboard")
        }
        if let units {
            units.withUnsafeBufferPointer { buffer in
                down.keyboardSetUnicodeString(stringLength: buffer.count, unicodeString: buffer.baseAddress)
                up.keyboardSetUnicodeString(stringLength: buffer.count, unicodeString: buffer.baseAddress)
            }
        }
        down.flags = flags
        up.flags = []
        return EventPair(down: down, up: up)
    }

    static func sendText(
        _ commands: [ComputerController.TextInputCommand],
        target: ObservedDesktop,
        isolation: isolated (any Actor)? = #isolation,
        current: () async throws -> ObservedDesktop,
        modifiers: () -> ModifierState = { .current },
        post: (pid_t, CGEvent, CGEvent) -> Void
    ) async throws {
        guard let pid = target.pid, pid > 0 else {
            throw VisualComputerUseError.invalidArgument(
                "Text not sent. Use observe_screen to verify the foreground application."
            )
        }
        for (posted, command) in commands.enumerated() {
            do {
                try Task.checkCancellation()
                let pair = try events(for: command)
                // Process-targeted events don't go through the HID tap. Treat any
                // new physical key-down as interference, even after the first chunk.
                try target.validate(try await current())
                try pair.dispatch(state: modifiers()) { down, up in
                    try Task.checkCancellation()
                    post(pid, down, up)
                }
            } catch let error as DisplayUnavailable {
                // Preserve display invalidation and the no-retry rule for writes.
                throw error
            } catch {
                guard posted > 0 else { throw error }
                throw VisualComputerUseError.invalidArgument(
                    "Text input interrupted. Some text may have been entered. Do not resend. Use observe_screen to verify the result."
                )
            }
        }
    }
}

extension ComputerController {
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
}
