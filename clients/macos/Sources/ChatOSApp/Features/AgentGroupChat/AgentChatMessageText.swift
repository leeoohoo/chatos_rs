import ChatOSCore
import SwiftUI

// A timeline owns one scroll controller. A fresh closure on every parent
// update would invalidate even the unchanged Markdown rows.
struct AgentChatExpansionAction: Equatable {
    let timeline: ObjectIdentifier
    let perform: @MainActor (Change) -> Void

    enum Change {
        case expand
        case collapse(removedHeight: CGFloat)
    }

    static func == (lhs: Self, rhs: Self) -> Bool { lhs.timeline == rhs.timeline }
}

extension EnvironmentValues {
    @Entry var agentChatExpansion: AgentChatExpansionAction?
}

/// Keep one scroll surface. Don't parse and measure a very long reply until
/// the reader asks to see it. The original message remains intact.
struct AgentChatMessageText: View {
    let markdown: String

    static func preview(for source: String) -> String? {
        guard source.utf8.count > 4_096 || source.lazy.filter(\.isNewline).prefix(36).count == 36
        else { return nil }
        // Bound both a single long paragraph and multi-line code. Take whole
        // characters, including composed emoji, and prefer a complete line.
        let prefix = source.prefix(360)
        let lines = prefix.split(maxSplits: 12, omittingEmptySubsequences: false, whereSeparator: \.isNewline)
        let end = lines.count > 12 ? lines[11].endIndex : prefix.endIndex
        guard end < source.endIndex else { return nil }
        let text = prefix[..<end].trimmingCharacters(in: .whitespacesAndNewlines)
        return text + "…"
    }

    var body: some View {
        if let preview = Self.preview(for: markdown) {
            AgentChatExpandableText(markdown: markdown, preview: preview)
        } else {
            MarkdownDocumentView.chatMessage(markdown)
        }
    }
}

private struct AgentChatExpandableText: View {
    let markdown: String
    let preview: String
    @Environment(\.chatLanguage) private var language
    @Environment(\.agentChatExpansion) private var expansion
    @State private var expanded = false
    @State private var position = Position()

    private enum Layout: Equatable {
        case preview(CGFloat)
        case expanded(CGFloat, clipped: Bool)
    }

    // Keep these measurements outside SwiftUI's state graph. Each position
    // belongs to the same identified row as its expanded state.
    private final class Position {
        var previewHeight: CGFloat = 0
        var removedHeight: CGFloat = 0
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            MarkdownDocumentView.chatMessage(expanded ? markdown : preview)
            Button {
                expansion?.perform(expanded ? .collapse(removedHeight: position.removedHeight) : .expand)
                expanded.toggle()
            } label: {
                Label(expanded ? language.localized("收起", english: "Collapse")
                               : language.localized("展开全文", english: "Show full message"),
                      systemImage: expanded ? "chevron.up" : "chevron.down")
            }
            .buttonStyle(.link)
        }
        .onGeometryChange(for: Layout.self) { [expanded] geometry in
            guard expanded else { return .preview(geometry.size.height) }
            let clipped = (geometry.bounds(of: .scrollView)?.minY ?? 0) > 0
            return .expanded(geometry.size.height, clipped: clipped)
        } action: { layout in
            switch layout {
            case .preview(let height):
                position.previewHeight = height
                position.removedHeight = 0
            case .expanded(let height, let clipped):
                position.removedHeight = clipped ? max(0, height - position.previewHeight) : 0
            }
        }
    }
}
