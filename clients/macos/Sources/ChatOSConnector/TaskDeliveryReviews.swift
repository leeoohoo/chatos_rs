import ChatOSCore
import Foundation

struct TaskMessageLocation: Decodable, Sendable {
    let user_message_id, turn_id: String
    let is_project: Bool
}

struct HostTaskReview: Decodable, Sendable {
    let id, task_version, created_at_unix_ms: Int64
    let task_id, note: String
    let approved: Bool
    let message_id: String?
}

extension ProjectDelivery {
    /// Historical desktop decisions remain in the original store. A phone
    /// message backfilled by the Host must not invalidate a later decision twice.
    mutating func appendHostReviews(_ rows: [HostTaskReview]) throws {
        let existing = Set(reviews.map(\.basis))
        for row in rows {
            guard id == "task:" + row.task_id, row.id > reviewHead else {
                throw NativeLocalAgentHostError.invalidResponse
            }
            reviewHead = row.id
            let basis = row.message_id.map { "wechat:" + $0 } ?? "\(row.task_version)|"
            if row.message_id != nil, existing.contains(basis) { continue }
            reviews.append(.init(sequence: reviews.count + 1, approved: row.approved,
                                 note: row.note, timestamp: row.created_at_unix_ms, basis: basis))
        }
    }
}

extension NativeLocalAgentMessageTaskGraphService {
    func locateTaskMessage(owner: String, conversation: String, message: String) async throws -> TaskMessageLocation {
        struct Response: Decodable, Sendable {
            let type: String
            let location: TaskMessageLocation
        }
        guard try requireOwner() == owner else { throw AgentGroupChatError.permissionDenied }
        let generation = ownerGeneration
        let result: Response
        do {
            result = try await client.host.request([
                "type": "locate_task_message", "owner_user_id": owner,
                "conversation_id": conversation, "message_id": message
            ])
        } catch NativeLocalAgentHostError.hostError("not_found", _, _) {
            throw NativeCompanionRelayError.conversationResourceNotFound
        }
        guard generation == ownerGeneration, result.type == "task_message_location",
              !result.location.turn_id.isEmpty, !result.location.user_message_id.isEmpty else {
            throw NativeLocalAgentHostError.invalidResponse
        }
        return result.location
    }

    public func applyingTaskReviews(
        owner: String, project: String, items: [ProjectDelivery]
    ) async throws -> [ProjectDelivery] {
        struct Query: Encodable, Sendable {
            let type = "list_task_reviews"
            let owner_user_id, project_id: String
            let task_ids: [String]
            let after_id: Int64
        }
        struct Page: Decodable, Sendable {
            let reviews: [HostTaskReview]
            let next_after_id: Int64?
        }
        struct Response: Decodable, Sendable {
            let type: String
            let page: Page
        }
        guard try requireOwner() == owner,
              items.allSatisfy({ $0.owner == owner && $0.project == project && $0.id.hasPrefix("task:") })
        else { throw AgentGroupChatError.permissionDenied }
        let generation = ownerGeneration
        var updated = items
        for start in stride(from: 0, to: items.count, by: 256) {
            let range = start..<min(items.count, start + 256)
            let ids = items[range].map { String($0.id.dropFirst(5)) }
            let allowed = Set(ids)
            var after = items[range].map(\.reviewHead).min() ?? 0
            repeat {
                try Task.checkCancellation()
                let response: Response = try await client.host.request(Query(
                    owner_user_id: owner, project_id: project, task_ids: ids, after_id: after
                ))
                let page = response.page
                guard generation == ownerGeneration, response.type == "task_reviews",
                      page.reviews.allSatisfy({ allowed.contains($0.task_id) && $0.id > after }) else {
                    throw NativeLocalAgentHostError.invalidResponse
                }
                let grouped = Dictionary(grouping: page.reviews, by: \.task_id)
                for (index, id) in zip(range, ids) {
                    guard let rows = grouped[id] else { continue }
                    let head = updated[index].reviewHead
                    try updated[index].appendHostReviews(rows.filter { $0.id > head })
                }
                guard let next = page.next_after_id else { break }
                guard next > after, next == page.reviews.last?.id else {
                    throw NativeLocalAgentHostError.invalidResponse
                }
                after = next
            } while true
        }
        return updated
    }

    @discardableResult
    public func reviewTaskDelivery(_ item: ProjectDelivery, approve: Bool, note: String) async throws -> ProjectDelivery {
        struct Command: Encodable, Sendable {
            let type = "review_task_delivery"
            let owner_user_id, project_id, task_id: String
            let expected_version, expected_review_id: Int64
            let approved: Bool
            let note: String
        }
        struct Response: Decodable, Sendable {
            let type: String
            let review: HostTaskReview
        }
        let generation = ownerGeneration
        guard try requireOwner() == item.owner, item.id.hasPrefix("task:"),
              let version = Int64(item.version), item.execution != .cancelled,
              !approve || item.canApprove else { throw AgentGroupChatError.conflict }
        let current = try await currentDeliveryTask(item)
        let checks = current.lastRun?.acceptanceReport?.checks ?? current.acceptanceProgress
        guard generation == ownerGeneration,
              !approve || !checks.contains(where: { $0.status == .blocked || $0.status == .failed })
        else { throw AgentGroupChatError.conflict }
        let command = Command(
            owner_user_id: item.owner, project_id: item.project, task_id: String(item.id.dropFirst(5)),
            expected_version: version, expected_review_id: item.reviewHead, approved: approve,
            note: note.trimmingCharacters(in: .whitespacesAndNewlines)
        )
        let result: Response = try await client.host.request(command)
        guard generation == ownerGeneration, result.type == "task_delivery_reviewed",
              result.review.task_id == command.task_id, result.review.task_version == version,
              result.review.approved == approve, result.review.id > item.reviewHead else {
            throw NativeLocalAgentHostError.invalidResponse
        }
        var updated = item
        try updated.appendHostReviews([result.review])
        return updated
    }
}
