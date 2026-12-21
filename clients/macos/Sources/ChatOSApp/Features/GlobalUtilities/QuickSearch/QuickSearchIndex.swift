import ChatOSCore
import Foundation

struct QuickSearchIndex: Sendable {
    struct Item: Sendable {
        let id: String
        let kind: QuickSearchResultKind
        let title: String
        let subtitle: String?
        let icon: String
        let weight: Double
        let action: QuickSearchAction
    }

    private struct Row: Sendable {
        let item: Item
        let title: String
        let subtitle: String
        let initials: String
    }
    private var rows: [Row] = []

    init(_ items: [Item]) {
        var cache: [Character: Character] = [:]
        for item in items {
            if Task.isCancelled { return }
            let title = QuickSearchRanking.normalize(item.title)
            var initials = ""
            if title.unicodeScalars.contains(where: { (0x3400...0x9fff).contains($0.value) }) {
                for ch in title.prefix(128) where !ch.isWhitespace {
                    if let value = cache[ch] { initials.append(value); continue }
                    let latin = String(ch).applyingTransform(.mandarinToLatin, reverse: false) ?? String(ch)
                    let value = QuickSearchRanking.normalize(latin).first ?? ch
                    cache[ch] = value
                    initials.append(value)
                }
            }
            rows.append(Row(item: item, title: title,
                            subtitle: QuickSearchRanking.normalize(item.subtitle ?? ""), initials: initials))
        }
    }

    func search(_ text: String, kind: QuickSearchResultKind?, usage: [String: QuickSearchUsageRecord]) -> [QuickSearchResult] {
        let query = QuickSearchRanking.normalize(text)
        let now = Date().timeIntervalSince1970
        var best: [QuickSearchResult] = []
        let limit = 36
        for row in rows {
            if Task.isCancelled { return [] }
            let item = row.item
            if let kind, kind != item.kind { continue }
            let record = usage[item.id]
            let age = max(0, now - (record?.lastUsedAt ?? 0))
            var score = QuickSearchRanking.scoreNormalized(
                query: query, title: row.title, subtitle: row.subtitle, providerWeight: item.weight,
                recencyBoost: max(0, 70 - age / 86_400 * 8),
                frequencyBoost: min(45, log2(Double(record?.count ?? 0) + 1) * 12)
            )
            if !row.initials.isEmpty && !query.isEmpty && row.initials.contains(query) {
                score = max(score ?? 0, item.weight + (row.initials.hasPrefix(query) ? 330 : 200))
            }
            guard let score else { continue }
            func precedes(_ other: QuickSearchResult) -> Bool {
                if score != other.score { return score > other.score }
                return item.title.localizedStandardCompare(other.title) == .orderedAscending
            }
            if best.count == limit, !precedes(best[limit - 1]) { continue }
            var lo = 0
            var hi = best.count
            while lo < hi {
                let mid = (lo + hi) / 2
                if precedes(best[mid]) { hi = mid } else { lo = mid + 1 }
            }
            best.insert(.init(id: item.id, kind: item.kind, title: item.title, subtitle: item.subtitle,
                              systemImage: item.icon, score: score, action: item.action), at: lo)
            if best.count > limit { best.removeLast() }
        }
        return best
    }
}
