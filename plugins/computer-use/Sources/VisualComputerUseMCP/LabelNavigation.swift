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
    private let windowFrame: RectDTO
    private let width: Int
    private let height: Int
    private let crop: CGRect
    private var marker: CGRect
    private var fingerprint: Int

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
        windowFrame = window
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
        guard let patch = frame.cropping(to: crop), let value = FrameFingerprint.digest(patch) else { return nil }
        fingerprint = value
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
              let patch = frame.cropping(to: crop), FrameFingerprint.digest(patch) == fingerprint else {
            throw Self.unavailable
        }
        return patch
    }

    // Only the bounded local runner can advance the reference, after verifying
    // an intermediate result. The original window, crop and expiry never change.
    func visibleWindow(in frame: CGImage) throws -> CGImage {
        guard frame.width == width, frame.height == height,
              let patch = frame.cropping(to: crop) else { throw Self.unavailable }
        return patch
    }

    func advancing(to frame: CGImage, cursor: PointDTO) throws -> Self {
        let patch = try visibleWindow(in: frame)
        guard let hash = FrameFingerprint.digest(patch) else { throw Self.unavailable }
        var updated = self
        updated.fingerprint = hash
        updated.marker.origin = CGPoint(
            x: (cursor.x - region.x) * Double(width) / region.width - marker.width / 2,
            y: (cursor.y - region.y) * Double(height) / region.height - marker.height / 2
        )
        return updated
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
        let point = PointDTO(x: region.x + pixels.midX * region.width / Double(width),
                             y: region.y + pixels.midY * region.height / Double(height))
        // Restrict shortcuts to a sidebar or top navigation area. A matching
        // word in the document body is not a safe substitute for a tab.
        guard ComputerController.contains(windowFrame, point),
              point.x - windowFrame.x <= min(320, windowFrame.width * 0.35) ||
              point.y - windowFrame.y <= min(200, windowFrame.height * 0.30) else {
            throw Self.unavailable
        }
        return point
    }

    static func recognize(
        _ label: String, in patch: CGImage, excluding next: String? = nil, uniqueLineVerified: Bool = false
    ) async throws -> [Match] {
        guard labels.contains(label) else { throw unavailable }
        return try await RecognitionWorker.shared.read {
            let original = try scan(label, in: patch, excluding: next)
            guard original.count == 1, let match = original.first, match.confidence < 0.90 else { return original }
            let height = match.box.height * Double(patch.height)
            // Some large two-character Chinese labels read poorly at native
            // scale. A weak location can only be used to verify agreement of
            // two strong independent scale checks on an already verified line.
            if match.confidence < 0.5 {
                guard uniqueLineVerified, match.confidence >= 0.3, height >= 28, label.count == 2,
                      label.unicodeScalars.allSatisfy({ (0x3400...0x9fff).contains($0.value) }) else { return [] }
                let first = try scaledScan(label, in: patch, excluding: next, scale: 0.5)
                guard let confirmed = corroborate(match, with: first).first else { return [] }
                let second = try scaledScan(label, in: patch, excluding: next, scale: 0.8)
                return corroborate(confirmed, with: second)
            }
            let scale = height >= 28 ? 0.5 : (height >= 20 ? 0.66 : 1.5)
            return corroborate(match, with: try scaledScan(label, in: patch, excluding: next, scale: scale))
        }
    }

    private static func scaledScan(_ label: String, in patch: CGImage, excluding next: String?, scale: Double) throws -> [Match] {
        try Task.checkCancellation()
        let w = Int(Double(patch.width) * scale), h = Int(Double(patch.height) * scale)
        guard w * h <= 4_194_304, let context = CGContext(
            data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ) else { return [] }
        context.interpolationQuality = .high
        context.draw(patch, in: CGRect(x: 0, y: 0, width: w, height: h))
        guard let image = context.makeImage() else { return [] }
        return try scan(label, in: image, excluding: next)
    }

    static func corroborate(_ first: Match, with others: [Match]) -> [Match] {
        guard others.count == 1, let second = others.first, second.confidence >= 0.90 else { return [] }
        let overlap = first.box.intersection(second.box)
        guard !overlap.isNull, overlap.width >= max(first.box.width, second.box.width) * 0.75,
              overlap.height >= max(first.box.height, second.box.height) * 0.75 else { return [] }
        return [Match(box: overlap, confidence: second.confidence)]
    }

    private static func scan(_ label: String, in patch: CGImage, excluding next: String?) throws -> [Match] {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.recognitionLanguages = label.utf8.allSatisfy { $0 < 128 } ? ["en-US"] : ["zh-Hans", "en-US"]
        request.usesLanguageCorrection = false
        try VNImageRequestHandler(cgImage: patch).perform([request])
        if let next, request.results?.contains(where: {
            $0.topCandidates(2).contains { $0.string.localizedCaseInsensitiveContains(next) }
        }) == true { return [] }
        return (request.results ?? []).compactMap { observation -> Match? in
            guard let candidate = observation.topCandidates(1).first,
                  candidate.string.trimmingCharacters(in: .whitespacesAndNewlines) == label else { return nil }
            return Match(box: observation.boundingBox, confidence: candidate.confidence)
        }
    }
}
