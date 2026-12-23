import Foundation

// Repeated controls in lists need an independent identity on the same
// row. Persist only its rule and left/right relationship, never geometry.
struct TaskRow: Codable, Sendable, Equatable {
    let anchor: TaskPattern
    let left: Bool

    static func aligned(_ a: CGRect, _ b: CGRect) -> Bool {
        abs(a.midY - b.midY) <= min(a.height, b.height) * 0.45 &&
            (a.maxX < b.minX || b.maxX < a.minX)
    }

    static func neighbour(of line: WorkflowLine, in view: WorkflowView) -> WorkflowLine? {
        let candidates = view.lines.filter { other in
            other.text != line.text && other.text.utf16.count <= 128 &&
            aligned(other.rect, line.rect) && (try? view.unique([other.text])) != nil
        }
        return candidates.count == 1 ? candidates.first : nil
    }

    func resolve(_ label: TaskPattern, in view: WorkflowView, values: TaskValues) throws -> WorkflowLine {
        let source = try anchor.unique(in: view, values)
        let matches = view.lines.filter { candidate in
            Self.aligned(source.rect, candidate.rect) && (source.rect.midX < candidate.rect.midX) == left &&
                label.matches(candidate.text, values)
        }
        guard matches.count == 1, let candidate = matches.first, candidate.confidence >= 0.90,
              candidate.rect.height >= 7, candidate.rect.width >= 4 else { throw WorkflowError.evidence }
        return candidate
    }
}

extension TaskRule {
    func resolve(in view: WorkflowView, values: TaskValues) throws -> WorkflowLine? {
        guard let target else { return nil }
        if let row { return try row.resolve(target, in: view, values: values) }
        return try target.unique(in: view, values)
    }
}
