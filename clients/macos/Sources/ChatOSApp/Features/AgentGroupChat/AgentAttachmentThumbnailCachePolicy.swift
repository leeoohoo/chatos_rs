import ChatOSCore

struct AgentAttachmentThumbnailLoadRequest: Equatable {
    let messageID: String
    let attachment: ProjectAgentMessageAttachment
}

enum AgentAttachmentThumbnailCachePolicy {
    static let maximumPlannedSourceBytes = 48 * 1_024 * 1_024
    static let maximumCachedMemoryCost = 64 * 1_024 * 1_024
    static let maximumCachedCount = 16

    /// Selects the newest image attachments whose source files fit the bounded eager-I/O plan.
    /// The cache retains only downsampled pixels; compressed attachment bytes stay on disk.
    static func loadPlan(
        messages: [ProjectAgentMessage],
        maximumSourceBytes: Int = maximumPlannedSourceBytes,
        maximumCount: Int = maximumCachedCount
    ) -> [AgentAttachmentThumbnailLoadRequest] {
        guard maximumSourceBytes > 0, maximumCount > 0 else { return [] }

        var requests: [AgentAttachmentThumbnailLoadRequest] = []
        var selectedIDs: Set<String> = []
        var remainingSourceBytes = maximumSourceBytes

        for message in messages.reversed() {
            for attachment in message.attachmentItems where attachment.kind == .image {
                guard requests.count < maximumCount else { return requests }
                guard attachment.size > 0,
                      attachment.size <= remainingSourceBytes,
                      selectedIDs.insert(attachment.id).inserted else { continue }
                requests.append(.init(messageID: message.id, attachment: attachment))
                remainingSourceBytes -= attachment.size
            }
        }
        return requests
    }

    static func retainedThumbnails(
        _ thumbnailsByID: [String: AgentMessageAttachmentThumbnail],
        for plan: [AgentAttachmentThumbnailLoadRequest],
        maximumMemoryCost: Int = maximumCachedMemoryCost
    ) -> [String: AgentMessageAttachmentThumbnail] {
        guard maximumMemoryCost > 0 else { return [:] }
        var retained: [String: AgentMessageAttachmentThumbnail] = [:]
        retained.reserveCapacity(min(thumbnailsByID.count, plan.count))
        var remainingMemoryCost = maximumMemoryCost
        for request in plan {
            guard let thumbnail = thumbnailsByID[request.attachment.id],
                  thumbnail.identity == AgentMessageAttachmentThumbnail.identity(for: request.attachment),
                  thumbnail.memoryCost <= remainingMemoryCost else { continue }
            retained[request.attachment.id] = thumbnail
            remainingMemoryCost -= thumbnail.memoryCost
        }
        return retained
    }

    static func remainingMemoryCost(
        after thumbnailsByID: [String: AgentMessageAttachmentThumbnail],
        maximumMemoryCost: Int = maximumCachedMemoryCost
    ) -> Int {
        guard maximumMemoryCost > 0 else { return 0 }
        return max(0, maximumMemoryCost - thumbnailsByID.values.reduce(0) { partial, thumbnail in
            let (sum, overflow) = partial.addingReportingOverflow(thumbnail.memoryCost)
            return overflow ? Int.max : sum
        })
    }

    static func missingRequests(
        in plan: [AgentAttachmentThumbnailLoadRequest],
        cachedThumbnailsByID: [String: AgentMessageAttachmentThumbnail]
    ) -> [AgentAttachmentThumbnailLoadRequest] {
        plan.filter { cachedThumbnailsByID[$0.attachment.id] == nil }
    }
}

/// One conversation's recently viewed screenshots. The newest images have
/// priority and both sets share the same decoded-pixel budget.
@MainActor
final class AgentHistoryThumbnailCache {
    struct Key: Equatable {
        let owner: String
        let room: String
        let message: String
        let identity: String
    }

    private let limit: Int
    private var available: Int
    private var entries: [(key: Key, image: AgentMessageAttachmentThumbnail)] = []
    private(set) var cost = 0

    init(limit: Int = 16 * 1_024 * 1_024) {
        self.limit = limit
        available = limit
    }

    func reserveSpace(for recent: [String: AgentMessageAttachmentThumbnail]) {
        available = min(limit, AgentAttachmentThumbnailCachePolicy.remainingMemoryCost(after: recent))
        let promoted = Set(recent.values.map(\.identity))
        entries.removeAll { promoted.contains($0.image.identity) }
        cost = entries.reduce(0) { $0 + $1.image.memoryCost }
        trim()
    }

    func thumbnail(for key: Key) -> AgentMessageAttachmentThumbnail? {
        guard let index = entries.firstIndex(where: { $0.key == key }) else { return nil }
        let entry = entries.remove(at: index)
        entries.append(entry)
        return entry.image
    }

    func insert(_ image: AgentMessageAttachmentThumbnail, for key: Key) {
        guard key.identity == image.identity, image.memoryCost <= available else { return }
        if let index = entries.firstIndex(where: { $0.key == key }) {
            cost -= entries.remove(at: index).image.memoryCost
        }
        entries.append((key, image))
        cost += image.memoryCost
        trim()
    }

    private func trim() {
        while !entries.isEmpty && (entries.count > 32 || cost > available) {
            cost -= entries.removeFirst().image.memoryCost
        }
    }
}
