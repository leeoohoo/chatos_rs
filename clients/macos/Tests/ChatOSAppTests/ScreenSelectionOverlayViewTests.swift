import AppKit
import Testing
@testable import ChatOSApp

@MainActor
struct ScreenSelectionOverlayViewTests {
    @Test
    func sharedTitleBarDoesNotHideTheScreenCaptureWarning() {
        let left = CGRect(x: -1920, y: 30, width: 1920, height: 1050)
        let right = CGRect(x: 0, y: 0, width: 1920, height: 1080)
        func window(_ rect: CGRect, pid: Int = 9, shared: Bool = false,
                    layer: Int = 0, alpha: Double = 1) -> [String: Any] {
            [kCGWindowOwnerPID as String: pid, kCGWindowLayer as String: layer,
             kCGWindowAlpha as String: alpha, kCGWindowBounds as String: rect.dictionaryRepresentation,
             kCGWindowSharingState as String: shared ? 1 : 0]
        }
        let frames = ScreenSelectionOverlayController.nonSharedFrames(pid: 9, windows: [
            window(CGRect(x: -1920, y: 0, width: 1920, height: 32), shared: true),
            window(left), window(right, pid: 99), window(right, layer: 3),
            window(right, alpha: 0), window(.zero), window(right, shared: true)
        ])
        #expect(frames == [left])
        #expect(!frames.contains { $0.intersects(right) })
    }

    @Test
    func regionModeCompletesOnNormalMouseUp() throws {
        let view = ScreenSelectionOverlayView(isEnglish: false)
        var completionCount = 0
        view.onSelectionCompleted = { _, _ in completionCount += 1 }

        view.mouseUp(with: try mouseUp(clickCount: 1))

        #expect(completionCount == 1)
    }

    @Test
    func frozenCaptureCropUsesDisplayPointToPixelScale() throws {
        let image = try #require(Self.makeImage(width: 400, height: 200))

        let crop = try #require(ScreenSelectionOverlayController.crop(
            image,
            to: CGRect(x: 25, y: 10, width: 50, height: 40),
            displaySize: CGSize(width: 200, height: 100)
        ))

        #expect(crop.width == 100)
        #expect(crop.height == 80)
    }

    private func mouseUp(clickCount: Int) throws -> NSEvent {
        try #require(NSEvent.mouseEvent(
            with: .leftMouseUp,
            location: NSPoint(x: 20, y: 20),
            modifierFlags: [],
            timestamp: 0,
            windowNumber: 0,
            context: nil,
            eventNumber: 1,
            clickCount: clickCount,
            pressure: 0
        ))
    }

    private static func makeImage(width: Int, height: Int) -> CGImage? {
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let context = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        return context.makeImage()
    }
}
