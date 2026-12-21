import AppKit
import Vision

struct ScreenshotRecognition: Sendable {
    let text: String
    let masks: [CGRect]

    static func needsMask(_ text: String) -> Bool {
        text.range(
            of: #"(?i)(?:[\w.+-]+@[\w.-]+\.\w+|(?:\d[\s-]*){10,}|(?:密码|验证码|password|passcode|token|api[_ -]?key)\s*[:：=]?\s*\S+)"#,
            options: .regularExpression
        ) != nil
    }

    static func read(_ image: CGImage) throws -> Self {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.recognitionLanguages = ["zh-Hans", "en-US"]
        try VNImageRequestHandler(cgImage: image).perform([request])
        var lines: [String] = []
        var masks: [CGRect] = []
        for observation in request.results ?? [] {
            guard let line = observation.topCandidates(1).first?.string else { continue }
            lines.append(line)
            if needsMask(line) {
                let box = VNImageRectForNormalizedRect(observation.boundingBox, image.width, image.height)
                masks.append(box.insetBy(dx: -4, dy: -4).integral)
            }
        }
        return Self(text: lines.joined(separator: "\n"), masks: masks)
    }
}

@MainActor
final class ScreenshotPin: NSPanel, NSWindowDelegate {
    private static var pins: [ScreenshotPin] = []

    static func show(_ image: CGImage, at rect: CGRect) {
        let panel = ScreenshotPin(contentRect: rect, styleMask: [.titled, .closable, .resizable, .nonactivatingPanel],
                                  backing: .buffered, defer: false)
        panel.isReleasedWhenClosed = false
        panel.delegate = panel
        panel.title = "ChatOS"
        panel.level = .floating
        panel.hidesOnDeactivate = false
        panel.isMovableByWindowBackground = true
        panel.contentAspectRatio = rect.size
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        let view = NSImageView(image: NSImage(cgImage: image, size: rect.size))
        view.imageScaling = .scaleProportionallyUpOrDown
        panel.contentView = view
        pins.append(panel)
        panel.orderFrontRegardless()
    }

    func windowWillClose(_ notification: Notification) {
        Self.pins.removeAll { $0 === self }
    }
}
