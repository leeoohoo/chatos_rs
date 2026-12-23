import CoreGraphics
import Foundation
import Testing
@testable import VisualComputerUseMCP

struct ActiveApplicationTests {
    @Test("frontmost window title uses the first visible standard window for the process")
    func frontmostWindowTitleSelection() {
        let windows: [[String: Any]] = [
            [
                kCGWindowOwnerPID as String: NSNumber(value: 99),
                kCGWindowLayer as String: NSNumber(value: 0),
                kCGWindowName as String: "Other App",
            ],
            [
                kCGWindowOwnerPID as String: NSNumber(value: 42),
                kCGWindowLayer as String: NSNumber(value: 1),
                kCGWindowName as String: "Overlay",
            ],
            [
                kCGWindowOwnerPID as String: NSNumber(value: 42),
                kCGWindowLayer as String: NSNumber(value: 0),
                kCGWindowName as String: "  插件验收-20261014  ",
            ],
            [
                kCGWindowOwnerPID as String: NSNumber(value: 42),
                kCGWindowLayer as String: NSNumber(value: 0),
                kCGWindowName as String: "Second Window",
            ],
        ]

        #expect(ComputerController.frontmostWindowTitle(
            processIdentifier: 42,
            windowInfo: windows
        ) == "插件验收-20261014")
    }

    @Test("frontmost window title ignores empty and unrelated windows")
    func frontmostWindowTitleMissing() {
        let windows: [[String: Any]] = [
            [
                kCGWindowOwnerPID as String: NSNumber(value: 42),
                kCGWindowLayer as String: NSNumber(value: 0),
                kCGWindowName as String: "   ",
            ],
            [
                kCGWindowOwnerPID as String: NSNumber(value: 7),
                kCGWindowLayer as String: NSNumber(value: 0),
                kCGWindowName as String: "Unrelated",
            ],
        ]

        #expect(ComputerController.frontmostWindowTitle(
            processIdentifier: 42,
            windowInfo: windows
        ) == nil)
    }

    @Test("running applications match exact user-visible identities")
    func runningApplicationNameMatching() {
        #expect(ComputerController.applicationMatches(
            "QQ音乐",
            name: "QQ音乐",
            bundleIdentifier: "com.tencent.QQMusicMac",
            executableName: "QQMusic",
            bundleName: "QQMusic.app"
        ))
        #expect(ComputerController.applicationMatches(
            "qqmusic.app",
            name: "QQ音乐",
            bundleIdentifier: "com.tencent.QQMusicMac",
            executableName: "QQMusic",
            bundleName: "QQMusic.app"
        ))
        #expect(ComputerController.applicationMatches(
            "com.tencent.QQMusicMac",
            name: "QQ音乐",
            bundleIdentifier: "com.tencent.QQMusicMac",
            executableName: "QQMusic",
            bundleName: "QQMusic.app"
        ))
        #expect(!ComputerController.applicationMatches(
            "QQ",
            name: "QQ音乐",
            bundleIdentifier: "com.tencent.QQMusicMac",
            executableName: "QQMusic",
            bundleName: "QQMusic.app"
        ))
    }
}

extension ActiveApplicationTests {
    private func split(_ x: CGFloat = 0) -> [[String: Any]] {
        [(1, 30, 41), (2, 71, 81), (3, 152, 1448)].map { id, y, height in
            [kCGWindowOwnerPID as String: 42, kCGWindowNumber as String: id,
             kCGWindowLayer as String: 0, kCGWindowSharingState as String: 1,
             kCGWindowBounds as String: CGRect(x: x, y: CGFloat(y), width: 2560, height: CGFloat(height)).dictionaryRepresentation,
             kCGWindowName as String: "Part \(id)"]
        }
    }

    private func app(_ windows: [[String: Any]], _ bundle: String = "com.google.Chrome") -> ActiveApplicationDTO {
        ComputerController.applicationDTO(name: nil, bundle: bundle, pid: 42, windows: windows)
    }

    @Test func fullScreenChromeKeepsAddressBarAndRequiresRealContentHit() throws {
        for x: CGFloat in [0, -2560] {
            let parts = split(x)
            let browser = app(parts)
            #expect(browser.windowFrame == RectDTO(x: x, y: 30, width: 2560, height: 1570))
            #expect(browser.windowID == 3 && browser.windowTitle == "Part 3" && browser.windowSharingDisabled == false)
            for hit in [1, 2, 3, 555] {
                let accepted = ComputerController.navigationHit(.init(x: x + 400, y: 300), app: browser,
                                                                primaryHeight: 1600, windowAt: { _ in hit })
                #expect(accepted == (hit == 3))
            }
            var changed = parts
            changed[1][kCGWindowNumber as String] = 99
            let revision = DesktopRevision(session: 1, input: 0, pointer: 0)
            let previous = ObservedDesktop(app: browser, displays: [], revision: revision)
            #expect(throws: VisualComputerUseError.self) {
                try previous.validate(ObservedDesktop(app: app(changed), displays: [], revision: revision))
            }
        }
    }

    @Test func fullScreenChromeDoesNotSkipDialogsOrUnsharedSurfaces() {
        let parts = split()
        for i in parts.indices {
            for share: Int? in [0, nil] {
                var modified = parts
                modified[i][kCGWindowSharingState as String] = share
                let browser = app(modified)
                #expect(browser.windowSharingDisabled == true && browser.windowTitle == nil)
            }
        }
        var dialog = parts[2]
        dialog[kCGWindowNumber as String] = 9
        dialog[kCGWindowBounds as String] = CGRect(x: 200, y: 360, width: 640, height: 420).dictionaryRepresentation
        #expect(app([dialog] + parts).windowID == 9)
        dialog[kCGWindowOwnerPID as String] = 96
        #expect(app([dialog] + parts).windowSharingDisabled == true)
        #expect(app(parts, "example.app").windowID == 1)
        for key in [kCGWindowOwnerPID, kCGWindowLayer, kCGWindowAlpha, kCGWindowBounds] {
            var modified = parts
            modified[1][key as String] = key == kCGWindowAlpha ? 0 : 96
            #expect(app(modified).windowID == 1)
        }
        for rect in [CGRect(x: 0, y: 76, width: 2560, height: 76), CGRect(x: 0, y: 71, width: 2559, height: 81)] {
            var modified = parts
            modified[1][kCGWindowBounds as String] = rect.dictionaryRepresentation
            #expect(app(modified).windowID == 1)
        }
    }
}

extension ActiveApplicationTests {
    @Test func foregroundChromeIncludesHeaderBackingWithoutSkippingOtherWindows() {
        var windows = split()
        var backing = windows[0]
        backing[kCGWindowNumber as String] = 4
        backing[kCGWindowBounds as String] = CGRect(x: 0, y: 30, width: 2560, height: 158).dictionaryRepresentation
        windows.insert(backing, at: 2)
        let active = app(windows)
        #expect(active.windowID == 3 && active.windowBarIDs == [1, 2, 4])
        #expect(active.windowFrame == RectDTO(x: 0, y: 30, width: 2560, height: 1570))
        #expect(active.windowSharingDisabled == false)
        #expect(!ComputerController.navigationHit(.init(x: 200, y: 175), app: active,
                                                  primaryHeight: 1600, windowAt: { _ in 4 }))
        for i in windows.indices {
            var hidden = windows
            hidden[i][kCGWindowSharingState as String] = 0
            #expect(app(hidden).windowSharingDisabled == true)
        }
        for rect in [CGRect(x: 0, y: 30, width: 2559, height: 158),
                     CGRect(x: 0, y: 30, width: 2560, height: 200),
                     CGRect(x: 0, y: 40, width: 2560, height: 158)] {
            windows[2][kCGWindowBounds as String] = rect.dictionaryRepresentation
            #expect(app(windows).windowID == 1)
        }
    }
}
