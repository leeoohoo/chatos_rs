@preconcurrency import CoreGraphics
import Foundation
import os

/// Scoped to a single call. Borrow the actual frames already required by the
/// input guard and receipt monitor. No extra screen capture or global listener.
/// Use a separate bounded OCR lane so learning can't occupy the input verifier.
final class LearningCapture: Sendable {
    typealias Scan = Task<WorkflowView?, Never>
    private static let worker = RecognitionWorker()
    private let source = OSAllocatedUnfairLock<Scan?>(initialState: nil)
    private let outcome = OSAllocatedUnfairLock<Scan?>(initialState: nil)
    let desktop: ObservedDesktop
    let movement: UInt32
    let lookingForGoal: Bool

    static var mouse: UInt32 { CGEventSource.counterForEventType(.hidSystemState, eventType: .mouseMoved) }

    init(_ desktop: ObservedDesktop, goal: Bool) {
        self.desktop = desktop
        movement = Self.mouse
        lookingForGoal = goal
    }

    func before(_ image: CGImage, region: RectDTO, revision: DesktopRevision) {
        guard desktop.revision == revision, movement == Self.mouse else { return }
        let task = scan(image, region, desktop, following: nil)
        source.withLock { $0 = task }
    }

    func after(_ image: CGImage, region: RectDTO, desktop: ObservedDesktop, response: VisualResponse?) {
        guard movement == Self.mouse, lookingForGoal || response?.state == .textVisible else { return }
        let task = scan(image, region, desktop, following: source.withLock { $0 })
        outcome.withLock { $0 = task }
    }

    func read(final: Bool) async -> WorkflowView? {
        let scan = (final ? outcome : source).withLock { $0 }
        return await scan?.value
    }

    func cancel() {
        source.withLock { $0?.cancel() }
        outcome.withLock { $0?.cancel() }
    }

    private func scan(_ image: CGImage, _ region: RectDTO, _ desktop: ObservedDesktop, following: Scan?) -> Scan? {
        guard let window = desktop.frame, let bundle = desktop.bundle, desktop.sharingDisabled == false,
              ComputerController.contains(region, window), window.width >= 320, window.height >= 90 else { return nil }
        let x = Double(image.width) / region.width, y = Double(image.height) / region.height
        let box = CGRect(x: (window.x - region.x) * x, y: (window.y - region.y) * y,
                         width: window.width * x, height: window.height * y).integral
        guard box.width * box.height <= 4_194_304, let patch = image.cropping(to: box) else { return nil }
        return Task.detached(priority: .utility) { [movement] in
            _ = await following?.value
            guard !Task.isCancelled, let lines = try? await WorkflowLine.scan(
                patch, window: window, worker: Self.worker
            ), !lines.isEmpty, let hash = FrameFingerprint.digest(patch) else { return nil }
            return WorkflowView(desktop: desktop, bundle: bundle, window: window, digest: hash, lines: lines, movement: movement)
        }
    }
}
