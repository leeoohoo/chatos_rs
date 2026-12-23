@preconcurrency import CoreGraphics
import CoreText
import Foundation
import Testing
@testable import VisualComputerUseMCP

/// Exercise the actual local recognition stack with generated pixels. No display capture.
private func renderWorkflow(_ lines: [(String, Int, Int)]) throws -> CGImage {
    let ctx = try #require(CGContext(data: nil, width: 2048, height: 1600, bitsPerComponent: 8, bytesPerRow: 0,
                                     space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
    ctx.setFillColor(gray: 1, alpha: 1)
    ctx.fill(CGRect(x: 0, y: 0, width: 2048, height: 1600))
    ctx.scaleBy(x: 1.6, y: 1.6)
    for (label, x, y) in lines {
        let text = NSAttributedString(string: label, attributes: [
            NSAttributedString.Key(kCTFontAttributeName as String): CTFontCreateWithName("PingFangSC-Regular" as CFString, 19, nil),
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): CGColor(gray: 0, alpha: 1)
        ])
        ctx.textPosition = CGPoint(x: x, y: 1000-y)
        CTLineDraw(CTLineCreateWithAttributedString(text), ctx)
    }
    return try #require(ctx.makeImage())
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["COMPUTER_USE_TEST_VISION"] == "1"))
func workflowNativeVisionFindsNoteAndForm() async throws {
    let note = try WorkflowNote(["vault": "Library", "folder": "Books", "note": "Projects", "section": "Overview"])
    let sample = try renderWorkflow([("Library", 75, 964), ("Books", 68, 170), ("Projects", 93, 210),
                                     ("Projects", 550, 250), ("Overview", 543, 340)])
    let started = ContinuousClock.now
    let lines = try await WorkflowLine.scan(sample, window: workflowWindow)
    let view = workflowView(lines, bundle: "md.obsidian")
    try view.noteReceipt(note, section: true)
    let build = try WorkflowBuild(sampleBuild())
    let form = try renderWorkflow([("admin.jgoool.com/plugins/catalog", 180, 64), ("test-account", 995, 140),
        ("上传标准 npm .tgz 包", 278, 191), ("所属市场", 244, 252), ("project-market", 267, 306),
        ("npm Package (.tgz)", 255, 380), ("点击或拖入 npm pack 生成的 .tgz 文件", 455, 484),
        ("Plugin Manifest（可选）", 255, 621), ("校验并预览", 917, 840)])
    let read = try await WorkflowLine.scan(form, window: workflowWindow)
    let screen = workflowView(read)
    _ = try screen.form(build, selected: false)
    print("Note + form OCR time", started.duration(to: .now))
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["COMPUTER_USE_TEST_VISION"] == "1"))
func workflowNativeVisionLearnsUnregisteredTask() async throws {
    let start = ContinuousClock.now
    func read(_ data: [(String, Int, Int)], _ index: Int) async throws -> WorkflowView {
        let lines = try await WorkflowLine.scan(renderWorkflow(data), window: workflowWindow)
        return workflowView(lines, digest: index + 1, clicks: UInt64(index), bundle: "example.reader")
    }
    let entry = ("Research Library", 85, 60)
    let old = try await read([entry, ("Boston", 290, 180)], 0)
    let after = try await read([entry, ("Boston weather", 210, 290)], 1)
    let context = try old.unique([entry.0]).text
    var trace = try TaskTrace(context: context, entry: old)
    let target = try old.hit(old.unique(["Boston"]))
    trace.samples.append(try TaskSample(.click, args: [:], view: old, cursor: target))
    trace.last = after.desktop
    let template = try trace.compile(id: "weather", final: after, terminal: "Boston weather",
                                     variables: nil, reversible: [1])
    let fresh = try await read([entry, ("Denver", 820, 330)], 0)
    let receipt = try await read([entry, ("Denver weather", 620, 460)], 1)
    let rule = try #require(template.rules.first)
    let values = try TaskValues(["item_1": "Denver"])
    let label = try #require(try rule.resolve(in: fresh, values: values))
    #expect(rule.mode == .navigate && label.rect.midX > 800)
    #expect(try rule.receipt.unique(in: receipt, values).text == "Denver weather")
    #expect(!rule.receipt.present(in: after, values))
    print("New task four-frame OCR time", start.duration(to: .now))
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["COMPUTER_USE_TEST_VISION"] == "1"))
func workflowNativeVisionAutomaticCaptureUsesOriginalPixels() async throws {
    let started = ContinuousClock.now
    let before = workflowView([], bundle: "org.example.atlas")
    let after = workflowView([], digest: 2, clicks: 1, bundle: before.bundle)
    let header = ("Research Library", 85, 60)
    let input = try renderWorkflow([header, ("Projects", 140, 230)])
    let output = try renderWorkflow([header, ("Survey details", 220, 350)])
    let capture = LearningCapture(before.desktop, goal: false)
    capture.before(input, region: workflowWindow, revision: before.desktop.revision)
    capture.after(output, region: workflowWindow, desktop: after.desktop,
                  response: .init(state: .textVisible, samples: 3, elapsedMS: 380))
    let entry = try #require(await capture.read(final: false))
    let final = try #require(await capture.read(final: true))
    let label = try entry.unique(["Projects"])
    let sample = try TaskSample(.click, args: ["wait_for_text": "Survey details"], view: entry, cursor: entry.hit(label))
    var trace = try AutomaticTrace(entry: entry, context: AutomaticTrace.heading(sample))
    try trace.append(sample, after: after.desktop, visual: nil)
    let learned = try trace.compile("Survey details", final: final)
    #expect(learned.rules.first?.mode == .navigate)
    #expect(learned.rules.first?.navigationAreaOnly == true)
    let crop = LearningCapture(before.desktop, goal: false)
    crop.before(input, region: .init(x: 80, y: 80, width: 500, height: 500), revision: before.desktop.revision)
    #expect(await crop.read(final: false) == nil)
    print("Automatic preflight + receipt OCR time", started.duration(to: .now))
}
