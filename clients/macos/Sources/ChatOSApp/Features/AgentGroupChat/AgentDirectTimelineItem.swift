import ChatOSConnector
import ChatOSCore
import Foundation

enum AgentDirectTimelineItem: Identifiable, Equatable {
    case message(ProjectAgentMessage)
    case task(AgentTaskUpdates)
    case agentProposal(LocalAgentCreationProposal)
    case teamProposal(LocalAgentTeamCreationProposal)
    case membershipProposal(LocalAgentMembershipProposal)

    var id: String {
        switch self {
        case let .task(group): group.latest.cardID
        case let .message(value): "message:\(value.id)"
        case let .agentProposal(value): "agent-proposal:\(value.id)"
        case let .teamProposal(value): "team-proposal:\(value.id)"
        case let .membershipProposal(value): "membership-proposal:\(value.id)"
        }
    }

    var createdAtUnixMs: Int64 {
        switch self {
        case let .task(group): (group.earlier.first ?? group.latest).createdAtUnixMs
        case let .message(value): value.createdAtUnixMs
        case let .agentProposal(value): value.createdAtUnixMs
        case let .teamProposal(value): value.createdAtUnixMs
        case let .membershipProposal(value): value.createdAtUnixMs
        }
    }
}

struct AgentTaskUpdates: Equatable {
    let latest: DirectTaskNotice
    let earlier: [DirectTaskNotice]

    var history: [DirectTaskNotice] {
        latest.kind == .progress ? earlier + [latest] : earlier
    }

    var headline: String {
        guard latest.kind == .progress, !latest.text.isEmpty else { return latest.title }
        return String(latest.text.prefix(while: { !$0.isNewline }))
    }
}

private extension DirectTaskNotice {
    var cardID: String {
        // A retry retains the dispatch. Neither its version nor the loaded page
        // of receipts should change SwiftUI identity or reset expansion.
        ["task", graphID, senderID, sourceID, sourceRunID, project?.id ?? ""].joined(separator: "\u{1f}")
    }
}

extension AgentDirectTimelineItem {
    static func timeline(_ items: [Self]) -> [Self] {
        var slots: [(item: Self, cardID: String?)] = []
        var receipts: [String: [DirectTaskNotice]] = [:]
        for item in items.sorted(by: { ($0.createdAtUnixMs, $0.id) < ($1.createdAtUnixMs, $1.id) }) {
            if case let .message(message) = item, let notice = DirectTaskNotice(message) {
                let key = notice.cardID
                if receipts[key] == nil { slots.append((item, key)) }
                receipts[key, default: []].append(notice)
                continue
            }
            // The dispatch acknowledgement can arrive just after the task starts.
            // Keep it above the card without moving unrelated conversation.
            if case let .message(reply) = item, let key = slots.last?.cardID,
               let batch = receipts[key], let start = batch.first, start.kind == .running,
               batch.last?.kind.isFinal == false,
               reply.senderKind == .agent, reply.senderID == start.senderID,
               reply.sourceRunID == start.sourceRunID, reply.replyToMessageID == start.sourceID,
               reply.causationID?.hasPrefix("agent-direct-graph-") != true {
                slots.insert((item, nil), at: slots.count - 1)
            } else {
                slots.append((item, nil))
            }
        }
        return slots.map { slot in
            guard let key = slot.cardID, var batch = receipts.removeValue(forKey: key),
                  let latest = batch.popLast() else { return slot.item }
            return .task(.init(latest: latest, earlier: batch))
        }
    }

    func containsMessage(_ id: String) -> Bool {
        switch self {
        case .message(let message): message.id == id
        case .task(let group): group.latest.id == id || group.earlier.contains { $0.id == id }
        default: false
        }
    }
}

/// Keep the live controls on the newest receipt for each task. Before the first
/// receipt (or when it is outside the loaded page), use the original activity card.
struct AgentDirectTaskPlacement {
    var byMessage: [String: LocalAgentDirectTaskActivity] = [:]
    var unattached: [LocalAgentDirectTaskActivity] = []

    init(items: [AgentDirectTimelineItem], tasks: [LocalAgentDirectTaskActivity]) {
        guard !tasks.isEmpty else { return }
        var latest: [String: DirectTaskNotice] = [:]
        for case let .task(group) in items { latest[group.latest.graphID] = group.latest }
        for task in tasks {
            guard let notice = latest[task.id], notice.sourceID == task.sourceMessageID else {
                unattached.append(task)
                continue
            }
            // The Host and transcript refresh independently. A transient mismatch
            // must not create a second card or restart a completed spinner.
            if notice.kind.isFinal == task.isTerminal { byMessage[notice.id] = task }
        }
    }
}
