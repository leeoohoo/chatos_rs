import AppKit
import Testing
@testable import VisualComputerUseMCP

// Only inspect in-memory events. Never post to a system event tap in these tests.
struct KeyboardEventTests {
    private func desktop(
        pid: Int32 = 42, window: UInt32 = 77, session: UInt64 = 1,
        keys: UInt64 = 0, pointer: UInt64 = 0, hidden: Bool = false
    ) -> ObservedDesktop {
        ObservedDesktop(
            app: .init(name: nil, bundleIdentifier: nil, processIdentifier: pid, windowID: window,
                       windowFrame: nil, windowSharingDisabled: hidden, windowTitle: nil),
            displays: [],
            revision: .init(session: session, input: keys, pointer: pointer)
        )
    }

    @Test func pathAfterGoToFolderCannotBecomeCommandShiftA() async throws {
        let shortcut = try Keyboard.events(for: Keyboard.parseShortcut(["cmd", "shift", "g"]))
        #expect(shortcut.down.getIntegerValueField(.keyboardEventKeycode) == 5)
        #expect(shortcut.down.flags == [.maskCommand, .maskShift])
        #expect(shortcut.up.flags.isEmpty)

        let path = "/Volumes/本地目录/📦/plugins/computer-use/open-computer-use-0.9.1.tgz"
        let input = Keyboard.TextInput(path)
        #expect(input.commands.count > 1)
        var delivered = ""
        var posted: UInt64 = 0
        try await Keyboard.sendText(input.commands, target: desktop(), current: {
            desktop(keys: posted)
        }, send: { pair in
            try pair.dispatch(hardware: [], session: []) { down, up in
                #expect(down.type == .keyDown && up.type == .keyUp)
                for event in [down, up] {
                    #expect(event.flags.isEmpty)
                    #expect(event.getIntegerValueField(.keyboardEventKeycode) == Int64(CGKeyCode.max))
                }
                let native = try #require(NSEvent(cgEvent: down))
                #expect(native.keyCode != 0)
                delivered += try #require(native.characters)
                posted += 1
            }
        })
        #expect(delivered == path)
        #expect(posted == UInt64(input.commands.count))
    }

    @Test func onlyAnExplicitShortcutCarriesCommandShiftA() throws {
        let shortcut = try Keyboard.events(for: Keyboard.parseShortcut(["cmd", "shift", "a"]))
        #expect(shortcut.down.getIntegerValueField(.keyboardEventKeycode) == 0)
        #expect(shortcut.down.flags == [.maskCommand, .maskShift])
        #expect(shortcut.up.flags.isEmpty)
        let expected = [Int64(CGKeyCode.max), 36, 48]
        let commands = Keyboard.TextInput("A\r\n\t").commands
        #expect(commands.count == expected.count)
        for (command, code) in zip(commands, expected) {
            let pair = try Keyboard.events(for: command)
            for event in [pair.down, pair.up] {
                #expect(event.getIntegerValueField(.keyboardEventKeycode) == code)
                #expect(event.flags.isEmpty)
            }
        }
    }

    @Test func activeHardwareOrSessionModifiersPreventDispatch() throws {
        let text = try Keyboard.events(for: .unicode(Array("path".utf16)))
        let shortcut = try Keyboard.events(for: Keyboard.parseShortcut(["cmd", "g"]))
        let modifiers: [CGEventFlags] = [
            .maskCommand, .maskShift, .maskAlternate, .maskControl, .maskSecondaryFn, [.maskCommand, .maskShift]
        ]
        for pair in [text, shortcut] {
            var count = 0
            for flag in modifiers {
                #expect(throws: VisualComputerUseError.self) {
                    try pair.dispatch(hardware: flag, session: []) { _, _ in count += 1 }
                }
                #expect(throws: VisualComputerUseError.self) {
                    try pair.dispatch(hardware: [], session: flag) { _, _ in count += 1 }
                }
            }
            #expect(count == 0)
            try pair.dispatch(hardware: .maskAlphaShift, session: .maskAlphaShift) { _, _ in count += 1 }
            #expect(count == 1)
        }
    }

    @Test func desktopChangeBeforeFirstChunkPreventsAllInput() async {
        let commands = Keyboard.TextInput("private-text").commands
        for changed in [desktop(pid: 9), desktop(keys: 1), desktop(hidden: true)] {
            await #expect(throws: VisualComputerUseError.self) {
                try await Keyboard.sendText(commands, target: desktop(), current: { changed }, send: { _ in
                    Issue.record("Should stop before the first chunk")
                })
            }
        }
    }

    @Test func interruptionStopsRemainingChunksWithoutReplayingOrExposingText() async {
        let commands = Keyboard.TextInput("private-text/private-text/private-text/private-text").commands
        #expect(commands.count >= 3)
        for changed in [desktop(pid: 9), desktop(window: 8), desktop(session: 2), desktop(keys: 2),
                        desktop(pointer: 1), desktop(hidden: true), desktop()] {
            var posted = 0
            do {
                try await Keyboard.sendText(commands, target: desktop(), current: {
                    posted == 0 ? desktop() : changed
                }, send: { pair in
                    // Only the unchanged desktop case simulates a modifier arriving mid-input.
                    let flags: CGEventFlags = posted > 0 && changed == desktop() ? [.maskCommand, .maskShift] : []
                    try pair.dispatch(hardware: [], session: flags) { _, _ in posted += 1 }
                })
                Issue.record("Should stop before the second chunk")
            } catch {
                #expect(error.localizedDescription.contains("Do not resend"))
                #expect(error.localizedDescription.contains("observe_screen"))
                #expect(!error.localizedDescription.contains("private-text"))
            }
            #expect(posted == 1)
        }
    }

    @Test func displayLossDuringTypingPreservesRecoveryError() async {
        let commands = Keyboard.TextInput("first\nsecond").commands
        var posted = 0
        await #expect(throws: DisplayUnavailable.inactive) {
            try await Keyboard.sendText(commands, target: desktop(), current: {
                guard posted == 0 else { throw DisplayUnavailable.inactive }
                return desktop()
            }, send: { _ in posted += 1 })
        }
        #expect(posted == 1)
    }

    @Test func changedForegroundAfterLastChunkCannotConfirmTyping() throws {
        let original = desktop()
        try MCPService.verifyTextDestination(original, after: desktop(keys: 1), postedKeys: 1)
        for changed in [desktop(pid: 123), desktop(window: 55), desktop(session: 2),
                        desktop(keys: 2), desktop(pointer: 1)] {
            #expect(throws: VisualComputerUseError.self) {
                try MCPService.verifyTextDestination(original, after: changed, postedKeys: 1)
            }
        }
    }
}
