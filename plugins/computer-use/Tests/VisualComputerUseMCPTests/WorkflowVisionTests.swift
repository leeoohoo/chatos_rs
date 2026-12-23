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
