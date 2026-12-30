import ChatOSConnector
import ChatOSCore
import Foundation

enum AgentDirectTimelineItem: Identifiable, Equatable {
    case message(ProjectAgentMessage)
    case agentProposal(LocalAgentCreationProposal)
    case teamProposal(LocalAgentTeamCreationProposal)
    case membershipProposal(LocalAgentMembershipProposal)

    var id: String {
        switch self {
        case let .message(value): "message:\(value.id)"
        case let .agentProposal(value): "agent-proposal:\(value.id)"
        case let .teamProposal(value): "team-proposal:\(value.id)"
        case let .membershipProposal(value): "membership-proposal:\(value.id)"
        }
    }

    var createdAtUnixMs: Int64 {
        switch self {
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

extension AgentDirectTimelineItem {
    /// Direct chat pages already exclude task receipts and are chronologically ordered.
    static func timeline(messages: [ProjectAgentMessage], proposals: [Self]) -> [Self] {
        guard !proposals.isEmpty else { return messages.map(Self.message) }
        var remaining = timeline(proposals)[...]
        var result: [Self] = []
        result.reserveCapacity(messages.count + proposals.count)
        for message in messages {
            let item = Self.message(message)
            while let next = remaining.first, (next.createdAtUnixMs, next.id) < (item.createdAtUnixMs, item.id) {
                result.append(remaining.removeFirst())
            }
            result.append(item)
        }
        result.append(contentsOf: remaining)
        return result
    }

    static func timeline(_ items: [Self]) -> [Self] {
        items.filter {
            if case let .message(message) = $0 { return DirectTaskNotice(message) == nil }
            return true
        }.sorted { ($0.createdAtUnixMs, $0.id) < ($1.createdAtUnixMs, $1.id) }
    }

    func containsMessage(_ id: String) -> Bool {
        if case let .message(message) = self { return message.id == id }
        return false
    }
}
