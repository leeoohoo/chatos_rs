import Foundation

struct AgentChatMentionCandidate: Identifiable, Equatable {
    let id: String
    let name: String
    let subtitle: String?
}

struct AgentChatMentionQuery: Equatable {
    let range: Range<String.Index>
    let value: String
}

enum AgentChatMentionSyntax {
    static func trailingQuery(in text: String) -> AgentChatMentionQuery? {
        guard let atIndex = text.lastIndex(of: "@") else { return nil }
        guard canStartMention(at: atIndex, in: text) else { return nil }
        let queryStart = text.index(after: atIndex)
        let query = text[queryStart...]
        guard query.count <= 80,
              !query.contains(where: { $0.isWhitespace || $0.isNewline }) else {
            return nil
        }
        return AgentChatMentionQuery(
            range: atIndex..<text.endIndex,
            value: String(query)
        )
    }

    static func containsMention(named name: String, in text: String) -> Bool {
        !matchedNames(in: text, candidates: [name]).isEmpty
    }

    /// Each @ consumes a single name. A space or a hyphen can be both part of
    /// a longer display name and a valid boundary for a shorter one.
    static func matchedNames(in text: String, candidates: [String]) -> Set<String> {
        parse(text, candidates: candidates).names
    }

    struct Parsed {
        var names: Set<String> = []
        var unresolved = false
    }

    static func parse(_ text: String, candidates: [String]) -> Parsed {
        guard text.contains("@") else { return Parsed() }
        let names = candidates.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        var result = Parsed()
        var cursor = text.startIndex
        while let at = text[cursor...].firstIndex(of: "@") {
            cursor = text.index(after: at)
            guard canStartMention(at: at, in: text) else { continue }
            var best: (name: String, end: String.Index)?
            for name in names {
                guard let found = text.range(of: name, options: [.anchored, .caseInsensitive, .diacriticInsensitive],
                                             range: cursor..<text.endIndex),
                      endsMention(at: found.upperBound, in: text),
                      found.upperBound > (best?.end ?? cursor) else { continue }
                best = (name, found.upperBound)
            }
            if let best {
                result.names.insert(best.name)
                cursor = best.end
            } else if cursor == text.endIndex || !text[cursor].isWhitespace {
                result.unresolved = true
            }
        }
        return result
    }

    private static func endsMention(at end: String.Index, in text: String) -> Bool {
        guard end < text.endIndex else { return true }
        let next = text[end]
        if "-_.·".contains(next) {
            let suffix = text.index(after: end)
            if suffix < text.endIndex, !text[suffix].isWhitespace { return false }
        }
        return isBoundary(next)
    }

    static func removingTrailingQuery(
        _ query: AgentChatMentionQuery,
        from text: String
    ) -> String {
        var result = text
        result.removeSubrange(query.range)
        return result
    }

    private static func canStartMention(at index: String.Index, in text: String) -> Bool {
        guard index != text.startIndex else { return true }
        let previous = text[text.index(before: index)]
        guard isBoundary(previous) else { return false }
        // An email local part may end in punctuation, e.g. "user+@example.org".
        let emailPunctuation = "!#$%&'*+-/=?^_`{|}~."
        guard emailPunctuation.contains(previous) else { return true }
        guard let before = text[..<index].reversed().first(where: { !emailPunctuation.contains($0) }) else {
            return true
        }
        return !before.isLetter && !before.isNumber
    }

    private static func isBoundary(_ character: Character) -> Bool {
        character.isWhitespace
            || character.isNewline
            || character.unicodeScalars.allSatisfy {
                CharacterSet.punctuationCharacters.contains($0)
                    || CharacterSet.symbols.contains($0)
            }
    }
}
