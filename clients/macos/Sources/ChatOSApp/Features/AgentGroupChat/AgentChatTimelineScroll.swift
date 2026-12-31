import AppKit
import ChatOSCore
import SwiftUI

private enum AgentChatTimelineViewConstants {
    static let rowSpacing: CGFloat = 16
}

private struct AgentChatTimelineLayout: Equatable {
    let viewport: CGRect
    let contentHeight: CGFloat
    var bottomGap: CGFloat { contentHeight - viewport.maxY }

    init?(_ geometry: GeometryProxy) {
        guard let viewport = geometry.bounds(of: .scrollView),
              viewport.width > 0, viewport.height > 0 else { return nil }
        self.viewport = viewport
        contentHeight = geometry.size.height
    }
}

/// SwiftUI reports lazy row measurements while committing the scroll view's layout.
/// Keep these observations out of the view graph. Writing SwiftUI state or scrolling
/// synchronously here can restart the same window constraint pass indefinitely.
@MainActor
private final class AgentChatTimelineScroll {
    weak var marker: NSView?
    private var lastLayout: AgentChatTimelineLayout?
    private var followsLatest = true
    private var pendingScroll: Task<Void, Never>?

    func observe(_ layout: AgentChatTimelineLayout, hasNewerItems: Bool, readingHistoryChanged: (Bool) -> Void) {
        let previous = lastLayout
        lastLayout = layout
        guard !hasNewerItems else {
            follow(false, readingHistoryChanged)
            return
        }
        let viewportResized = previous?.viewport.size != layout.viewport.size
        let resized = viewportResized || previous?.contentHeight != layout.contentHeight
        // Scrolling up can reveal unmeasured rows and change the height in the
        // same pass. A window resize alone must keep the newest row in view.
        // A negative gap is a transient overshoot while AppKit clamps a resize.
        if let previous, !viewportResized, (-1...24).contains(previous.bottomGap),
           layout.bottomGap > 24, layout.viewport.minY < previous.viewport.minY - 1 {
            follow(false, readingHistoryChanged)
            if resized {
                // A lazy stack can restore its pre-scroll offset as it refines row
                // estimates. Correct only that reset, never a subsequent gesture.
                schedule { view in
                    guard view.documentVisibleRect == previous.viewport else { return nil }
                    return layout.viewport.minY
                }
            }
        } else if resized {
            requestBottom()
        } else if pendingScroll == nil {
            follow(layout.bottomGap <= 24, readingHistoryChanged)
        }
    }

    func follow(_ value: Bool, _ readingHistoryChanged: (Bool) -> Void) {
        guard followsLatest != value else { return }
        cancelPendingScroll()
        followsLatest = value
        readingHistoryChanged(!value)
    }

    func requestBottom() {
        guard followsLatest else { return }
        schedule { view in
            guard let document = view.documentView else { return nil }
            return max(0, document.bounds.maxY - view.documentVisibleRect.height)
        }
    }

    private func schedule(_ target: @escaping @MainActor (NSScrollView) -> CGFloat?) {
        guard pendingScroll == nil else { return }
        // A send, its message insertion and row reflows need only one correction.
        pendingScroll = Task { @MainActor [weak self] in
            guard let self, !Task.isCancelled else { return }
            self.pendingScroll = nil
            guard let view = self.marker?.enclosingScrollView, let y = target(view),
                  abs(view.documentVisibleRect.minY - y) > 0.5 else { return }
            view.contentView.scroll(to: NSPoint(x: view.contentView.bounds.minX, y: y))
            view.reflectScrolledClipView(view.contentView)
        }
    }

    func cancelPendingScroll() {
        pendingScroll?.cancel()
        pendingScroll = nil
    }
}

/// Resolve the enclosing scroll view without searching the window or retaining
/// the transcript. Row IDs are still used for explicit history pagination.
private struct AgentChatScrollMarker: NSViewRepresentable {
    let scroll: AgentChatTimelineScroll

    func makeNSView(context: Context) -> NSView {
        let view = NSView(frame: .zero)
        scroll.marker = view
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {}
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

    @State private var scroll = AgentChatTimelineScroll()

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
                                    scroll.follow(false, readingHistoryChanged)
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
                .background { AgentChatScrollMarker(scroll: scroll).frame(width: 0, height: 0) }
                .onGeometryChange(for: AgentChatTimelineLayout?.self, of: { AgentChatTimelineLayout($0) }) { layout in
                    guard let layout else { return }
                    scroll.observe(layout, hasNewerItems: hasNewerItems,
                                   readingHistoryChanged: readingHistoryChanged)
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
            .onDisappear { scroll.cancelPendingScroll() }
            .onChange(of: hasNewerItems) {
                if hasNewerItems { scroll.follow(false, readingHistoryChanged) }
            }
            .onChange(of: [items.last?.id, latestMessageID]) {
                if !hasNewerItems { scroll.requestBottom() }
            }
            .onChange(of: scrollToLatestRequest) {
                scroll.follow(true, readingHistoryChanged)
                scroll.requestBottom()
            }
        }
    }

    private func loadOlderButton(proxy: ScrollViewProxy) -> some View {
        HStack {
            Spacer()
            Button {
                Task {
                    scroll.follow(false, readingHistoryChanged)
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
