@preconcurrency import CoreGraphics
import Foundation
import Vision

/// One short-lived, process-local fingerprint of the visible foreground window.
/// No screenshot or recognized text survives a call. OCR runs only on explicit request.
struct LabelNavigation: Sendable {
    static let labels = [
        "首页", "概览", "仪表盘", "项目", "文件", "文件夹", "最近使用", "收藏", "历史记录", "设置", "帮助",
        "插件", "插件目录", "插件管理", "插件市场", "版本管理", "版本列表", "详情", "文档", "笔记",
        "Home", "Overview", "Dashboard", "Projects", "Files", "Folders", "Recents", "Favorites",
        "History", "Settings", "Help", "Plugins", "Plugin Catalog", "Marketplace", "Versions",
        "Details", "Documentation", "Notes"
    ]

    struct Match: Sendable {
        let box: CGRect // Vision normalized bottom-left coordinates in the visible window
        let confidence: Float
    }

    private let id: String
    private let created: ContinuousClock.Instant
    private let display: DisplayDTO
    private let region: RectDTO
    private let width: Int
    private let height: Int
    private let crop: CGRect
    private let marker: CGRect
    private let fingerprint: Int

    static var unavailable: VisualComputerUseError {
        .invalidArgument("Navigation label unavailable, ambiguous or changed. No click sent. Call observe_screen, then verify with move_mouse.")
    }

    init?(
        metadata: ObservationDTO, frame: CGImage, now: ContinuousClock.Instant = .now
    ) {
        let app = metadata.activeApplication
        guard app.windowSharingDisabled == false, let window = app.windowFrame,
              let pid = app.processIdentifier, pid > 0, let windowID = app.windowID, windowID > 0,
              let cursor = metadata.cursorScreenshotPixel,
              [.none, .changedStable, .observedStable].contains(metadata.visualResponse?.state),
              frame.width == metadata.screenshotPixelWidth, frame.height == metadata.screenshotPixelHeight,
              frame.width <= 4096, frame.height <= 4096, frame.width * frame.height <= 4_194_304 else { return nil }

        id = metadata.observationID
        created = now
        display = metadata.selectedDisplay
        region = metadata.captureRegionGlobal
        width = frame.width
        height = frame.height
        let sx = Double(width) / region.width
        let sy = Double(height) / region.height
        let visible = CGRect(x: (window.x - region.x) * sx, y: (window.y - region.y) * sy,
                             width: window.width * sx, height: window.height * sy)
            .intersection(CGRect(x: 0, y: 0, width: width, height: height))
        guard !visible.isNull, visible.width >= 80, visible.height >= 40 else { return nil }
        crop = visible.integral
        let radius = max(24, Double(min(width, height)) * 0.035)
        marker = CGRect(x: cursor.x - radius, y: cursor.y - radius, width: 2 * radius, height: 2 * radius)
        guard let patch = frame.cropping(to: crop), let value = Self.digest(patch) else { return nil }
        fingerprint = value
    }

    // Normalize snapshot and stream formats. Skip row padding and do not hash
    // any pixels outside the foreground window's visible capture rectangle.
    private static func digest(_ patch: CGImage) -> Int? {
        let w = patch.width, h = patch.height
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8,
                                  bytesPerRow: w * 4, space: space,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
              let data = ctx.data else { return nil }
        ctx.draw(patch, in: CGRect(x: 0, y: 0, width: w, height: h))
        var hash = Hasher()
        hash.combine(bytes: UnsafeRawBufferPointer(start: data, count: w * h * 4))
        return hash.finalize()
    }

    func options(
        for request: ComputerController.ObservationOptions, observationID: String,
        now: ContinuousClock.Instant = .now
    ) throws -> ComputerController.ObservationOptions {
        guard observationID == id, created.duration(to: now) < .seconds(45),
              request.waitForText == nil, request.displayID == nil || request.displayID == display.id,
              request.region == nil || request.region == region else { throw Self.unavailable }
        return .init(displayID: display.id, region: region, maxImageWidth: width,
                     format: request.format, jpegQuality: request.jpegQuality, waitForText: nil)
    }

    func verifiedWindow(
        in frame: CGImage, display current: DisplayDTO, now: ContinuousClock.Instant = .now
    ) throws -> CGImage {
        guard created.duration(to: now) < .seconds(45), current == display,
              frame.width == width, frame.height == height,
              let patch = frame.cropping(to: crop), Self.digest(patch) == fingerprint else {
            throw Self.unavailable
        }
        return patch
    }

    func point(for matches: [Match]) throws -> PointDTO {
        guard matches.count == 1, let match = matches.first, match.confidence >= 0.90 else {
            throw Self.unavailable
        }
        let box = match.box
        let pixels = CGRect(x: crop.minX + box.minX * crop.width, y: crop.minY + (1 - box.maxY) * crop.height,
                            width: box.width * crop.width, height: box.height * crop.height)
        guard pixels.width >= 10, pixels.height >= 9, crop.insetBy(dx: 4, dy: 4).contains(pixels),
              !pixels.intersects(marker) else { throw Self.unavailable }
        return PointDTO(x: region.x + pixels.midX * region.width / Double(width),
                        y: region.y + pixels.midY * region.height / Double(height))
    }

    static func recognize(_ label: String, in patch: CGImage) async throws -> [Match] {
        guard labels.contains(label) else { throw unavailable }
        return try await RecognitionWorker.shared.read {
            let request = VNRecognizeTextRequest()
            request.recognitionLevel = .accurate
            request.recognitionLanguages = label.utf8.allSatisfy { $0 < 128 } ? ["en-US"] : ["zh-Hans", "en-US"]
            request.usesLanguageCorrection = false
            try VNImageRequestHandler(cgImage: patch).perform([request])
            return (request.results ?? []).compactMap { observation -> Match? in
                guard let candidate = observation.topCandidates(1).first,
                      candidate.string.trimmingCharacters(in: .whitespacesAndNewlines) == label else { return nil }
                return Match(box: observation.boundingBox, confidence: candidate.confidence)
            }
        }
    }
}
