import Foundation

/// A private task callback is a durable receipt, not an utterance by the Agent.
/// Only interpret the publisher's envelope. Never rewrite ordinary Markdown.
public struct DirectTaskNotice: Identifiable, Equatable, Sendable {
    public enum Kind: String, Sendable {
        case running, progress, succeeded, failed, cancelled, blocked
        public var isFinal: Bool { self != .running && self != .progress }
    }

    public let id: String
    public let graphID: String
    public let kind: Kind
    public enum StateHint: Sendable { case retrying, userInput, review }
    public let stateHint: StateHint?
    public let title: String
    public let text: String
    package let summarizedFailure: Bool
    public let createdAtUnixMs: Int64
    public let project: ProjectAgentMessageProject?
    public let senderID: String
    public let sourceID: String
    public let sourceRunID: String

    public init?(_ message: ProjectAgentMessage) {
        guard message.senderKind == .agent, message.attachmentItems.isEmpty,
              let source = message.replyToMessageID, let sourceRun = message.sourceRunID,
              let key = message.causationID,
              let match = key.wholeMatch(of: /^(agent-direct-graph-[0-9a-f]{64})-(progress-[0-9]+|(?:running|succeeded|failed|cancelled|blocked)-v[0-9]+)$/),
              let status = match.2.split(separator: "-").first,
              let kind = Kind(rawValue: String(status)) else { return nil }
        let labels: [(String, StateHint?)] = switch kind {
        case .running: [("开始执行", nil), ("准备重试", .retrying)]
        case .progress: [("进度", nil)]
        case .succeeded: [("执行已结束", nil), ("已完成", nil)]
        case .failed: [("执行失败", nil)]
        case .cancelled: [("已取消", nil)]
        case .blocked: [("需要处理阻塞", nil), ("执行受阻", nil), ("等待回复", .userInput), ("需要复核", .review)]
        }
        let content = message.content
        guard content.hasPrefix("**"),
              let (marker, hint) = labels.compactMap({ label, hint in
                  content.range(of: " · \(label)**").map { ($0, hint) }
              }).min(by: { $0.0.lowerBound < $1.0.lowerBound }),
              marker.lowerBound > content.index(content.startIndex, offsetBy: 2) else { return nil }
        stateHint = hint
        let remainder = content[marker.upperBound...]
        guard remainder.isEmpty || remainder.hasPrefix("\n\n") else { return nil }
        let body = remainder.trimmingCharacters(in: .whitespacesAndNewlines)
        guard kind != .running || body.isEmpty else { return nil }
        id = message.id
        graphID = String(match.1)
        self.kind = kind
        title = String(content[..<marker.lowerBound].dropFirst(2))
        text = switch kind {
        case .progress: Self.cleanLegacyLog(body)
        case .failed, .blocked: ModelFailureSummary.detail(body)
        default: body
        }
        summarizedFailure = (kind == .failed || kind == .blocked) && text != body
        createdAtUnixMs = message.createdAtUnixMs
        project = message.selectedProjects?.first
        senderID = message.senderID
        sourceID = source
        sourceRunID = sourceRun
    }

    // Older clients embedded timestamps for each appended record in a tool batch.
    // Leave timestamps in code, prose and final reports alone.
    private static func cleanLegacyLog(_ body: String) -> String {
        let stamp = /^\[[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z\][ \n]/
        guard body.prefixMatch(of: stamp) != nil else { return body }
        return body.components(separatedBy: "\n\n").map { entry in
            guard let match = entry.prefixMatch(of: stamp) else { return entry }
            return String(entry[match.range.upperBound...])
        }.joined(separator: "\n\n")
    }
}
