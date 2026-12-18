import ChatOSCore
import Foundation
import Observation

@MainActor
@Observable
final class ConversationCoordinator {
    var projectConversation: ConversationSessionViewModel?
    var contactConversation: ConversationSessionViewModel?
    var preparation = ProjectConversationPreparationState()
    private(set) var historyStore = ConversationHistoryStore()

    @ObservationIgnored private(set) var sessions: [String: ConversationSessionViewModel] = [:]
    @ObservationIgnored private var recency = ConversationCacheRecency(capacity: 8)
    @ObservationIgnored private var preparations: [String: Task<Void, Never>] = [:]

    func session(
        _ id: String, protecting active: [String?],
        create: () -> ConversationSessionViewModel
    ) -> ConversationSessionViewModel {
        let session = sessions[id] ?? create()
        sessions[id] = session
        var protected = Set(active.compactMap { $0 })
        protected.insert(id)
        protected.formUnion(sessions.values.lazy.filter(\.isSending).map(\.sessionID))
        for stale in recency.touch(id, protected: protected) {
            sessions.removeValue(forKey: stale)?.deactivate()
        }
        return session
    }

    func remove(_ id: String) {
        sessions.removeValue(forKey: id)?.deactivate()
        recency.remove(id)
    }

    func deactivateAll() {
        sessions.values.forEach { $0.deactivate() }
        sessions.removeAll()
        recency.removeAll()
        cancelPreparations()
        projectConversation = nil
        contactConversation = nil
        // Outstanding responses still reference the previous account's actor.
        historyStore = ConversationHistoryStore()
    }

    func prepare(projectID: String, operation: @escaping @MainActor () async -> Void) {
        cancelPreparation(projectID: projectID)
        preparations[projectID] = Task { [weak self] in
            guard !Task.isCancelled else { return }
            await operation()
            if !Task.isCancelled { self?.preparations[projectID] = nil }
        }
    }

    func cancelPreparation(projectID: String) {
        preparations.removeValue(forKey: projectID)?.cancel()
    }

    func cancelPreparations() {
        preparations.values.forEach { $0.cancel() }
        preparations.removeAll()
        preparation.reset()
    }
}

struct ConversationCacheRecency: Equatable {
    let capacity: Int
    private(set) var sessionIDs: [String] = []

    init(capacity: Int) {
        self.capacity = max(1, capacity)
    }

    mutating func touch(
        _ sessionID: String,
        protected: Set<String> = []
    ) -> [String] {
        sessionIDs.removeAll { $0 == sessionID }
        sessionIDs.append(sessionID)
        var evicted: [String] = []
        while sessionIDs.count > capacity,
              let index = sessionIDs.firstIndex(where: { !protected.contains($0) }) {
            evicted.append(sessionIDs.remove(at: index))
        }
        return evicted
    }

    mutating func remove(_ sessionID: String) {
        sessionIDs.removeAll { $0 == sessionID }
    }

    mutating func removeAll() {
        sessionIDs.removeAll()
    }
}
