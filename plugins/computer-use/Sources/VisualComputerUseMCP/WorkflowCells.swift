import Foundation

extension WorkflowView {
    /// Reconstitute at most one line wrap in a single column. Only a
    /// literal hyphen in an identifier or a space before a parenthesized
    /// account role may join two lines. Never join across a table row.
    private func cells(_ value: String, account: Bool = false) -> [WorkflowLine] {
        var cells = lines.filter { $0.text == value }
        for upper in lines where !upper.text.isEmpty && value.hasPrefix(upper.text) {
            let rest = value.dropFirst(upper.text.count)
            guard account ? rest.hasPrefix(" (") : (upper.text.hasSuffix("-") && !rest.isEmpty) else { continue }
            let lowerText = account ? String(rest.dropFirst()) : String(rest)
            for lower in lines where lower.text == lowerText {
                let a = upper.rect, b = lower.rect
                guard a.height >= 7, b.height >= 7, a.width >= 4, b.width >= 4,
                      b.minY >= a.maxY - 1, b.minY - a.maxY <= 12,
                      abs(a.height - b.height) <= 6,
                      abs(a.minX - b.minX) <= 6 || (account && abs(a.maxX - b.maxX) <= 6),
                      !lines.contains(where: { $0.rect.midY > a.midY && $0.rect.midY < b.midY &&
                          $0.rect.intersects(a.union(b)) }) else { continue }
                cells.append(.init(text: value, rect: a.union(b), confidence: min(upper.confidence, lower.confidence)))
            }
        }
        return cells
    }

    private func validatedCell(_ matches: [WorkflowLine]) throws -> WorkflowLine {
        guard matches.count == 1, let line = matches.first, line.confidence >= 0.90,
              line.rect.height >= 7, line.rect.width >= 4 else { throw WorkflowError.evidence }
        return line
    }

    func accountCell(_ value: String) throws {
        _ = try validatedCell(cells(value, account: true).filter {
            $0.rect.minY > 80 && $0.rect.maxY < 235 && $0.rect.midX > window.width * 0.55
        })
    }

    func catalogRow(_ build: WorkflowBuild) throws {
        // The plugin name can also be its publisher. The marketplace cell
        // must separate the two names on exactly one row in that order.
        let names = cells(build.plugin).filter { $0.rect.minY > 140 }
        let markets = cells(build.marketplace)
        let publishers = cells(build.publisher)
        guard names.count == (build.plugin == build.publisher ? 2 : 1),
              let first = names.min(by: { $0.rect.minX < $1.rect.minX }) else { throw WorkflowError.evidence }
        let name = try validatedCell([first]).rect
        let market = try validatedCell(markets.filter {
            $0.rect.minX > name.maxX && abs($0.rect.midY - name.midY) < 35
        }).rect
        _ = try validatedCell(publishers.filter {
            $0.rect.minX > market.maxX && abs($0.rect.midY - name.midY) < 15
        })
    }

    func identifierCell(_ value: String, beside label: CGRect) throws {
        _ = try validatedCell(cells(value).filter {
            $0.rect.minX > label.maxX && $0.rect.minX - label.maxX < 190 &&
                abs($0.rect.midY - label.midY) < 14
        })
    }
}
