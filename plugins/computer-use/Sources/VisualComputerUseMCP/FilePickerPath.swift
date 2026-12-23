@preconcurrency import CoreGraphics
import Foundation

/// A single opportunity to enter a path after our own "/" opened a new sheet.
/// Never infer a keyboard destination from the host application's PID alone.
struct FilePickerSheet: Sendable {
    let target: ObservedDesktop
    let frame: RectDTO
    private let created: ContinuousClock.Instant

    init?(parent: ObservedDesktop, sheet: ObservedDesktop, now: ContinuousClock.Instant = .now) {
        guard let pid = parent.pid, pid > 0, sheet.pid == pid,
              let oldID = parent.window, oldID > 0, let newID = sheet.window, newID > 0, newID != oldID,
              parent.sharingDisabled == false, sheet.sharingDisabled == false,
              parent.displays == sheet.displays, parent.revision.session == sheet.revision.session,
              parent.revision.pointer == sheet.revision.pointer,
              sheet.revision.input &- parent.revision.input <= 1,
              let outer = parent.frame, let inner = sheet.frame,
              (380...560).contains(inner.width), (100...500).contains(inner.height),
              outer.width > inner.width, outer.height > inner.height,
              abs(outer.x + outer.width / 2 - inner.x - inner.width / 2) <= 3,
              ComputerController.contains(outer, inner) else { return nil }
        target = sheet
        frame = inner
        created = now
    }

    func isCurrent(_ desktop: ObservedDesktop?, now: ContinuousClock.Instant = .now) -> Bool {
        desktop == target && created.duration(to: now) < .seconds(30)
    }

    var header: RectDTO {
        .init(x: frame.x, y: frame.y, width: frame.width, height: 100)
    }

    // Hit test the actual text field immediately before sending session input.
    var fieldPoint: PointDTO { .init(x: frame.x + 32, y: frame.y + 17) }

    static var unavailable: VisualComputerUseError {
        .invalidArgument("Path not sent. Verify a newly opened Go to Folder sheet containing only / after key_press [\"/\"]. Use observe_screen or select the file visually.")
    }
}

/// A parent may settle before the system has even created its sheet. Keep
/// the opening observation through read-only checks, without replaying "/".
struct FilePickerTransition: Sendable {
    private let parent: ObservedDesktop
    private let started: ContinuousClock.Instant
    private(set) var sheet: FilePickerSheet?
    private(set) var ready = false

    init(parent: ObservedDesktop, now: ContinuousClock.Instant = .now) {
        self.parent = parent
        started = now
    }

    mutating func update(
        _ desktop: ObservedDesktop, region: RectDTO, settled: Bool, now: ContinuousClock.Instant = .now
    ) -> Bool {
        ready = false
        guard started.duration(to: now) < .seconds(30) else { return false }
        if sheet == nil {
            if parent.canContinueTyping(at: desktop, postedKeys: 1) { return true }
            sheet = FilePickerSheet(parent: parent, sheet: desktop, now: started)
        }
        guard let sheet, sheet.isCurrent(desktop, now: now) else { return false }
        ready = settled && ComputerController.contains(region, sheet.header)
        return true
    }
}

struct FilePickerPath: Sendable {
    let sheet: FilePickerSheet
    private let path: String

    init(_ path: String, sheet: FilePickerSheet) throws {
        guard path.hasPrefix("/"), !path.contains("//"), (2...128).contains(path.utf16.count),
              !path.unicodeScalars.contains(where: {
                  CharacterSet.controlCharacters.contains($0) || CharacterSet.newlines.contains($0)
                      || (0xF700...0xF8FF).contains($0.value)
              }) else {
            throw VisualComputerUseError.invalidArgument("Expected one absolute local path, 2–128 UTF-16 units, without control keys.")
        }
        self.path = path
        self.sheet = sheet
    }

    var options: ComputerController.ObservationOptions {
        .init(displayID: nil, region: sheet.header, maxImageWidth: 0,
              format: .png, jpegQuality: 1, waitForText: nil)
    }

    func events() throws -> Keyboard.EventPair {
        // The opening slash is already present. Send the suffix once, never Return.
        try Keyboard.filePickerEvents(suffix: Array(path.utf16.dropFirst()))
    }

    private func crop(_ image: CGImage, _ rect: CGRect) throws -> CGImage {
        let scale = CGAffineTransform(scaleX: Double(image.width) / sheet.header.width,
                                      y: Double(image.height) / sheet.header.height)
        guard let result = image.cropping(to: rect.applying(scale).integral) else {
            throw FilePickerSheet.unavailable
        }
        return result
    }

    static func isPickerLabel(_ lines: [String]) -> Bool {
        // Live Text sometimes drops the colon on small system labels.
        lines.count == 1 && ["Go to", "Go to:", "Go to：", "前往", "前往:", "前往："].contains(lines[0])
    }

    private var labelArea: CGRect { CGRect(x: 9, y: 38, width: 118, height: 29) }

    typealias ReadLines = @Sendable (CGImage, Bool) async throws -> [String]

    private func verifyLabel(_ frame: CGImage, read: ReadLines) async throws {
        let label = try crop(frame, labelArea)
        let lines = try await read(label, true)
        guard Self.isPickerLabel(lines) else {
            throw VisualComputerUseError.invalidArgument("Path not sent. Cannot verify the Go to Folder label. Select the file visually.")
        }
    }

    /// Match a lone slash at the field's left edge, ignoring its blinking caret.
    /// Use the fresh frame after label OCR, excluding the border and clear button.
    func verifyInitialField(_ image: CGImage) throws {
        let w = Int(sheet.frame.width) - 52
        let patch = try crop(image, CGRect(x: 10, y: 7, width: w, height: 22))
        guard let ctx = CGContext(data: nil, width: w, height: 22, bitsPerComponent: 8,
                                  bytesPerRow: w, space: CGColorSpaceCreateDeviceGray(),
                                  bitmapInfo: CGImageAlphaInfo.none.rawValue),
              let data = ctx.data else { throw FilePickerSheet.unavailable }
        ctx.draw(patch, in: CGRect(x: 0, y: 0, width: w, height: 22))
        let pixels = data.assumingMemoryBound(to: UInt8.self)
        var top = [Int](), bottom = [Int]()
        for y in 0..<22 {
            let background = Int(pixels[y * w + w - 2])
            for x in 0..<w where abs(Int(pixels[y * w + x]) - background) > 55 {
                guard (4...13).contains(x) else { throw FilePickerSheet.unavailable }
                if (4...8).contains(y) { top.append(x) }
                if (13...17).contains(y) { bottom.append(x) }
            }
        }
        guard top.count >= 3, bottom.count >= 3, let a = top.min(), let b = bottom.min(),
              a > b, b <= 8 else { throw FilePickerSheet.unavailable }
    }

    private func matchesField(_ frame: CGImage, read: ReadLines) async throws -> Bool {
        let text = try crop(frame, CGRect(x: 9, y: 3, width: sheet.frame.width - 51, height: 30))
        let chinese = path.unicodeScalars.contains { (0x3400...0x9fff).contains($0.value) }
        return try await read(text, chinese) == [path]
    }
}

extension FilePickerPath {
    private func suggestion(_ image: CGImage) throws -> ScreenSample {
        // Keep the blinking insertion caret out of the candidate-list check.
        let row = try crop(image, CGRect(x: 8, y: 65, width: sheet.frame.width - 16, height: 30))
        return try ScreenSample(row)
    }

    func run(
        isolation: isolated (any Actor)? = #isolation,
        rawFrame: () async throws -> CGImage,
        read: ReadLines = TextExpectation.readLines(in:chinese:),
        perform: () async throws -> Void
    ) async throws -> (CGImage, VisualResponse) {
        let first = try await rawFrame()
        try await verifyLabel(first, read: read)
        // Reacquire after OCR. Check the field and the suggestion just before dispatch.
        let before = try await rawFrame()
        try verifyInitialField(before)
        let original = try suggestion(before)
        let initialLabel = try ScreenSample(crop(first, labelArea))
        guard try !original.differs(from: suggestion(first)),
              try !initialLabel.differs(from: ScreenSample(crop(before, labelArea))) else {
            throw FilePickerSheet.unavailable
        }
        var monitor = ResponseMonitor(baseline: original, minimumMS: 200)
        try Task.checkCancellation()
        try await perform()
        let start = ContinuousClock.now
        try await Task.sleep(for: .milliseconds(monitor.firstDelayMS))
        while true {
            try Task.checkCancellation()
            let frame = try await rawFrame()
            let row = try suggestion(frame)
            let duration = start.duration(to: .now).components
            let ms = Int(duration.seconds * 1000 + duration.attoseconds / 1_000_000_000_000_000)
            if let response = monitor.observe(row, elapsedMS: ms) {
                var result = frame
                var state = VisualResponse.State.filePathUnconfirmed
                if response.state == .changedStable {
                    let matches = try? await matchesField(frame, read: read)
                    result = try await rawFrame()
                    if matches == true, try !ScreenSample(frame).differs(from: ScreenSample(result)) {
                        state = .filePathVisible
                    }
                }
                let finished = start.duration(to: .now).components
                let total = Int(finished.seconds * 1000 + finished.attoseconds / 1_000_000_000_000_000)
                let samples = response.samples + (response.state == .changedStable ? 1 : 0)
                return (result, VisualResponse(state: state, samples: samples, elapsedMS: total))
            }
            try await Task.sleep(for: .milliseconds(50))
        }
    }
}

extension ComputerController {
    func enterFilePath(_ path: FilePickerPath) async throws {
        try requireAccessibility()
        let events = try path.events()
        let current = try await currentDesktop(pointer: path.sheet.fieldPoint, navigation: true)
        guard path.sheet.isCurrent(current) else { throw FilePickerSheet.unavailable }
        try events.dispatch { down, up in
            try Task.checkCancellation()
            // One Unicode pair for the system sheet only. No fallback or replay.
            down.post(tap: .cgSessionEventTap)
            up.post(tap: .cgSessionEventTap)
        }
    }
}
