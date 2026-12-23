@preconcurrency import CoreGraphics
import Foundation

extension WorkflowView {
    // The dropdown may repeat the slug as its display name. Vision sees
    // different bullet characters. Never normalize the slug itself.
    static func marketField(_ text: String, matches slug: String) -> Bool {
        if text == slug || text.hasSuffix(" · " + slug) { return true }
        let pieces = text.components(separatedBy: CharacterSet(charactersIn: "·•・"))
        return pieces.count == 2 && pieces.allSatisfy { $0.trimmingCharacters(in: .whitespaces) == slug }
    }
}

extension WorkflowLine {
    static func formCaption(_ value: String) -> String {
        let text = value.replacingOccurrences(of: " ", with: "")
            .replacingOccurrences(of: "（", with: "(").replacingOccurrences(of: "）", with: ")")
        switch text {
        case "*所属市场": return "所属市场"
        case "*npmPackage(.tgz)": return "npm Package (.tgz)"
        default: return value
        }
    }

    // A user icon sometimes becomes a letter in the bilingual pass. Require
    // the English pass to independently see a symbol and the same complete
    // name and role. A third, localized read must confirm the exact text.
    static func accountBesideIcon(_ mixed: String, _ english: String, _ local: String) -> Bool {
        guard english == "& " + local, local.contains(" ("), local.hasSuffix(")"),
              let first = mixed.first, ["A", "人", "♙"].contains(String(first)) else { return false }
        let text = mixed.replacingOccurrences(of: "（", with: "(").replacingOccurrences(of: "）", with: ")")
        return text == String(first) + " " + local
    }

    /// Re-read only an identified release dialog in the current raw frame.
    /// The two independent full-frame captures and the pre-dispatch pixel
    /// check still apply. Never infer missing values from the caller's build.
    static func releaseFormLines(_ frame: CGImage, window: RectDTO, initial: [Self]) async throws -> [Self]? {
        let origin = WorkflowBuild.origin + "/plugins/catalog"
        let addresses = initial.filter { [origin, "https://" + origin].contains($0.text) && $0.rect.maxY <= 105 }
        let drops = initial.filter { $0.text == "点击或拖入 npm pack 生成的 .tgz 文件" }
        guard addresses.count == 1, let address = addresses.first, drops.count == 1, let drop = drops.first,
              initial.contains(where: { $0.text == "上传标准 npm .tgz 包" }),
              !initial.contains(where: { $0.text == "发布预览" || $0.text == "确认发布" }) else { return nil }
        var result = initial
        let sx = CGFloat(frame.width) / window.width, sy = CGFloat(frame.height) / window.height
        let bounds = CGRect(x: 0, y: 0, width: frame.width, height: frame.height)
        func read(_ region: CGRect, english: Bool = false) async throws -> [Self] {
            let pixels = region.applying(.init(scaleX: sx, y: sy)).integral.intersection(bounds)
            guard pixels.width >= 12, pixels.height >= 10, let image = frame.cropping(to: pixels) else { return [] }
            let size = RectDTO(x: 0, y: 0, width: pixels.width / sx, height: pixels.height / sy)
            let items = try await locate(image, window: size, languages: english ? ["en-US"] : ["zh-Hans", "en-US"])
            return items.map { Self(text: $0.text, rect: $0.rect.offsetBy(dx: pixels.minX / sx, dy: pixels.minY / sy),
                                     confidence: $0.confidence) }
        }
        func samePosition(_ a: Self, _ b: Self) -> Bool {
            let common = a.rect.intersection(b.rect)
            return common.width >= min(a.rect.width, b.rect.width) * 0.78 &&
                common.height >= min(a.rect.height, b.rect.height) * 0.65
        }
        func replace(_ original: Self, _ updated: Self) {
            if let i = result.firstIndex(of: original) { result[i] = updated }
        }
        // Include any trailing path or query. Cropping to a known URL's
        // length could otherwise truncate a different origin or destination.
        let bar = try await read(CGRect(x: address.rect.minX - 6, y: 32,
                                       width: window.width - address.rect.minX + 6, height: 65), english: true)
        if let exact = bar.first(where: { $0.text == address.text && $0.confidence >= 0.90 && samePosition($0, address) }) {
            replace(address, exact)
        }
        let accounts = initial.filter { $0.rect.minY > 80 && $0.rect.maxY < 235 &&
            $0.rect.midX > window.width * 0.55 && ($0.text.hasSuffix(")") || $0.text.hasSuffix("）")) }
        if accounts.count == 1, let account = accounts.first {
            let box = account.rect
            let full = try await read(box.insetBy(dx: -6, dy: -10), english: true)
            if full.count == 1, let english = full.first, english.confidence >= 0.9, samePosition(english, account) {
                if english.text == account.text { replace(account, english) }
                else if english.text.hasPrefix("& ") {
                    let inset = min(18, box.height)
                    let caption = CGRect(x: box.minX + inset, y: box.minY - 8, width: box.width - inset + 6, height: box.height + 16)
                    let local = try await read(caption, english: true)
                    if local.count == 1, let name = local.first, name.confidence >= 0.9,
                       samePosition(english, name), accountBesideIcon(account.text, english.text, name.text) {
                        replace(account, name)
                    }
                }
            }
        }

        // Find the required labels relative to the drop zone. Re-read both
        // the dialog and its inner content to separate it from the dimmed
        // page underneath. Only fixed UI captions may use this voting rule.
        let labels = ["上传标准 npm .tgz 包", "所属市场", "npm Package (.tgz)", drop.text,
                      "Plugin Manifest（可选）", "校验并预览"]
        let markets = initial.filter { formCaption($0.text) == "所属市场" && $0.rect.maxX < drop.rect.minX &&
            $0.rect.maxY < drop.rect.minY }
        let packages = initial.filter { formCaption($0.text) == "npm Package (.tgz)" && $0.rect.maxY < drop.rect.minY }
        guard markets.count == 1, let market = markets.first, packages.count == 1, let package = packages.first,
              market.rect.maxY < package.rect.minY else { return result }
        let margin = drop.rect.midX - min(market.rect.minX, package.rect.minX)
        guard margin > 160, margin < window.width / 2 else { return result }
        let modal = CGRect(x: drop.rect.midX - margin, y: market.rect.minY - 180, width: margin * 2,
                           height: window.height - market.rect.minY + 180)
        let first = try await read(modal.insetBy(dx: -12, dy: -3))
        let second = try await read(modal.insetBy(dx: -4, dy: 5))
        for label in labels {
            let groups = [initial, first, second].map { pass in
                pass.filter { modal.contains(CGPoint(x: $0.rect.midX, y: $0.rect.midY)) && formCaption($0.text) == label }
            }
            guard groups.allSatisfy({ $0.count <= 1 }) else { continue }
            let votes = groups.compactMap(\.first)
            guard votes.count >= 2, let match = votes.first, votes.allSatisfy({ samePosition($0, match) }) else { continue }
            let confirmed = Self(text: label, rect: match.rect, confidence: match.confidence, corroborated: true)
            if let original = groups[0].first { replace(original, confirmed) }
            else { result.append(confirmed) }
        }
        // Read identifiers with the Latin model. Retain unresolved and
        // conflicting filenames so the existing exact checks stop safely.
        let fields = initial.filter { $0.rect.midY > market.rect.maxY && $0.rect.midY < package.rect.minY &&
            $0.rect.midX > modal.minX && $0.rect.midX < modal.maxX }
        if fields.count == 1, let field = fields.first {
            let english = try await read(field.rect.insetBy(dx: -12, dy: -10), english: true)
            if english.count == 1, let item = english.first, item.confidence >= 0.9, samePosition(item, field),
               let slug = item.text.components(separatedBy: CharacterSet(charactersIn: "·•・")).last?.trimmingCharacters(in: .whitespaces),
               !slug.isEmpty, WorkflowView.marketField(field.text, matches: slug),
               WorkflowView.marketField(item.text, matches: slug) { replace(field, item) }
        }
        if let manifest = result.first(where: { $0.text == "Plugin Manifest（可选）" }) {
            let files = initial.filter { $0.rect.minY > drop.rect.maxY && $0.rect.maxY < manifest.rect.minY &&
                $0.rect.midX > modal.minX && $0.rect.midX < modal.maxX && $0.text.contains(".tgz") }
            if files.count == 1, let file = files.first {
                let english = try await read(file.rect.insetBy(dx: -7, dy: -8), english: true)
                if english.count == 1, let item = english.first, item.text == file.text,
                   item.confidence >= 0.9, samePosition(item, file) { replace(file, item) }
            }
        }
        return result
    }
}
