import ChatOSCore
import SwiftUI

// A timeline owns one scroll controller. A fresh closure on every parent
// update would invalidate even the unchanged Markdown rows.
struct AgentChatExpansionAction: Equatable {
    let timeline: ObjectIdentifier
    let perform: @MainActor () -> Void

    static func == (lhs: Self, rhs: Self) -> Bool { lhs.timeline == rhs.timeline }
}

extension EnvironmentValues {
    @Entry var agentChatWillExpandMessage: AgentChatExpansionAction?
}

/// Keep one scroll surface. Don't parse and measure a very long reply until
/// the reader asks to see it. The original message remains intact.
struct AgentChatMessageText: View {
    let markdown: String
    @Environment(\.chatLanguage) private var language
    @Environment(\.agentChatWillExpandMessage) private var willExpand
    @State private var expanded = false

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
            VStack(alignment: .leading, spacing: 8) {
                MarkdownDocumentView.chatMessage(expanded ? markdown : preview)
                Button {
                    if !expanded { willExpand?.perform() }
                    expanded.toggle()
                } label: {
                    Label(expanded ? language.localized("收起", english: "Collapse")
                                   : language.localized("展开全文", english: "Show full message"),
                          systemImage: expanded ? "chevron.up" : "chevron.down")
                }
                .buttonStyle(.link)
            }
        } else {
            MarkdownDocumentView.chatMessage(markdown)
        }
    }
}
