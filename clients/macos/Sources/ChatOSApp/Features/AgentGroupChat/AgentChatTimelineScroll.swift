import ChatOSCore
import SwiftUI

private enum AgentChatTimelineViewConstants {
    static let contentID = "agent-chat-timeline-content"
    static let rowSpacing: CGFloat = 16
}

private struct AgentChatTimelineLayout: Equatable {
    let viewportSize: CGSize
    let contentHeight: CGFloat
    let nearBottom: Bool

    init?(_ geometry: GeometryProxy) {
        guard let viewport = geometry.bounds(of: .scrollView),
              viewport.width > 0, viewport.height > 0 else { return nil }
        viewportSize = viewport.size
        contentHeight = geometry.size.height
        nearBottom = viewport.maxY >= contentHeight - 24
    }
}

/// Only changes that affect message rows may update their hosted content. Scheduler activity,
/// drafts and task-board changes must not recreate historical Markdown documents.
struct AgentChatTimelineRowState: Equatable {
    var profiles: [LocalAgentProfile] = []
    var attachmentThumbnails: [String: AgentMessageAttachmentThumbnail] = [:]
    var teams: [ProjectAgentRoom] = []
    var actionIDs: Set<String> = []
}

/// The shared timeline for team rooms and direct conversations. The loaded page is intentionally
/// bounded. LazyVStack is the system virtualization layer: it gives every visible message its
/// natural height without estimated AppKit rows or layout-time geometry feedback.
struct AgentChatTimelineView<Item: Identifiable & Equatable, RowContent: View, EmptyContent: View>: View
where Item.ID == String {
    let items: [Item]
    let hasOlderItems: Bool
    let isLoadingOlderItems: Bool
    let scrollToLatestRequest: Int
    var latestMessageID: String? = nil
    var rowState = AgentChatTimelineRowState()
    let loadOlderItems: () async -> String?
    var hasNewerItems = false
    var loadNewerItems: () async -> String? = { nil }
    var returnToLatest: () async -> Void = {}
    var readingHistoryChanged: (Bool) -> Void = { _ in }
    @ViewBuilder let rowContent: (Item) -> RowContent
    @ViewBuilder let emptyContent: () -> EmptyContent

    @State private var followsLatest = true
    @State private var lastLayout: AgentChatTimelineLayout?

    var body: some View {
        Group {
            if items.isEmpty && !hasOlderItems {
                // An empty state belongs to the viewport, not a height-estimated message row.
                emptyContent()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                timeline
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var timeline: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: AgentChatTimelineViewConstants.rowSpacing) {
                    if hasOlderItems {
                        loadOlderButton(proxy: proxy)
                    }

                    ForEach(items) { item in
                        rowContent(item)
                            .id(item.id)
                    }
                    if hasNewerItems {
                        HStack(spacing: 18) {
                            Spacer()
                            Button("加载后续消息") {
                                Task {
                                    followsLatest = false
                                    guard let anchor = await loadNewerItems() else { return }
                                    await Task.yield()
                                    proxy.scrollTo(anchor, anchor: .bottom)
                                }
                            }
                            Spacer()
                        }
                        .disabled(isLoadingOlderItems)
                    }
                }
                .scrollTargetLayout()
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(18)
                // A separate last row can still have an estimated position in a lazy stack.
                .id(AgentChatTimelineViewConstants.contentID)
                // The first usable layout and later Markdown/attachment reflows can be
                // several frames apart. A size change alone is not a scroll into history.
                .onGeometryChange(for: AgentChatTimelineLayout?.self, of: { AgentChatTimelineLayout($0) }) { layout in
                    guard let layout else { return }
                    let resized = lastLayout?.viewportSize != layout.viewportSize
                        || lastLayout?.contentHeight != layout.contentHeight
                    lastLayout = layout
                    if hasNewerItems {
                        followsLatest = false
                    } else if resized && followsLatest && layout.contentHeight > layout.viewportSize.height {
                        proxy.scrollTo(AgentChatTimelineViewConstants.contentID, anchor: .bottom)
                    } else {
                        followsLatest = layout.nearBottom
                    }
                }
            }
            .overlay(alignment: .bottomTrailing) {
                if hasNewerItems {
                    Button("回到最新", systemImage: "arrow.down.to.line") {
                        Task { await returnToLatest() }
                    }
                    .disabled(isLoadingOlderItems)
                    .padding(12)
                }
            }
            .onChange(of: followsLatest) { readingHistoryChanged(!followsLatest) }
            .onChange(of: [items.last?.id, latestMessageID]) {
                if followsLatest && !hasNewerItems {
                    proxy.scrollTo(AgentChatTimelineViewConstants.contentID, anchor: .bottom)
                }
            }
            .onChange(of: scrollToLatestRequest) {
                followsLatest = true
                proxy.scrollTo(AgentChatTimelineViewConstants.contentID, anchor: .bottom)
            }
        }
    }

    private func loadOlderButton(proxy: ScrollViewProxy) -> some View {
        HStack {
            Spacer()
            Button {
                Task {
                    followsLatest = false
                    guard let anchorID = await loadOlderItems() else { return }
                    await Task.yield()
                    proxy.scrollTo(anchorID, anchor: .top)
                }
            } label: {
                if isLoadingOlderItems {
                    ProgressView().controlSize(.small)
                } else {
                    Label("加载更早消息", systemImage: "clock.arrow.circlepath")
                }
            }
            .buttonStyle(.plain)
            .foregroundStyle(.secondary)
            .disabled(isLoadingOlderItems)
            Spacer()
        }
        .padding(.bottom, 4)
    }
}
