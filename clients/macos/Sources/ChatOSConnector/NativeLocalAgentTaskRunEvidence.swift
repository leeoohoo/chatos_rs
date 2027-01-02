import ChatOSCore
import Foundation

struct NativeLocalAgentTaskRunEvidence: Decodable, Sendable {
    struct Entry: Decodable, Sendable {
        enum Kind: String, Decodable, Sendable {
            case append, replace, checkpoint
            case inspectionRequested = "inspection_requested"
        }

        let kind: Kind
        let createdAtUnixMs: Int64
        let heading: String?
        let content: String?

        private enum CodingKeys: String, CodingKey {
            case kind, heading, content
            case createdAtUnixMs = "created_at_unix_ms"
        }

        func text(using formatter: ISO8601DateFormatter) -> String? {
            let timestamp = formatter.string(from: Date(timeIntervalSince1970: Double(createdAtUnixMs) / 1_000))
            switch kind {
            case .replace:
                return content
            case .append:
                guard let content else { return nil }
                return "[\(timestamp)]" + (heading.map { " \($0)" } ?? "") + "\n" + content
            case .checkpoint, .inspectionRequested:
                let title = NSLocalizedString("终端状态已交回 Agent", comment: "Terminal inspection timeline heading")
                let detail = kind == .checkpoint
                    ? NSLocalizedString("后台进程仍在运行，已把当前状态交回 Agent 检查。", comment: "Automatic terminal inspection")
                    : NSLocalizedString("收到检查请求，已把后台进程状态交回 Agent。", comment: "Requested terminal inspection")
                return "[\(timestamp)] \(title)\n\(detail)"
            }
        }
    }

    let runID: String
    let taskID: String
    let processEntries: [Entry]
    let acceptance: MessageTaskAcceptanceProgress
    let capabilityUsage: LocalAgentJSONValue?
    let reviewError: String?
    let queuedContextRevision: Int64?
    let claimedContextRevision: Int64?

    private enum CodingKeys: String, CodingKey {
        case runID = "run_id"
        case taskID = "task_id"
        case processEntries = "process_entries"
        case acceptance
        case capabilityUsage = "capability_usage"
        case reviewError = "review_error"
        case queuedContextRevision = "queued_context_revision"
        case claimedContextRevision = "claimed_context_revision"
    }

    var processLog: String? {
        let formatter = ISO8601DateFormatter()
        let lines = processEntries.compactMap { $0.text(using: formatter) }
        return lines.isEmpty ? nil : lines.joined(separator: "\n\n")
    }
}
