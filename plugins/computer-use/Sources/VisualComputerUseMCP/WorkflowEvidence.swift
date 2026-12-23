@preconcurrency import CoreGraphics
import Foundation
import Vision

// Positions are in local window points. Nothing in this file is Codable.
struct WorkflowLine: Sendable, Equatable {
    let text: String
    let rect: CGRect
    var confidence: Float = 1
    var selected = false
    var corroborated = false

    // Only known UI captions may normalize OCR spacing and full-width
    // parentheses. Never normalize paths, accounts, versions, URLs or hashes.
    private static let captions = [
        "上传标准 npm .tgz 包", "npm Package (.tgz)", "点击或拖入 npm pack 生成的 .tgz 文件",
        "Plugin Manifest（可选）", "校验并预览", "所属市场", "发布预览", "上传并发布 Plugin",
        "确认发布", "插件目录", "插件发布", "插件内部名称", "版本", "npm 包名", "权限声明",
        "发布者 ID", "发布通道", "打开", "取消", "前往", "前往:", "有效", "已撤销",
        "将复用当前市场中已审核的发布者", "这是已有 Plugin 的新 Release。可见性、精选状态和已审核许可将沿用目录当前设置，不会被发布表单重置。"
    ]
    private static let byCaption = Dictionary(uniqueKeysWithValues: captions.map { (key($0), $0) })
    private static func key(_ label: String) -> String {
        label.replacingOccurrences(of: " ", with: "").replacingOccurrences(of: "（", with: "(")
            .replacingOccurrences(of: "）", with: ")")
    }

    static func scan(_ frame: CGImage, window: RectDTO, worker: RecognitionWorker = .shared,
                     chrome: Bool = false) async throws -> [Self] {
        var located = try await locate(frame, window: window, languages: ["zh-Hans", "en-US"], worker: worker)
        if chrome, worker === RecognitionWorker.shared,
           let release = try await releaseFormLines(frame, window: window, initial: located) {
            return release
        }
        if worker === RecognitionWorker.shared, window.width >= 500, window.height >= 280, located.contains(where: {
            ["Open", "Cancel", "打开", "取消"].contains($0.text) &&
                $0.rect.minX > window.width * 0.5 && $0.rect.midY > window.height - 85
        }) {
            located = try await panelLines(frame, window: window, initial: located)
        }
        guard located.contains(where: { $0.confidence < 0.9 }) else { return located }
        let chinese = located.contains { $0.text.unicodeScalars.contains { (0x3400...0x9fff).contains($0.value) } }
        if !chinese {
            // The Chinese model can misread case in Latin words. A strong
            // independent English location must agree on the same box.
            let english = try await locate(frame, window: window, languages: ["en-US"], worker: worker)
            for i in located.indices where located[i].confidence < 0.9 {
                let weak = located[i]
                let matches = english.filter { strong in
                    let overlap = weak.rect.intersection(strong.rect)
                    return strong.confidence >= 0.9 && weak.text.lowercased() == strong.text.lowercased() &&
                        overlap.width >= weak.rect.width * 0.8 && overlap.height >= weak.rect.height * 0.8
                }
                if matches.count == 1 {
                    located[i] = matches[0]
                    located[i].selected = weak.selected && matches[0].text == weak.text
                }
            }
            return located
        }
        // Passive learning must not occupy the interactive receipt verifier.
        guard worker === RecognitionWorker.shared else { return located }
        let transcript = try await TextExpectation.readLines(in: frame, chinese: true)
        for i in located.indices where located[i].confidence < 0.9 {
            let value = located[i].text
            guard captions.contains(value), located.filter({ $0.text == value }).count == 1,
                  transcript.filter({ key($0) == key(value) }).count == 1 else { continue }
            located[i].corroborated = true
        }
        return located
    }

    static func locate(_ frame: CGImage, window: RectDTO, languages: [String],
                       worker: RecognitionWorker = .shared) async throws -> [Self] {
        try await worker.read(timeoutMS: 2800) {
            let request = VNRecognizeTextRequest()
            request.recognitionLevel = .accurate
            request.recognitionLanguages = languages
            request.usesLanguageCorrection = false
            try VNImageRequestHandler(cgImage: frame).perform([request])
            return (request.results ?? []).compactMap { observation -> Self? in
                guard let candidate = observation.topCandidates(1).first else { return nil }
                let box = observation.boundingBox
                let rect = CGRect(x: box.minX * window.width, y: (1 - box.maxY) * window.height,
                                  width: box.width * window.width, height: box.height * window.height)
                let text = candidate.string.trimmingCharacters(in: .whitespacesAndNewlines)
                return Self(text: byCaption[key(text)] ?? text, rect: rect, confidence: candidate.confidence)
            }
        }
    }

    // Only a blue selected row, verified on both sides of the filename.
    // Other accent colors, truncated names and dark inactive selections stop.
    static func highlighted(_ image: CGImage, box: CGRect) -> Bool {
        let width = CGFloat(image.width), height = CGFloat(image.height)
        let y = (1 - box.midY) * height
        return [box.minX * width - 6, box.maxX * width + 6].allSatisfy { x in
            guard let sample = image.cropping(to: CGRect(x: x - 2, y: y - 2, width: 4, height: 4)),
                  let ctx = CGContext(data: nil, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                                      space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
                  let data = ctx.data else { return false }
            ctx.interpolationQuality = .high
            ctx.draw(sample, in: CGRect(x: 0, y: 0, width: 1, height: 1))
            let rgb = data.assumingMemoryBound(to: UInt8.self)
            return Int(rgb[2]) - Int(rgb[0]) >= 70 && Int(rgb[2]) - Int(rgb[1]) >= 30
        }
    }
}

struct WorkflowView: Sendable, Equatable {
    let desktop: ObservedDesktop
    let bundle: String
    let window: RectDTO
    let digest: Int
    let lines: [WorkflowLine]
    var movement: UInt32 = 0
    var pathReceipt: VisualResponse?
    var sheetBody: ScreenSample?

    func sameFrame(_ other: Self) -> Bool {
        desktop == other.desktop && window == other.window && bundle == other.bundle && digest == other.digest && movement == other.movement
    }

    func requireSameFrame(_ next: Self) throws {
        guard sameFrame(next) else {
            if desktop != next.desktop || window != next.window || bundle != next.bundle {
                throw WorkflowError("Window, display or input changed between reads.")
            }
            if movement != next.movement { throw WorkflowError("Pointer moved between reads.") }
            throw WorkflowError("Window pixels changed between reads.")
        }
    }

    func unique(_ choices: [String], where test: (CGRect) -> Bool = { _ in true }) throws -> WorkflowLine {
        let candidates = lines.filter { choices.contains($0.text) && test($0.rect) }
        guard candidates.count == 1, let line = candidates.first, line.confidence >= 0.90 || line.corroborated,
              line.rect.height >= 7, line.rect.width >= 4 else { throw WorkflowError.evidence }
        return line
    }

    func hit(_ line: WorkflowLine) throws -> PointDTO {
        let box = line.rect
        guard CGRect(x: 0, y: 0, width: window.width, height: window.height).insetBy(dx: 3, dy: 3).contains(box)
        else { throw WorkflowError.evidence }
        return PointDTO(x: window.x + box.midX, y: window.y + box.midY)
    }

    func safe() throws {
        guard !lines.contains(where: { line in
            VisualSteps.loadingLine(line.text) ||
            ["登录", "Sign in", "Session expired", "已撤销", "加载失败", "校验失败", "上传失败", "发布失败",
             "发布时将自动创建并审核这个发布者", "already exists", "Error", "失败，请重试"].contains(line.text)
        }) else { throw WorkflowError("Conflict, loading or authentication signal. Inspect before continuing.") }
    }

    func noteTarget(_ values: WorkflowNote, folder: Bool) throws -> WorkflowLine {
        guard bundle == "md.obsidian" else { throw WorkflowError.evidence }
        let edge = min(window.width * 0.36, 340)
        _ = try unique([values.vault]) { $0.midX < edge }
        let parent = try unique([values.folder]) { $0.midX < edge }
        if folder { return parent }
        let child = try unique([values.note]) { $0.midX < edge }
        guard child.rect.minX >= parent.rect.minX + 6, child.rect.minY > parent.rect.maxY,
              !lines.contains(where: { $0.rect.midX < edge && $0.rect.minY > parent.rect.maxY &&
                  $0.rect.maxY < child.rect.minY && $0.rect.minX <= parent.rect.minX + 3 }) else {
            throw WorkflowError.evidence
        }
        return child
    }

    func noteReceipt(_ values: WorkflowNote, section: Bool) throws {
        _ = try noteTarget(values, folder: false)
        let edge = min(window.width * 0.36, 340)
        let title = try unique([values.note]) { $0.minX >= edge && $0.midY > 64 }
        if section { _ = try unique([values.section]) { $0.minX >= edge && $0.minY > title.rect.maxY } }
    }

    func site(_ build: WorkflowBuild, page: String) throws {
        guard bundle == "com.google.Chrome", window.width >= 800, window.height >= 480 else {
            throw WorkflowError("Require a full, visible Chrome window with address bar.")
        }
        let url = WorkflowBuild.origin + "/plugins/" + page
        let extra = page == "releases" ? lines.map(\.text).filter { value in
            let parts = value.components(separatedBy: "?plugin_id=")
            return parts.count == 2 && [url, "https://" + url].contains(parts[0]) &&
                UUID(uuidString: parts[1]) != nil
        } : []
        _ = try unique([url, "https://" + url] + extra) { $0.minY >= 28 && $0.maxY <= 105 && $0.minX > 48 }
        try accountCell(build.account)
    }

    // A visible filename or hash in another table has no evidentiary value.
    func pair(_ label: String, _ value: String, below top: CGFloat) throws {
        let key = try unique([label]) { $0.minY > top }
        if label == "插件内部名称" || label == "npm 包名" {
            try identifierCell(value, beside: key.rect)
        } else {
            _ = try unique([value]) {
                $0.minX > key.rect.maxX && $0.minX - key.rect.maxX < 190 && abs($0.midY - key.rect.midY) < 14
            }
        }
    }

    func catalog(_ build: WorkflowBuild) throws -> WorkflowLine {
        try site(build, page: "catalog")
        _ = try unique(["插件目录"]) { $0.minY > 85 && $0.midX > 150 }
        try catalogRow(build)
        guard !lines.contains(where: { $0.text == "npm Package (.tgz)" }) else { throw WorkflowError.evidence }
        return try unique(["上传并发布 Plugin"]) { $0.midX > window.width * 0.5 && $0.midY > 95 }
    }

    func form(_ build: WorkflowBuild, selected: Bool) throws -> (drop: WorkflowLine, upload: WorkflowLine) {
        try site(build, page: "catalog")
        let title = try unique(["上传标准 npm .tgz 包"])
        let market = try unique(["所属市场"]) { $0.minY > title.rect.maxY && $0.midX < window.width / 2 }
        let npm = try unique(["npm Package (.tgz)"]) { $0.minY > title.rect.maxY }
        let manifest = try unique(["Plugin Manifest（可选）", "Plugin Manifest (可选)"]) { $0.minY > title.rect.maxY }
        let fields = lines.filter { line in
            line.rect.midY > market.rect.midY && line.rect.midY < min(npm.rect.midY, manifest.rect.midY) &&
                Self.marketField(line.text, matches: build.marketplace)
        }
        guard fields.count == 1, let field = fields.first, field.confidence >= 0.90,
              !lines.contains(where: { ["确认发布", "发布预览"].contains($0.text) }) else { throw WorkflowError.evidence }
        let drop = try unique(["点击或拖入 npm pack 生成的 .tgz 文件"]) {
            $0.minY > npm.rect.maxY && $0.midY - npm.rect.midY < 160
        }
        let upload = try unique(["校验并预览"]) { $0.minY > max(drop.rect.maxY, manifest.rect.maxY) }
        let boundary = manifest.rect.midY > npm.rect.midY ? manifest.rect.minY : upload.rect.minY
        guard drop.rect.midY < boundary, abs(drop.rect.midX - window.width / 2) < 140 else { throw WorkflowError.evidence }
        let files = lines.filter { $0.rect.minY > title.rect.minY && ($0.text.hasSuffix(".tgz") || $0.text.hasSuffix(".json")) }
        if selected {
            guard files.count == 1, let file = files.first, file.text == build.file, file.confidence >= 0.90,
                  file.rect.minY > drop.rect.maxY, file.rect.maxY < boundary else { throw WorkflowError.evidence }
        } else if !files.isEmpty { throw WorkflowError.evidence }
        return (drop, upload)
    }

    func picker(_ file: String? = nil) throws -> WorkflowLine {
        guard desktop.barIDs == nil else { throw WorkflowError.evidence }
        let button = try unique(["打开", "Open"]) {
            $0.midY > window.height - 85 && $0.midX > max(window.width * 0.6, window.width - 180)
        }
        _ = try unique(["取消", "Cancel"]) {
            abs($0.midY - button.rect.midY) < 12 && $0.maxX < button.rect.minX && button.rect.minX - $0.maxX < 160
        }
        if let file {
            let row = try unique([file]) { $0.minY > 30 && $0.maxY < button.rect.minY }
            guard row.selected, lines.filter({ $0.selected && $0.rect.minY > 30 && $0.rect.maxY < button.rect.minY }).count == 1
            else { throw WorkflowError.evidence }
        }
        return button
    }

    func previewPackage(_ build: WorkflowBuild) throws -> WorkflowLine {
        try site(build, page: "catalog")
        let top = try unique(["发布预览"]).rect.maxY
        try pair("插件内部名称", build.plugin, below: top)
        try pair("版本", build.version, below: top)
        try pair("npm 包名", build.plugin, below: top)
        try pair("Artifact SHA-256", build.sha256, below: top)
        let permissions = try unique(["权限声明"]) { $0.minY > top }
        let hash = try unique(["Artifact SHA-256"]) { $0.minY > top }
        let tags = lines.filter { $0.rect.midX > permissions.rect.maxX &&
            $0.rect.midY >= permissions.rect.midY - 14 && $0.rect.maxY < hash.rect.minY }
        guard tags.allSatisfy({ $0.confidence >= 0.90 }), tags.map(\.text).sorted() == build.permissions else {
            throw WorkflowError("Permission evidence changed or incomplete. Do not publish.")
        }
        _ = try unique([build.marketplace] + lines.map(\.text).filter { $0.hasSuffix(" · " + build.marketplace) }) {
            $0.minY > 110 && $0.midY < top && abs($0.midX - window.width / 2) < 470
        }
        return hash
    }

    // After a verified local scroll the original package must remain visible
    // through its complete digest. No global search for an unrelated value.
    func previewDecision(_ build: WorkflowBuild) throws -> WorkflowLine {
        try site(build, page: "catalog")
        let hash = try unique(["Artifact SHA-256"]) { $0.minY > 95 }
        try pair("Artifact SHA-256", build.sha256, below: 95)
        _ = try unique(["将复用当前市场中已审核的发布者"]) { $0.minY > hash.rect.maxY }
        _ = try unique(["这是已有 Plugin 的新 Release。可见性、精选状态和已审核许可将沿用目录当前设置，不会被发布表单重置。"])
        for (label, value) in [("发布者 ID", build.publisher), ("发布通道", build.channel)] {
            let key = try unique([label]) { $0.minY > hash.rect.maxY }
            _ = try unique([value]) { abs($0.minX - key.rect.minX) < 48 && $0.midY > key.rect.maxY && $0.midY - key.rect.midY < 70 }
        }
        return try unique(["确认发布"]) { $0.minY > hash.rect.maxY && $0.midX > window.width / 2 }
    }

    func preview(_ build: WorkflowBuild) throws -> WorkflowLine {
        _ = try previewPackage(build)
        return try previewDecision(build)
    }

    func versionRow(_ build: WorkflowBuild) throws -> WorkflowLine? {
        try site(build, page: "releases")
        _ = try unique(["插件发布"]) { $0.midX > 150 }
        _ = try unique(lines.map(\.text).filter { $0.hasSuffix(" (\(build.plugin))") })
        let header = try unique(["Artifact SHA-256"])
        let titles = [build.version] + ["stable", "beta", "canary"].map { build.version + " " + $0 }
        let versions = lines.filter { $0.rect.minY > header.rect.maxY && titles.contains($0.text) }
        if versions.isEmpty { return nil }
        guard versions.count == 1, let row = versions.first, row.confidence >= 0.90 else { throw WorkflowError.evidence }
        let sameRow: (CGRect) -> Bool = { abs($0.midY - row.rect.midY) <= 10 }
        if row.text == build.version {
            _ = try unique([build.channel], where: sameRow)
        } else if row.text != build.version + " " + build.channel { throw WorkflowError.evidence }
        _ = try unique(["有效"], where: sameRow)
        return row
    }

    func releaseDetailsButton(_ build: WorkflowBuild) throws -> WorkflowLine {
        guard let row = try versionRow(build) else { throw WorkflowError.evidence }
        let sameRow: (CGRect) -> Bool = { abs($0.midY - row.rect.midY) <= 10 }
        let button = try unique(["查看"], where: sameRow)
        let revoke = try unique(["撤销"], where: sameRow)
        guard button.rect.midX > window.width / 2, revoke.rect.minX > button.rect.maxX + 10,
              !lines.contains(where: { $0.text.hasSuffix("Release 详情") }) else { throw WorkflowError.evidence }
        return button
    }

    func releaseRow(_ build: WorkflowBuild) throws -> WorkflowLine? {
        guard let row = try versionRow(build) else { return nil }
        let sameRow: (CGRect) -> Bool = { abs($0.midY - row.rect.midY) <= 10 }
        if lines.contains(where: { $0.text == build.sha256 && sameRow($0.rect) }) {
            return try unique([build.sha256], where: sameRow)
        }
        // The table uses an ellipsis. Require a full visible value in the
        // version-specific detail dialog, never the compact prefix or clipboard.
        let heading = try unique([build.version + " · Release 详情"])
        func detail(_ key: String, _ value: String) throws -> WorkflowLine {
            let entry = "\"\(key)\": \"\(value)\""
            return try unique([entry, entry + ","]) { $0.minY > heading.rect.maxY }
        }
        _ = try detail("version", build.version)
        _ = try detail("release_channel", build.channel)
        return try detail("artifact_sha256", build.sha256)
    }
}

extension WorkflowView {
    func requireVersionList() throws {
        let header = try unique(["Artifact SHA-256"])
        let rows = lines.filter { $0.rect.minY > header.rect.maxY && $0.text == "有效" }
        let versions = lines.filter { $0.rect.minY > header.rect.maxY &&
            $0.text.wholeMatch(of: /[0-9]+\.[0-9]+\.[0-9]+(-[A-Za-z0-9.-]+)?( (stable|canary|beta))?/) != nil }
        guard !rows.isEmpty, rows.count == versions.count,
              versions.allSatisfy({ version in
                  version.confidence >= 0.9 && rows.filter({ abs($0.rect.midY - version.rect.midY) <= 10 }).count == 1
              }), let bottom = rows.map(\.rect.maxY).max(), bottom + 70 < window.height else {
            throw WorkflowError("Version list incomplete. Do not infer absence.")
        }
    }
}
