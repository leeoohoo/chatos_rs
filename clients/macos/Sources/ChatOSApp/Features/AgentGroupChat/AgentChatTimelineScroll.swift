import AppKit
import ChatOSCore
import Combine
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
    private var historyNavigation: Task<Void, Never>?
    private var pageAnchorPending = false

    func observe(_ layout: AgentChatTimelineLayout, hasNewerItems: Bool, readingHistoryChanged: (Bool) -> Void) {
        let previous = lastLayout
        lastLayout = layout
        // A detached page also receives scroll gestures. A page insertion can
        // move the viewport by itself, so only compare offsets at stable size.
        if pageAnchorPending, let previous, previous.contentHeight == layout.contentHeight,
           previous.viewport.size == layout.viewport.size,
           abs(previous.viewport.minY - layout.viewport.minY) > 0.5 {
            pageAnchorPending = false
        }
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
            // After collapsing a reply the newest message may be fully visible
            // again without a scroll event. Leave readers farther up in place.
            let shrank = previous.map { $0.contentHeight > layout.contentHeight } ?? false
            if layout.contentHeight <= layout.viewport.height || (shrank && abs(layout.bottomGap) <= 1) {
                follow(true, readingHistoryChanged)
            }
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

    // Button tasks, unlike SwiftUI's .task, outlive the view by default.
    func navigate(_ action: @escaping @MainActor () async -> Void) {
        guard historyNavigation == nil else { return }
        historyNavigation = Task { @MainActor [weak self] in
            guard !Task.isCancelled else { return }
            await action()
            if !Task.isCancelled { self?.historyNavigation = nil }
        }
    }

    func page(
        _ load: @escaping () async -> String?, proxy: ScrollViewProxy, anchor: UnitPoint,
        readingHistoryChanged: @escaping (Bool) -> Void
    ) {
        navigate { [weak self] in
            self?.follow(false, readingHistoryChanged)
            self?.pageAnchorPending = true
            // The wheel can move in the same pass that inserts rows. Observe
            // that gesture directly while this page is in flight.
            let gesture = self?.marker?.enclosingScrollView.map { view in
                NotificationCenter.default.publisher(for: NSScrollView.didLiveScrollNotification, object: view)
                    .sink { [weak self] _ in self?.discardPageAnchor() }
            }
            defer {
                gesture?.cancel()
                if !Task.isCancelled { self?.discardPageAnchor() }
            }
            guard let id = await load() else { return }
            await Task.yield()
            guard !Task.isCancelled, self?.pageAnchorPending == true else { return }
            proxy.scrollTo(id, anchor: anchor)
        }
    }

    func discardPageAnchor() { pageAnchorPending = false }

    func disappear() {
        discardPageAnchor()
        historyNavigation?.cancel()
        historyNavigation = nil
        cancelPendingScroll()
    }

    private func cancelPendingScroll() {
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

/// Only snapshot the external values rendered by this row. A newly decoded
/// thumbnail or a pending proposal must not rebuild neighboring messages.
struct AgentChatTimelineRowState: Equatable {
    var name: String?
    var avatar: Data?
    var mentions: [String] = []
    var thumbnails: [AgentMessageAttachmentThumbnail] = []
    var teamName: String?
    var isActing = false

    static func message(
        _ message: ProjectAgentMessage, profiles: [String: LocalAgentProfile],
        thumbnails: [String: AgentMessageAttachmentThumbnail]
    ) -> Self {
        let sender = profiles[message.senderID]?.draft
        return .init(
            name: sender?.name, avatar: sender?.avatarData,
            mentions: message.mentionedAgentIDs.compactMap { profiles[$0]?.draft.name },
            thumbnails: message.attachmentItems.compactMap { thumbnails[$0.id] }
        )
    }
}

/// A conversation owns its row actions for the lifetime of the timeline. Keep
/// the builder behind the equality check so parent updates skip Markdown setup.
private struct AgentChatTimelineRow<Item: Equatable & Sendable, Content: View>: View, Equatable {
    let item: Item
    let state: AgentChatTimelineRowState
    let content: (Item) -> Content

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.item == rhs.item && lhs.state == rhs.state
    }

    var body: some View { content(item) }
}

/// The shared timeline for team rooms and direct conversations. The loaded page is intentionally
/// bounded. LazyVStack is the system virtualization layer: it gives every visible message its
/// natural height without estimated AppKit rows or layout-time geometry feedback.
struct AgentChatTimelineView<Item: Identifiable & Equatable & Sendable, RowContent: View, EmptyContent: View>: View
where Item.ID == String {
    let items: [Item]
    let hasOlderItems: Bool
    let isLoadingOlderItems: Bool
    let scrollToLatestRequest: Int
    var latestMessageID: String? = nil
    var rowState: (Item) -> AgentChatTimelineRowState = { _ in .init() }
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
                        AgentChatTimelineRow(item: item, state: rowState(item), content: rowContent)
                            .equatable()
                            .id(item.id)
                    }
                    if hasNewerItems {
                        HStack(spacing: 18) {
                            Spacer()
                            Button("加载后续消息") {
                                scroll.page(loadNewerItems, proxy: proxy, anchor: .bottom,
                                            readingHistoryChanged: readingHistoryChanged)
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
            .environment(\.agentChatWillExpandMessage, AgentChatExpansionAction(timeline: ObjectIdentifier(scroll)) {
                scroll.discardPageAnchor()
                scroll.follow(false, readingHistoryChanged)
            })
            .overlay(alignment: .bottomTrailing) {
                if hasNewerItems {
                    Button("回到最新", systemImage: "arrow.down.to.line") {
                        scroll.navigate { await returnToLatest() }
                    }
                    .disabled(isLoadingOlderItems)
                    .padding(12)
                }
            }
            .onDisappear { scroll.disappear() }
            .onChange(of: hasNewerItems) {
                if hasNewerItems { scroll.follow(false, readingHistoryChanged) }
            }
            .onChange(of: [items.last?.id, latestMessageID]) {
                if !hasNewerItems { scroll.requestBottom() }
            }
            .onChange(of: scrollToLatestRequest) {
                scroll.discardPageAnchor()
                scroll.follow(true, readingHistoryChanged)
                scroll.requestBottom()
            }
        }
    }

    private func loadOlderButton(proxy: ScrollViewProxy) -> some View {
        HStack {
            Spacer()
            Button {
                scroll.page(loadOlderItems, proxy: proxy, anchor: .top,
                            readingHistoryChanged: readingHistoryChanged)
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
