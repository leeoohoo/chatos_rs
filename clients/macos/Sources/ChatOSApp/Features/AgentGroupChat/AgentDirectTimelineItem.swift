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
        case let .task(group): "message:\(group.latest.id)"
        case let .message(value): "message:\(value.id)"
        case let .agentProposal(value): "agent-proposal:\(value.id)"
        case let .teamProposal(value): "team-proposal:\(value.id)"
        case let .membershipProposal(value): "membership-proposal:\(value.id)"
        }
    }

    var createdAtUnixMs: Int64 {
        switch self {
        case let .task(group): group.latest.createdAtUnixMs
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

    var progress: [DirectTaskNotice] {
        (earlier + [latest]).filter { $0.kind == .progress }
    }

    var headline: String {
        guard latest.kind == .progress, !latest.text.isEmpty else { return latest.title }
        return String(latest.text.prefix(while: { !$0.isNewline }))
    }
}

extension AgentDirectTimelineItem {
    /// A task can start before the dispatching Agent sends its acknowledgement.
    /// Render that reply first and keep the open task batch for subsequent progress.
    /// Unrelated conversation, a different graph, or a retry still splits the batch.
    static func timeline(_ items: [Self]) -> [Self] {
        var output: [Self] = []
        var batch: [DirectTaskNotice] = []
        var sourceRun: String?
        func flush() {
            guard let latest = batch.popLast() else { return }
            output.append(.task(AgentTaskUpdates(latest: latest, earlier: batch)))
            batch = []
            sourceRun = nil
        }
        for item in items.sorted(by: { ($0.createdAtUnixMs, $0.id) < ($1.createdAtUnixMs, $1.id) }) {
            guard case let .message(message) = item, let notice = DirectTaskNotice(message) else {
                if case let .message(reply) = item,
                   let start = batch.first, start.kind == .running,
                   batch.last?.kind.isFinal == false,
                   reply.senderKind == .agent, reply.senderID == start.senderID,
                   reply.sourceRunID == sourceRun, reply.replyToMessageID == start.sourceID,
                   reply.causationID?.hasPrefix("agent-direct-graph-") != true {
                    output.append(item)
                    continue
                }
                flush()
                output.append(item)
                continue
            }
            if let last = batch.last, sourceRun != message.sourceRunID ||
                last.graphID != notice.graphID || last.senderID != notice.senderID ||
                last.sourceID != notice.sourceID || last.project?.id != notice.project?.id ||
                last.kind.isFinal || notice.kind == .running {
                flush()
            }
            sourceRun = message.sourceRunID
            batch.append(notice)
        }
        flush()
        return output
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
            if let notice = latest[task.id], notice.sourceID == task.sourceMessageID,
               notice.kind.isFinal == task.isTerminal {
                byMessage[notice.id] = task
            } else {
                unattached.append(task)
            }
        }
    }
}
