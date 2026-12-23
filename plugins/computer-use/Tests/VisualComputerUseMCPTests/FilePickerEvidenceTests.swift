@preconcurrency import CoreGraphics
import CoreText
import Foundation
import Testing
@testable import VisualComputerUseMCP

private let requestedPath = "/private/tmp/cu.J8Vpt0/open-computer-use-0.9.3.tgz"
private let clippedField = String(requestedPath.dropFirst(4))
private let breadcrumb = "private › tmp › cu.J8Vpt0 › open-computer-use-0.9.3.tgz"

private func pickerHeader(field: String, row: String, blue: Bool = true, extra: String = "") throws -> CGImage {
    let ctx = try #require(CGContext(data: nil, width: 920, height: 690, bitsPerComponent: 8, bytesPerRow: 0,
                                     space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
    ctx.scaleBy(x: 2, y: 2)
    ctx.setFillColor(gray: 1, alpha: 1)
    ctx.fill(CGRect(x: 0, y: 0, width: 460, height: 345))
    ctx.translateBy(x: 0, y: 245)
    if blue {
        ctx.setFillColor(red: 0, green: 0.42, blue: 0.94, alpha: 1)
        ctx.fill(CGRect(x: 10, y: 10, width: 440, height: 22))
    }
    for (label, x, y, size) in [(field, 11, 76, 16), ("Go to:", 12, 44, 13), (row, 30, 16, 13), (extra, 30, -10, 13)] {
        let text = NSAttributedString(string: label, attributes: [
            NSAttributedString.Key(kCTFontAttributeName as String): CTFontCreateUIFontForLanguage(.system, CGFloat(size), nil)!,
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): CGColor(gray: blue && y == 16 ? 1 : 0, alpha: 1)
        ])
        ctx.textPosition = CGPoint(x: x, y: y)
        CTLineDraw(CTLineCreateWithAttributedString(text), ctx)
    }
    if field.isEmpty {
        ctx.setStrokeColor(gray: 0, alpha: 1)
        ctx.setLineWidth(1.5)
        ctx.move(to: CGPoint(x: 16, y: 74))
        ctx.addLine(to: CGPoint(x: 20, y: 89))
        ctx.strokePath()
    }
    return try #require(ctx.makeImage())
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["COMPUTER_USE_TEST_VISION"] == "1"))
func pickerNativeVision() async throws {
    let entry = try pickerEntry()
    let start = try pickerHeader(field: "", row: "", blue: false)
    for row in [breadcrumb, breadcrumb.replacingOccurrences(of: "›", with: ">")] {
        let image = try pickerHeader(field: clippedField, row: row)
        var posts = 0
        let (latest, response) = try await entry.run(rawFrame: { posts == 0 ? start : image }, perform: { posts += 1 })
        #expect(posts == 1 && latest === image && response.samples >= 2)
        #expect(response.state == .filePathBreadcrumb)
        print("Picker two-frame OCR time \(response.elapsedMS) ms")
    }
    for image in [try pickerHeader(field: clippedField, row: breadcrumb, blue: false),
                  try pickerHeader(field: clippedField, row: breadcrumb, extra: "Another file.txt"),
                  try pickerHeader(field: clippedField, row: breadcrumb.replacingOccurrences(of: "private", with: "other"))] {
        #expect(try await entry.evidence(in: image, read: TextExpectation.readLines(in:chinese:)) == nil)
    }
}

private func pickerEntry() throws -> FilePickerPath {
    let parent = workflowView([], id: 10)
    let child = workflowView([], id: 11, frame: .init(x: 410, y: 120, width: 460, height: 345), keys: 1)
    let sheet = try #require(FilePickerSheet(parent: parent.desktop, sheet: child.desktop))
    return try FilePickerPath(requestedPath, sheet: sheet, requireSelection: true)
}

@Test func pickerRejectsPartialOrAmbiguousEvidence() throws {
    let file = try FilePickerEvidence(requestedPath)
    #expect(file.receipt(field: requestedPath, row: file.filename, highlighted: true) == .filePathVisible)
    #expect(file.receipt(field: clippedField, row: breadcrumb, highlighted: true) == .filePathBreadcrumb)
    #expect(file.receipt(field: clippedField, row: breadcrumb, highlighted: false) == nil)
    for field in [file.filename, "cu.J8Vpt0/" + file.filename, clippedField.lowercased(), "…/" + clippedField] {
        #expect(file.receipt(field: field, row: breadcrumb, highlighted: true) == nil)
    }
    for text in [file.filename, "other › tmp › cu.J8Vpt0 › " + file.filename, breadcrumb.lowercased(),
                 "tmp > cu.J8Vpt0 > " + file.filename, breadcrumb + "…", "private > tmp › cu.J8Vpt0 › " + file.filename] {
        #expect(file.receipt(field: clippedField, row: text, highlighted: true) == nil)
    }
    for invalid in ["../file", "/x/../doc", "/tmp/\u{202e}doc", "/tmp//a", "/tmp/./doc", "/tmp/doc/"] {
        #expect(throws: VisualComputerUseError.self) { try FilePickerEvidence(invalid) }
    }
}

@Test func pickerCroppedReadsRequireFreshUnambiguousSelection() async throws {
    let picker = try pickerEntry()
    let row = try pickerHeader(field: clippedField, row: breadcrumb)
    let initial = try pickerHeader(field: "", row: "", blue: false)
    var writes = 0, grabs = 0
    let (_, response) = try await picker.run(rawFrame: {
        grabs += 1
        // The first matching candidate disappears while OCR runs.
        return writes == 0 || grabs == 4 ? initial : row
    }, read: { image, _ in
        if image.width < 300 { return ["Go to:"] }
        if image.height > 100 { return [] }
        return image.width == 818 ? [clippedField] : [breadcrumb]
    }, perform: { writes += 1 })
    #expect(writes == 1 && grabs >= 8 && response.state == .filePathBreadcrumb)
    let ambiguous = try await picker.evidence(in: row) { image, _ in
        if image.height > 100 { return ["Second choice"] }
        return image.width == 818 ? [clippedField] : [breadcrumb]
    }
    #expect(ambiguous == nil)
    let fragmented = try await picker.evidence(in: row) { image, _ in
        if image.height > 100 { return [] }
        return image.width == 818 ? [clippedField] : ["private ›", "tmp › cu.J8Vpt0 ›", "open-computer-use-0.9.3.tgz"]
    }
    #expect(fragmented == .filePathBreadcrumb)
}

private func panelImage(selected: Bool, duplicate: Bool = false) throws -> CGImage {
    let ctx = try #require(CGContext(data: nil, width: 1880, height: 852, bitsPerComponent: 8, bytesPerRow: 0,
                                     space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
    ctx.setFillColor(gray: 1, alpha: 1)
    ctx.fill(CGRect(x: 0, y: 0, width: 1880, height: 852))
    ctx.setFillColor(red: 0, green: 0.42, blue: 0.94, alpha: 1)
    if selected { ctx.fill(CGRect(x: 230, y: 480, width: 1610, height: 24)) }
    if duplicate { ctx.fill(CGRect(x: 230, y: 580, width: 1610, height: 24)) }
    let filename = "open-computer-use-0.9.3.tgz"
    for (label, x, y) in [(selected ? filename : "", 275, 487), ("取消", 1664, 28), ("打开", 1768, 28)] {
        let text = NSAttributedString(string: label, attributes: [
            NSAttributedString.Key(kCTFontAttributeName as String): CTFontCreateUIFontForLanguage(.system, 14, nil)!,
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): CGColor(gray: y == 487 ? 1 : 0, alpha: 1)
        ])
        ctx.textPosition = CGPoint(x: x, y: y)
        CTLineDraw(CTLineCreateWithAttributedString(text), ctx)
    }
    return try #require(ctx.makeImage())
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["COMPUTER_USE_TEST_VISION"] == "1"))
func pickerNativeVisionDetectsSelectedFileAndPanel() async throws {
    let frame = RectDTO(x: 10, y: 20, width: 1880, height: 852)
    let filename = try FilePickerEvidence(requestedPath).filename
    let lines = try await WorkflowLine.scan(panelImage(selected: true), window: frame)
    _ = try workflowView(lines, frame: frame).picker(filename)
    let twoRows = try await WorkflowLine.scan(panelImage(selected: true, duplicate: true), window: frame)
    #expect(throws: WorkflowError.self) { try workflowView(twoRows, frame: frame).picker(filename) }
}

/// Use generated frames with the real OCR, timing and receipt checks.
/// No capture, event posting or target application is involved.
private actor PixelPicker: WorkflowDesktop {
    private let frames: [CGImage]
    private var index = 0

    init() throws {
        frames = try [panelImage(selected: false), pickerHeader(field: "", row: "", blue: false),
                      pickerHeader(field: clippedField, row: breadcrumb), panelImage(selected: true)]
    }

    func delay(_ ms: Int) async throws { try await Task.sleep(for: .milliseconds(ms)) }

    func sample(recognize: Bool) async throws -> WorkflowView {
        let frame = frames[index]
        let panel = index == 0 || index == 3
        let rect = panel ? RectDTO(x: 10, y: 20, width: 1880, height: 852)
                         : RectDTO(x: 720, y: 100, width: 460, height: 345)
        let lines = recognize ? try await WorkflowLine.scan(frame, window: rect) : []
        return workflowView(lines, digest: try #require(FrameFingerprint.digest(frame)), id: panel ? 11 : 12,
                            frame: rect, keys: index == 0 ? 0 : index == 3 ? 2 : 1)
    }

    func send(_ action: WorkflowInput, on view: WorkflowView) async throws -> WorkflowView? {
        guard try await sample(recognize: false).sameFrame(view) else { throw WorkflowError.interrupted }
        switch (index, action) {
        case (0, .slash), (2, .acceptCandidate):
            index += 1
            return nil
        case (1, .path(let entry)):
            let (_, receipt) = try await entry.run(rawFrame: { self.frames[self.index] }, perform: { self.index += 1 })
            var next = try await sample(recognize: false)
            next.pathReceipt = receipt
            return next
        default: throw WorkflowError.invalid
        }
    }
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["COMPUTER_USE_TEST_VISION"] == "1"))
func pickerNativeVisionLocalSegment() async throws {
    let desktop = try PixelPicker()
    let before = try await desktop.sample(recognize: false)
    var runner = WorkflowRunner(io: desktop, initial: before.desktop, bundle: before.bundle)
    let picker = try await runner.start()
    let selected = try await runner.selectFile(FilePickerEvidence(requestedPath), in: picker)
    #expect(runner.posted == 3 && runner.pathProof == .filePathBreadcrumb)
    #expect(selected.desktop.sameDestination(as: before.desktop))
    print("Picker segment OCR time", runner.started.duration(to: .now))
}

@Test func changedFieldNeedsSamePathAndUnchangedCandidateBeforeReturn() async throws {
    let picker = try pickerEntry()
    let proof = VisualResponse(state: .filePathBreadcrumb, samples: 2, elapsedMS: 250)
    let original = try pickerHeader(field: clippedField, row: breadcrumb)
    let digest = try #require(FrameFingerprint.digest(original))
    let body = try #require(picker.bodySample(original))
    let blink = try pickerHeader(field: clippedField + "|", row: breadcrumb)
    #expect(FrameFingerprint.digest(blink) != digest)
    let same: FilePickerPath.ReadLines = { image, _ in
        if image.height > 100 { return [] }
        return image.width == 818 ? [clippedField] : [breadcrumb]
    }
    var reads = 0
    try await picker.verifyCandidate(proof, digest: digest, body: body, read: same) {
        reads += 1
        return blink
    }
    #expect(reads == 2)
    let changed = try pickerHeader(field: clippedField, row: breadcrumb, extra: "Second choice")
    await #expect(throws: WorkflowError.self) {
        try await picker.verifyCandidate(proof, digest: digest, body: body, read: same) { changed }
    }
    await #expect(throws: WorkflowError.self) {
        try await picker.verifyCandidate(proof, digest: digest, body: body, read: { _, _ in ["other.txt"] }) { blink }
    }
    await #expect(throws: WorkflowError.self) {
        var index = 0
        try await picker.verifyCandidate(proof, digest: digest, body: body, read: same) {
            index += 1
            return index == 1 ? blink : changed
        }
    }
}

@Test func filenameAfterDocumentIconNeedsTwoAlignedLiteralReads() {
    let icon = WorkflowLine(text: "= PickMe.txt", rect: CGRect(x: 216, y: 102, width: 86, height: 12), confidence: 0.3)
    let exact = WorkflowLine(text: "PickMe.txt", rect: CGRect(x: 232, y: 102, width: 70, height: 14))
    func match(_ mixed: [WorkflowLine], _ english: [WorkflowLine]) -> WorkflowLine? {
        WorkflowLine.matchingFilename(after: icon, mixed: mixed, latin: english)
    }
    #expect(match([exact], [exact]) == exact)
    #expect(match([exact], []) == nil)
    #expect(match([exact, exact], [exact]) == nil)
    let other = WorkflowLine(text: "Pickme.txt", rect: exact.rect)
    #expect(match([other], [exact]) == nil)
    #expect(match([other], [other]) == nil)
    let moved = WorkflowLine(text: exact.text, rect: exact.rect.offsetBy(dx: 0, dy: 20))
    #expect(match([moved], [moved]) == nil)
    #expect(match([exact], [WorkflowLine(text: exact.text, rect: exact.rect, confidence: 0.5)]) == nil)
}
