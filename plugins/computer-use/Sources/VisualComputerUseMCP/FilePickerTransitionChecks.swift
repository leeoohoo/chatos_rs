@preconcurrency import CoreGraphics
import Foundation

extension WorkflowRunner {
    // AppKit animates the Go to Folder sheet and adjusts its height for
    // recent locations. Poll only the window metadata until it holds still.
    func waitForSheet(over parent: ObservedDesktop) async throws -> ObservedDesktop? {
        guard let gateway = io as? any WorkflowGateway else { return nil }
        try await io.delay(260)
        var candidate: ObservedDesktop?
        var stable = 0
        for _ in 0..<15 {
            try await io.delay(65)
            let current = try await gateway.workflowTarget()
            if candidate == nil, parent.canContinueTyping(at: current, postedKeys: 1) { continue }
            guard current.revision.session == parent.revision.session, current.revision.pointer == parent.revision.pointer,
                  current.revision.input &- parent.revision.input <= 1 else {
                throw WorkflowError("Additional activity while opening Go to Folder.")
            }
            guard FilePickerSheet(parent: parent, sheet: current) != nil else {
                throw WorkflowError("Go to Folder is not a centered sheet inside the Open panel.")
            }
            // WindowServer may announce the sheet before it counts the
            // slash. Do not bind it to a pre-event desktop revision.
            guard current.revision.input &- parent.revision.input == 1 else { continue }
            if let candidate, candidate.window != current.window {
                throw WorkflowError("Go to Folder window identity changed while settling.")
            }
            stable = candidate == current ? stable + 1 : 0
            if stable >= 2 { return current }
            candidate = current
        }
        throw WorkflowError("Go to Folder window did not settle.")
    }
}

extension FilePickerPath {
    // Compare the highlighted row and the remaining suggestion area.
    // The editable line, system label and panel border can animate.
    // Verify the field and full list again by OCR on any pixel change.
    func bodySample(_ frame: CGImage) -> ScreenSample? {
        let body = CGRect(x: 8, y: 65, width: sheet.frame.width - 16, height: sheet.frame.height - 77)
        guard let pixels = try? crop(frame, body) else { return nil }
        return try? ScreenSample(pixels, maxSide: 512)
    }

    // On a caret change re-prove the same file, then demand identical
    // post-OCR pixels. No input or substitution of a different row.
    func verifyCandidate(_ proof: VisualResponse, digest: Int, body: ScreenSample?,
                         isolation: isolated (any Actor)? = #isolation,
                         read: ReadLines = TextExpectation.readLines(in:chinese:),
                         rawFrame: () async throws -> CGImage) async throws {
        guard requireSelection, proof.samples >= 2,
              proof.state == .filePathBreadcrumb || proof.state == .filePathVisible else { throw WorkflowError.evidence }
        var frame = try await rawFrame()
        for _ in 0..<3 {
            if FrameFingerprint.digest(frame) == digest { return }
            guard let body, let current = bodySample(frame), !body.differs(from: current, minimumPixels: 1) else {
                throw WorkflowError("Go to Folder suggestion pixels changed. Return not sent.")
            }
            guard try await evidence(in: frame, read: read) == proof.state else {
                throw WorkflowError("Go to Folder no longer shows the same path and unique suggestion. Return not sent.")
            }
            let next = try await rawFrame()
            if FrameFingerprint.samePixels(frame, next) { return }
            frame = next
        }
        throw WorkflowError("Go to Folder changed during verification. Return not sent.")
    }
}
