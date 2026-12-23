import CoreGraphics
import Foundation
import MCP
import Testing
import os
@testable import VisualComputerUseMCP

struct FilePickerPathTests {
    private let panel = RectDTO(x: 0, y: 0, width: 880, height: 448)
    private let field = RectDTO(x: 210, y: 52, width: 460, height: 345)

    private func desktop(
        _ id: UInt32 = 2, pid: Int32 = 42, keys: UInt64 = 1, clicks: UInt64 = 0,
        session: UInt64 = 0, hidden: Bool? = false, bounds: RectDTO? = nil
    ) -> ObservedDesktop {
        ObservedDesktop(
            app: .init(name: nil, bundleIdentifier: nil, processIdentifier: pid, windowID: id,
                       windowFrame: bounds ?? (id == 1 ? panel : field), windowSharingDisabled: hidden, windowTitle: nil),
            displays: [], revision: .init(session: session, input: keys, pointer: clicks)
        )
    }

    private func sheet() throws -> FilePickerSheet {
        try #require(FilePickerSheet(parent: desktop(1, keys: 0), sheet: desktop()))
    }

    @Test func delayedSheetRequiresTheVisibleHeaderAndExpiresFromTheSlash() throws {
        let start = ContinuousClock.now
        var transition = FilePickerTransition(parent: desktop(1, keys: 0), now: start)
        let parentVisible = transition.update(desktop(1), region: panel, settled: true)
        #expect(parentVisible)
        #expect(transition.sheet == nil && !transition.ready)
        let sheetOpening = transition.update(desktop(), region: panel, settled: false)
        #expect(sheetOpening)
        #expect(!transition.ready)
        let partial = RectDTO(x: field.x, y: field.y, width: field.width, height: 35)
        let partialHeader = transition.update(desktop(), region: partial, settled: true)
        #expect(partialHeader)
        #expect(!transition.ready)
        let fullHeader = transition.update(desktop(), region: panel, settled: true, now: start + .seconds(29))
        #expect(fullHeader)
        #expect(transition.ready)
        let expired = !transition.update(desktop(), region: panel, settled: true, now: start + .seconds(30))
        #expect(expired)
        #expect(!transition.ready)
    }

    @Test func sameWindowUnrelatedPopupOrUserActivityCannotAuthorizeSessionInput() throws {
        let original = desktop(1, keys: 0)
        for changed in [desktop(1), desktop(pid: 3), desktop(hidden: true), desktop(hidden: nil),
                        desktop(session: 1), desktop(clicks: 1), desktop(keys: 2),
                        desktop(bounds: .init(x: 0, y: 0, width: 460, height: 340)),
                        desktop(bounds: .init(x: 0, y: 0, width: 880, height: 41))] {
            #expect(FilePickerSheet(parent: original, sheet: changed) == nil)
        }
        let valid = try sheet()
        for changed in [desktop(3), desktop(pid: 3), desktop(keys: 2), desktop(clicks: 1),
                        desktop(hidden: true), desktop(session: 1)] {
            #expect(!valid.isCurrent(changed))
        }
    }

    @Test func pathNeverIncludesControlKeysOrTheExistingSlash() throws {
        let target = try sheet()
        for invalid in ["", "/", "tmp/dir", "//host/file", "/a//b", "/a\tb", "/a\nb", "/\r", "/\0",
                        "/\u{1B}", "/\u{2028}", "/\u{F700}", "/" + String(repeating: "x", count: 128)] {
            #expect(throws: VisualComputerUseError.self) { try FilePickerPath(invalid, sheet: target) }
        }
        let path = "/tmp/中文 测试📦/open-computer-use-0.9.1.tgz"
        let entry = try FilePickerPath(path, sheet: target)
        let pair = try entry.events()
        for event in [pair.down, pair.up] {
            #expect(event.flags.isEmpty)
            #expect(event.getIntegerValueField(.keyboardEventKeycode) == 49)
            var units = [UniChar](repeating: 0, count: 128)
            var count = 0
            event.keyboardGetUnicodeString(maxStringLength: units.count, actualStringLength: &count, unicodeString: &units)
            #expect(String(decoding: units.prefix(count), as: UTF16.self) == String(path.dropFirst()))
        }
        var sends = 0
        for flags: CGEventFlags in [.maskCommand, .maskShift, .maskControl, .maskAlternate, .maskSecondaryFn] {
            #expect(throws: VisualComputerUseError.self) {
                try pair.dispatch(state: .init(hardware: [], session: flags)) { _, _ in sends += 1 }
            }
        }
        #expect(sends == 0)
    }

    @Test func onlyRecognizedSheetLabelsAreAccepted() {
        for label in ["前往", "前往：", "前往:", "Go to:", "Go to"] {
            #expect(FilePickerPath.isPickerLabel([label]))
        }
        for lines in [[], ["Go to:", "More"], ["Go to next:"], ["文件"], ["前往文件夹"]] {
            #expect(!FilePickerPath.isPickerLabel(lines))
        }
    }

    // Render the input line in memory. No system events or file panel are needed.
    private func header(slash: Bool, caret: Bool, extra: Bool, dark: Bool, suggested: Bool = false) throws -> CGImage {
        let ctx = try #require(CGContext(
            data: nil, width: 460, height: 100, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue
        ))
        ctx.setFillColor(gray: dark ? 0 : 1, alpha: 1)
        ctx.fill(CGRect(x: 0, y: 0, width: 460, height: 100))
        ctx.setFillColor(gray: dark ? 1 : 0, alpha: 1)
        if slash {
            ctx.setStrokeColor(gray: dark ? 1 : 0, alpha: 1)
            ctx.setLineWidth(1.5)
            ctx.move(to: CGPoint(x: 16, y: 74))
            ctx.addLine(to: CGPoint(x: 20, y: 89))
            ctx.strokePath()
        }
        if caret { ctx.fill(CGRect(x: 21, y: 73, width: 2, height: 17)) }
        if extra { ctx.fill(CGRect(x: 26, y: 75, width: 3, height: 10)) }
        if suggested { ctx.fill(CGRect(x: 12, y: 12, width: 400, height: 18)) }
        return try #require(ctx.makeImage())
    }

    @Test func blinkingCaretAloneAndPartiallyTypedPathsAreRejected() throws {
        let path = try FilePickerPath("/tmp/example", sheet: sheet())
        for dark in [false, true] {
            for caret in [false, true] {
                try path.verifyInitialField(header(slash: true, caret: caret, extra: false, dark: dark))
                for slash in [false, true] {
                    let invalid = try header(slash: slash, caret: caret, extra: slash, dark: dark)
                    #expect(throws: VisualComputerUseError.self) { try path.verifyInitialField(invalid) }
                }
            }
        }
    }

    @Test func labelMismatchOrChangedFieldDuringRecognitionCannotPost() async throws {
        let entry = try FilePickerPath("/tmp/file", sheet: sheet())
        let empty = try header(slash: true, caret: true, extra: false, dark: false)
        let filled = try header(slash: true, caret: true, extra: true, dark: false)
        for label in ["Search", "前往："] {
            var frames = 0
            var posts = 0
            await #expect(throws: VisualComputerUseError.self) {
                _ = try await entry.run(rawFrame: {
                    defer { frames += 1 }
                    return frames == 0 ? empty : filled
                }, read: { _, _ in [label] }, perform: { posts += 1 })
            }
            #expect(posts == 0)
            #expect(frames == (label == "Search" ? 1 : 2))
        }
    }

    @Test func pathConfirmationRequiresANewCandidateAndExactFreshField() async throws {
        let entry = try FilePickerPath("/tmp/test.txt", sheet: sheet())
        let start = try header(slash: true, caret: true, extra: false, dark: false)
        let cursor = try header(slash: true, caret: false, extra: false, dark: false)
        let changed = try header(slash: true, caret: true, extra: true, dark: false, suggested: true)
        let cases: [(String, Bool, Bool, VisualResponse.State)] = [
            ("/tmp/test.txt", true, false, .filePathVisible),
            ("/tmp/test.txt", true, true, .filePathUnconfirmed),
            ("test.txt", true, false, .filePathUnconfirmed),
            ("/tmp/Test.txt", true, false, .filePathUnconfirmed),
            ("/tmp/test.txt", false, false, .filePathUnconfirmed)
        ]
        for (line, refreshed, stale, expected) in cases {
            let fieldRead = OSAllocatedUnfairLock(initialState: false)
            var posts = 0, index = 0
            let (_, response) = try await entry.run(rawFrame: {
                defer { index += 1 }
                if index < 2 { return start }
                if !refreshed || index == 2 { return cursor }
                return stale && fieldRead.withLock({ $0 }) ? start : changed
            }, read: { image, _ in
                if image.width < 150 { return ["Go to:"] }
                fieldRead.withLock { $0 = true }
                return [line]
            }, perform: { posts += 1 })
            #expect(posts == 1)
            #expect(fieldRead.withLock { $0 } == refreshed)
            #expect(response.state == expected)
        }
    }

    @Test func delayedPathNeedsTwoConsecutiveMatchesAndOneWrite() async throws {
        let entry = try FilePickerPath("/tmp/example.txt", sheet: sheet())
        let start = try header(slash: true, caret: true, extra: false, dark: false)
        let changed = try header(slash: true, caret: false, extra: true, dark: false, suggested: true)
        let scans = OSAllocatedUnfairLock(initialState: 0)
        var posts = 0
        let (latest, response) = try await entry.run(rawFrame: { posts == 0 ? start : changed }, read: { image, _ in
            if image.width < 150 { return ["前往："] }
            return scans.withLock { index in
                index += 1
                return index == 2 || index >= 4 ? ["/tmp/example.txt"] : ["/tmp/ex"]
            }
        }, perform: { posts += 1 })
        #expect(latest === changed && response.state == .filePathVisible)
        #expect(posts == 1)
        #expect(scans.withLock { $0 } == 5)
    }

    @Test func noPathEntryWithoutAnExplicitFreshObservationAndSheet() async throws {
        let tool = try #require(MCPService.tools.first { $0.name == "enter_file_path" })
        let schema = try #require(tool.inputSchema.objectValue)
        #expect(schema["required"]?.arrayValue == [.string("path"), .string("observation_id")])
        #expect(schema["properties"]?.objectValue?.count == 2)
        let service = MCPService()
        for args: [String: Value] in [["path": "/tmp/private-name"],
                                      ["path": "/tmp/private-name", "observation_id": "old"]] {
            let response = await service.call(name: "enter_file_path", arguments: args)
            #expect(response.isError == true)
            let encoded = try JSONEncoder().encode(response)
            #expect(!String(decoding: encoded, as: UTF8.self).contains("private-name"))
        }
    }
}
