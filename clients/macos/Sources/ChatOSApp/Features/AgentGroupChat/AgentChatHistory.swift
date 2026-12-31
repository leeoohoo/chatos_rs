import ChatOSConnector
import ChatOSCore

/// A bounded, contiguous range of a conversation. Cursors are always the
/// retained edge rows, so evicting a row never makes it unreachable.
enum AgentChatHistory {
    static let maximumMessages = 300

    struct Edges: Equatable {
        var older = false
        var newer = false
    }

    enum Direction { case older, newer }

    struct Source: Equatable, Sendable {
        let owner: String
        let room: String
        let direct: Bool
        private var pageSize: Int { direct ? 20 : 50 }

        func recent(store: PostgresAgentGroupChatStore, through last: ProjectAgentMessage?,
                    detached: Bool) async throws -> ProjectAgentMessagePage? {
            guard !detached else { return nil }
            try Task.checkCancellation()
            return try await store.recentTimelinePage(
                ownerUserID: owner, roomID: room, through: last, limit: pageSize,
                excludingTaskReceipts: direct, maximumMessages: maximumMessages
            )
        }

        func page(store: PostgresAgentGroupChatStore, direction: Direction, anchor: String) async throws -> ProjectAgentMessagePage {
            switch direction {
            case .older:
                try await store.pageRecentMessages(ownerUserID: owner, roomID: room, beforeMessageID: anchor,
                                                   limit: pageSize, excludingTaskReceipts: direct)
            case .newer:
                try await store.pageMessages(ownerUserID: owner, roomID: room, afterMessageID: anchor,
                                            limit: pageSize, excludingTaskReceipts: direct)
            }
        }

        func thumbnails(store: PostgresAgentGroupChatStore, messages: [ProjectAgentMessage],
                        cached: [String: AgentMessageAttachmentThumbnail]) async throws -> [String: AgentMessageAttachmentThumbnail] {
            try Task.checkCancellation()
            let plan = AgentAttachmentThumbnailCachePolicy.loadPlan(messages: messages)
            let retained = AgentAttachmentThumbnailCachePolicy.retainedThumbnails(cached, for: plan)
            let loaded = try await AgentMessageAttachmentThumbnailLoader.load(
                requests: AgentAttachmentThumbnailCachePolicy.missingRequests(in: plan, cachedThumbnailsByID: retained),
                roomID: room, ownerUserID: owner, store: store,
                maximumMemoryCost: AgentAttachmentThumbnailCachePolicy.remainingMemoryCost(after: retained)
            )
            return retained.merging(loaded) { _, new in new }
        }
    }

    static func merge(
        _ current: [ProjectAgentMessage],
        with incoming: [ProjectAgentMessage]
    ) -> [ProjectAgentMessage] {
        // The store returns unique rows ordered by an immutable (time, ID) key.
        // Keep old pages untouched when refreshing the tail or prepending history.
        guard let first = incoming.first, let last = incoming.last else { return current }
        guard let oldest = current.first, let newest = current.last else { return incoming }
        if current.suffix(incoming.count).elementsEqual(incoming) { return current }
        if precedes(last, oldest) { return incoming + current }
        if precedes(newest, first) { return current + incoming }

        var low = 0
        var high = current.count
        while low < high {
            let mid = low + (high - low) / 2
            if precedes(current[mid], first) { low = mid + 1 } else { high = mid }
        }
        var result: [ProjectAgentMessage] = []
        result.reserveCapacity(max(current.count, low + incoming.count))
        result.append(contentsOf: current.prefix(low))
        for message in incoming {
            while low < current.count && precedes(current[low], message) {
                result.append(current[low])
                low += 1
            }
            if low < current.count && current[low].id == message.id { low += 1 }
            result.append(message)
        }
        result.append(contentsOf: current[low...])
        return result
    }

    private static func precedes(_ lhs: ProjectAgentMessage, _ rhs: ProjectAgentMessage) -> Bool {
        (lhs.createdAtUnixMs, lhs.id) < (rhs.createdAtUnixMs, rhs.id)
    }
}

/// Coalesce concurrent refreshes without dropping a write that lands during
/// a read. Only the caller that starts a read owns its cancellation.
@MainActor
final class AgentChatSnapshotLoader {
    private var task: Task<Void, Never>?
    private var revision = 0
    private(set) var reloadRequested = false
    var isLoading: Bool { task != nil }

    func cancel() {
        revision &+= 1
        task?.cancel()
    }

    @discardableResult
    func load(_ read: @escaping @MainActor () async -> Void) async -> Bool {
        guard !Task.isCancelled else { return false }
        let start = revision
        while let task {
            if !task.isCancelled { reloadRequested = true }
            await task.value
            // Waiters from the previous appearance must not restart a cancelled
            // read. A returning tab may still see that same read unwinding.
            guard !Task.isCancelled, revision == start else { return false }
            if !task.isCancelled { return true }
        }
        let next = Task { @MainActor in
            defer { self.task = nil }
            while !Task.isCancelled {
                self.reloadRequested = false
                await read()
                if !self.reloadRequested { break }
            }
        }
        task = next
        await withTaskCancellationHandler {
            await next.value
        } onCancel: {
            next.cancel()
        }
        return !Task.isCancelled && !next.isCancelled && revision == start
    }
}

@MainActor
protocol AgentChatHistoryHost: AnyObject {
    var historySource: AgentChatHistory.Source? { get }
    var messages: [ProjectAgentMessage] { get set }
    var historyEdges: AgentChatHistory.Edges { get set }
    var isLoadingHistory: Bool { get set }
    var readingHistory: Bool { get set }
    var historyRevision: Int { get set }
    var historyThumbnailTask: Task<Void, Never>? { get set }
    var scrollToLatestRequest: Int { get set }
    var attachmentThumbnailsByID: [String: AgentMessageAttachmentThumbnail] { get set }
    var errorMessage: String? { get set }
    func resolveStore() async throws -> PostgresAgentGroupChatStore
    func load() async
}

extension AgentChatHistoryHost {
    var hasOlderMessages: Bool { historyEdges.older }
    var hasNewerMessages: Bool { historyEdges.newer }

    func applyRecent(_ page: ProjectAgentMessagePage?, replacing: Bool = false) {
        if replacing || messages.isEmpty {
            applyWindow(page?.messages ?? [], edges: .init(older: page?.hasMore == true))
            return
        }
        guard let page, !hasNewerMessages else { return }
        let merged = AgentChatHistory.merge(messages, with: page.messages)
        if merged.count > AgentChatHistory.maximumMessages {
            if readingHistory || isLoadingHistory {
                // Never evict the row under the reader. Newer pages remain available.
                historyEdges.newer = true
            } else {
                applyWindow(Array(merged.suffix(AgentChatHistory.maximumMessages)), edges: .init(older: true))
            }
        } else {
            applyWindow(merged, edges: historyEdges)
        }
    }

    private func applyWindow(_ rows: [ProjectAgentMessage], edges: AgentChatHistory.Edges) {
        if messages != rows { messages = rows }
        if historyEdges != edges { historyEdges = edges }
    }

    @discardableResult
    func loadOlderMessages() async -> String? { await loadPage(.older) }

    @discardableResult
    func loadNewerMessages() async -> String? { await loadPage(.newer) }

    private func loadPage(_ direction: AgentChatHistory.Direction) async -> String? {
        let older = direction == .older
        guard !Task.isCancelled, !isLoadingHistory, let source = historySource, older ? hasOlderMessages : hasNewerMessages,
              let anchor = older ? messages.first?.id : messages.last?.id else { return nil }
        let revision = historyRevision
        isLoadingHistory = true
        defer { if historyRevision == revision { isLoadingHistory = false } }
        do {
            let store = try await resolveStore()
            try Task.checkCancellation()
            let page = try await source.page(store: store, direction: direction, anchor: anchor)
            guard !Task.isCancelled, historySource == source, historyRevision == revision,
                  anchor == (older ? messages.first?.id : messages.last?.id) else { return nil }
            let merged = AgentChatHistory.merge(messages, with: page.messages)
            let limit = AgentChatHistory.maximumMessages
            let overflow = merged.count > limit
            let edges = AgentChatHistory.Edges(
                older: older ? page.hasMore : (hasOlderMessages || overflow),
                newer: older ? (hasNewerMessages || overflow) : page.hasMore
            )
            let rows = older ? Array(merged.prefix(limit)) : Array(merged.suffix(limit))
            applyWindow(rows, edges: edges)
            // Restore the visible message as soon as its page is available.
            // Image I/O must never delay positioning or lock the page buttons.
            loadHistoryThumbnails(store: store, source: source, rows: rows)
            return anchor
        } catch {
            if !Task.isCancelled, historySource == source, historyRevision == revision { errorMessage = error.localizedDescription }
            return nil
        }
    }

    private func loadHistoryThumbnails(
        store: PostgresAgentGroupChatStore, source: AgentChatHistory.Source, rows: [ProjectAgentMessage]
    ) {
        cancelHistoryThumbnails()
        let cached = attachmentThumbnailsByID
        guard !cached.isEmpty || rows.contains(where: { $0.attachmentItems.contains { $0.kind == .image } })
        else { return }
        historyThumbnailTask = Task { [weak self] in
            defer { if !Task.isCancelled { self?.historyThumbnailTask = nil } }
            do {
                let thumbnails = try await source.thumbnails(store: store, messages: rows, cached: cached)
                guard !Task.isCancelled, let self, historySource == source, messages == rows,
                      attachmentThumbnailsByID != thumbnails else { return }
                attachmentThumbnailsByID = thumbnails
            } catch {
                guard !Task.isCancelled, let self, historySource == source, messages == rows else { return }
                errorMessage = error.localizedDescription
            }
        }
    }

    func cancelHistoryThumbnails() {
        historyThumbnailTask?.cancel()
        historyThumbnailTask = nil
    }

    func resetHistoryNavigation() {
        cancelHistoryThumbnails()
        historyRevision &+= 1
        readingHistory = false
        if isLoadingHistory { isLoadingHistory = false }
    }

    func returnToLatest() async {
        guard !Task.isCancelled else { return }
        let source = historySource
        // Sending takes precedence over a pending history read. An older read
        // must not keep the window detached or clear a newer read's busy state.
        resetHistoryNavigation()
        let revision = historyRevision
        if hasNewerMessages {
            // The next bounded refresh replaces a detached window atomically.
            do {
                guard let source else { return }
                let store = try await resolveStore()
                try Task.checkCancellation()
                let page = try await source.recent(store: store, through: nil, detached: false)
                guard !Task.isCancelled, historySource == source, historyRevision == revision else { return }
                applyRecent(page, replacing: true)
            } catch {
                if !Task.isCancelled, historySource == source, historyRevision == revision { errorMessage = error.localizedDescription }
                return
            }
        }
        await load()
        if !Task.isCancelled, historySource == source, historyRevision == revision { scrollToLatestRequest &+= 1 }
    }
}
