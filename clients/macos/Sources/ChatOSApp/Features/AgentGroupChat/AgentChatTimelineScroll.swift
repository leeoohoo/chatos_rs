import AppKit
import ChatOSCore
import Combine
import SwiftUI

private enum AgentChatTimelineViewConstants {
    static let rowSpacing: CGFloat = 16
}

/// A missing boundary means the window was replaced or was showing a
/// detached page. Only an append to a known tail contributes to the count.
struct AgentChatArrivals {
    private(set) var count = 0

    mutating func record<Item: Identifiable>(
        _ items: [Item], after previousID: String?, isMessage: (Item) -> Bool
    ) where Item.ID == String {
        if let previousID, let boundary = items.lastIndex(where: { $0.id == previousID }) {
            count += items.suffix(from: boundary + 1).count(where: isMessage)
        } else {
            count = 0
        }
    }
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
private final class AgentChatTimelineScroll: ObservableObject {
    weak var marker: NSView?
    private var lastLayout: AgentChatTimelineLayout?
    private var followsLatest = true
    private var pendingScroll: Task<Void, Never>?
    private var historyNavigation: Task<Void, Never>?
    private var pageAnchorPending = false
    private var pendingIndicator: Task<Void, Never>?
    private var arrivals = AgentChatArrivals()
    @Published private(set) var latestButtonCount: Int?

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
        arrivals = AgentChatArrivals()
        updateIndicator()
        readingHistoryChanged(!value)
    }

    // Only the floating button observes this value. Never publish during
    // geometry observation or on every wheel tick.
    private func updateIndicator() {
        guard pendingIndicator == nil else { return }
        pendingIndicator = Task { @MainActor [weak self] in
            guard let self, !Task.isCancelled else { return }
            self.pendingIndicator = nil
            let count = self.followsLatest ? nil : self.arrivals.count
            if self.latestButtonCount != count { self.latestButtonCount = count }
        }
    }

    func messagesChanged<Item: Identifiable>(
        _ items: [Item], after previousID: String?, isMessage: (Item) -> Bool
    ) where Item.ID == String {
        guard !followsLatest else { return }
        arrivals.record(items, after: previousID, isMessage: isMessage)
        updateIndicator()
    }

    func jumpToBottom(_ readingHistoryChanged: (Bool) -> Void) {
        discardPageAnchor()
        follow(true, readingHistoryChanged)
        requestBottom()
    }

    func requestBottom() {
        guard followsLatest else { return }
        schedule { view in
            guard let document = view.documentView else { return nil }
            return max(0, document.bounds.maxY - view.documentVisibleRect.height)
        }
    }

    func willToggle(_ change: AgentChatExpansionAction.Change, readingHistoryChanged: (Bool) -> Void) {
        discardPageAnchor()
        switch change {
        case .expand:
            cancelPendingScroll()
            follow(false, readingHistoryChanged)
        case .collapse(let removedHeight):
            // Move within the still-mounted reply on the button action. Once
            // it shrinks, a lazy stack can evict it before an ID-based scroll.
            guard !followsLatest, removedHeight > 0, let view = marker?.enclosingScrollView else { return }
            cancelPendingScroll()
            move(view, to: max(0, view.documentVisibleRect.minY - removedHeight))
        }
    }

    private func move(_ view: NSScrollView, to y: CGFloat) {
        guard abs(view.documentVisibleRect.minY - y) > 0.5 else { return }
        view.contentView.scroll(to: NSPoint(x: view.contentView.bounds.minX, y: y))
        view.reflectScrolledClipView(view.contentView)
    }

    private func schedule(_ target: @escaping @MainActor (NSScrollView) -> CGFloat?) {
        guard pendingScroll == nil else { return }
        // A send, its message insertion and row reflows need only one correction.
        pendingScroll = Task { @MainActor [weak self] in
            guard let self, !Task.isCancelled else { return }
            self.pendingScroll = nil
            guard let view = self.marker?.enclosingScrollView, let y = target(view) else { return }
            self.move(view, to: y)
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
        pendingIndicator?.cancel()
        pendingIndicator = nil
        cancelPendingScroll()
    }

    private func cancelPendingScroll() {
        pendingScroll?.cancel()
        pendingScroll = nil
    }
}

private struct AgentChatLatestButton: View {
    @ObservedObject var scroll: AgentChatTimelineScroll
    let hasNewerItems: Bool
    let action: () -> Void
    @Environment(\.chatLanguage) private var language

    var body: some View {
        if hasNewerItems || scroll.latestButtonCount != nil {
            let count = hasNewerItems ? 0 : scroll.latestButtonCount ?? 0
            let title = count > 0
                ? language.localized("\(count) 条新消息", english: count == 1 ? "1 new message" : "\(count) new messages")
                : language.localized("回到最新", english: "Jump to Latest")
            Button(title, systemImage: "arrow.down.to.line", action: action)
                .accessibilityLabel(title)
                .padding(12)
        }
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
    var isMessage: (Item) -> Bool = { _ in true }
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
            .environment(\.agentChatExpansion, AgentChatExpansionAction(timeline: ObjectIdentifier(scroll)) {
                scroll.willToggle($0, readingHistoryChanged: readingHistoryChanged)
            })
            .overlay(alignment: .bottomTrailing) {
                AgentChatLatestButton(scroll: scroll, hasNewerItems: hasNewerItems) {
                    if hasNewerItems {
                        scroll.navigate { await returnToLatest() }
                    } else {
                        scroll.jumpToBottom(readingHistoryChanged)
                    }
                }
                .disabled(isLoadingOlderItems)
            }
            .onDisappear { scroll.disappear() }
            .onChange(of: hasNewerItems) {
                if hasNewerItems { scroll.follow(false, readingHistoryChanged) }
            }
            .onChange(of: items.last?.id) {
                if !hasNewerItems { scroll.requestBottom() }
            }
            .onChange(of: hasNewerItems ? nil : items.last(where: isMessage)?.id) { previous, current in
                guard current != nil else { return }
                scroll.messagesChanged(items, after: previous, isMessage: isMessage)
                scroll.requestBottom()
            }
            .onChange(of: scrollToLatestRequest) {
                scroll.jumpToBottom(readingHistoryChanged)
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
