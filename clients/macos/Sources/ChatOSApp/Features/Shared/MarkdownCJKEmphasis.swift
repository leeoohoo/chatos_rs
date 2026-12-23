import Foundation

/// CommonMark can't close **提示：**正文 after punctuation and before a letter,
/// or open a quoted phrase in 选**“甲”**. Give Foundation a punctuation boundary
/// by spelling the outside letter as a numeric character reference. It decodes
/// back to the same text, with no extra spaces or invisible copy/paste markers.
enum MarkdownCJKEmphasis {
    static func prepare(_ source: String) -> String {
        guard source.contains("**") else { return source }
        var result = ""
        var copiedThrough = source.startIndex
        var opener: Range<String.Index>?

        func encodeBoundary(at index: String.Index, nextTo punctuation: Character) {
            // Two spans can share the same outside character, as in **“甲”**或**“乙”**.
            guard index >= copiedThrough, index < source.endIndex, punctuation.isPunctuation,
                  let scalar = source[index].unicodeScalars.first, source[index].unicodeScalars.count == 1,
                  source[index].isLetter || source[index].isNumber,
                  scalar.properties.isIdeographic || !punctuation.isASCII,
                  index == source.startIndex || source[source.index(before: index)] != "\\" else { return }
            result += source[copiedThrough..<index]
            result += "&#\(scalar.value);"
            copiedThrough = source.index(after: index)
        }

        var remaining = source[...]
        while let marker = nextMarker(in: &remaining) {
            let previous = source[..<marker.lowerBound].last
            if let opening = opener, let previous, !previous.isWhitespace {
                if opening.lowerBound > source.startIndex {
                    encodeBoundary(at: source.index(before: opening.lowerBound), nextTo: source[opening.upperBound])
                }
                encodeBoundary(at: marker.upperBound, nextTo: previous)
                opener = nil
            } else if let next = remaining.first, !next.isWhitespace {
                opener = marker
            }
        }
        guard copiedThrough != source.startIndex else { return source }
        result += source[copiedThrough...]
        return result
    }

    /// Only consider exact double stars in prose. Skip escapes, code spans,
    /// link destinations and autolinks without rewriting their contents.
    private static func nextMarker(in text: inout Substring) -> Range<String.Index>? {
        var codeTicks = 0
        var destinationDepth = 0
        while let character = text.first {
            let start = text.startIndex
            text.removeFirst()
            if character == "`", destinationDepth == 0 {
                let run = text.prefix(while: { $0 == "`" })
                text = text[run.endIndex...]
                let count = 1 + run.count
                if codeTicks == 0 { codeTicks = count }
                else if codeTicks == count { codeTicks = 0 }
            } else if codeTicks != 0 {
                continue
            } else if character == "\\" {
                _ = text.popFirst()
            } else if destinationDepth > 0 {
                if character == "(" { destinationDepth += 1 }
                if character == ")" { destinationDepth -= 1 }
            } else if character == "]", text.first == "(" {
                text.removeFirst()
                destinationDepth = 1
            } else if character == "<",
                      let end = text.firstIndex(where: { $0 == "<" || $0 == ">" || $0.isWhitespace }),
                      text[end] == ">" {
                text = text[text.index(after: end)...]
            } else if character == "*", text.first == "*" {
                let run = text.prefix(while: { $0 == "*" })
                text = text[run.endIndex...]
                if run.count == 1 { return start..<text.startIndex }
            }
        }
        return nil
    }
}
