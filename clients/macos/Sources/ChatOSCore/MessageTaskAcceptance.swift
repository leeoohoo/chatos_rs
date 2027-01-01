import Foundation

/// Presentation only: never changes scheduling, dependency gates, or Task status.
public enum MessageTaskResultDisposition: String, Sendable, Equatable {
    case executionFailed, blocked
}

/// One presentation truth for Task graph nodes, details, Run inspectors and
/// callback UI. Scheduling continues to use the durable Task lifecycle and the
/// internal result gate independently.
public enum MessageTaskPresentationStatus: String, Sendable, Equatable, Hashable {
    case waiting
    case running
    case completed
    case executionFailed = "execution_failed"
    case resultBlocked = "result_blocked"
    case dependencyBlocked = "dependency_blocked"
    case blocked
    case evidenceIncomplete = "evidence_incomplete"
    case acceptanceFailed = "acceptance_failed"
    case acceptancePassed = "acceptance_passed"
    case cancelled
    case reviewingFollowup = "reviewing_followup"
    case waitingConfirmation = "waiting_confirmation"
    case unknown
}

public struct MessageTaskAcceptanceProgress: Decodable, Sendable, Equatable {
    public let checks: [MessageTaskAcceptanceReport.Check]
    public let passed: Int
    public let applicable: Int
}

public struct MessageTaskAcceptanceReport: Decodable, Sendable, Equatable {
    public struct Check: Decodable, Sendable, Equatable {
        public let criterionIndex: Int
        public let status: AgentExecutionAcceptanceStatus
        public let evidence: String

        public init(
            criterionIndex: Int,
            status: AgentExecutionAcceptanceStatus,
            evidence: String
        ) {
            self.criterionIndex = criterionIndex
            self.status = status
            self.evidence = evidence
        }

        public init(from decoder: Decoder) throws {
            let fields = try decoder.container(keyedBy: CodingKeys.self)
            criterionIndex = try fields.decode(Int.self, forKey: .criterionIndex)
            status = try fields.decode(AgentExecutionAcceptanceStatus.self, forKey: .status)
            evidence = try fields.decodeIfPresent(String.self, forKey: .evidence) ?? ""
        }

        enum CodingKeys: String, CodingKey {
            case criterionIndex = "criterion_index", status, evidence
        }
    }
    public let resultStatus: String
    public let reason: String
    public let checks: [Check]
    public let withoutExplicitCriteria: Bool
    enum CodingKeys: String, CodingKey {
        case resultStatus = "result_status", status, reason, checks = "acceptance_checks"
        case withoutExplicitCriteria = "acceptance_without_criteria"
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        resultStatus = try container.decodeIfPresent(String.self, forKey: .resultStatus)
            ?? container.decode(String.self, forKey: .status)
        reason = (try? container.decode(String.self, forKey: .reason)) ?? ""
        checks = (try? container.decode([Check].self, forKey: .checks)) ?? []
        withoutExplicitCriteria = (try? container.decode(Bool.self, forKey: .withoutExplicitCriteria)) == true
    }

    /// Compatibility name for older call sites and persisted payloads. This is
    /// the internal result/dependency gate, never execution status.
    public var status: String { resultStatus }

    public static func decode(json: String?) -> Self? {
        guard let data = json?.data(using: .utf8),
              let report = try? JSONDecoder().decode(Self.self, from: data),
              ["succeeded", "failed", "blocked"].contains(report.resultStatus)
        else { return nil }
        return report
    }

    public var disposition: MessageTaskResultDisposition? {
        switch resultStatus {
        case "blocked": .blocked
        case "failed": .executionFailed
        default: nil
        }
    }
}

public extension MessageTask {
    var resultDisposition: MessageTaskResultDisposition? {
        let runtimeStatus = lastRun?.status?.lowercased()
        if ["failed", "error"].contains(runtimeStatus ?? "") { return .executionFailed }
        guard runtimeStatus == "succeeded" else { return nil }
        return lastRun?.acceptanceReport?.disposition
    }

    var dependencyBlockingPrerequisites: [MessageTaskReference] {
        prerequisiteTasks.filter(\.blocksDependentExecution)
    }

    var wasPreventedFromStartingByPrerequisite: Bool {
        normalizedStatus == "blocked"
            && lastRunID == nil
            && !prerequisiteTaskIDs.isEmpty
    }

    var canCancelExecution: Bool {
        hostPresentation?.canCancel ?? isActive
    }

    var canRetryExecution: Bool {
        if let hostPresentation { return hostPresentation.canRetry }
        return !wasPreventedFromStartingByPrerequisite
            && ["blocked", "failed", "error", "execution_failed"].contains(normalizedStatus)
    }

    var presentationStatus: MessageTaskPresentationStatus {
        // A project lock overrides the title and color only.
        if let hostPresentation, hostPresentation.status != "waiting_project_lock" {
            let projected = MessageTaskPresentationStatus(taskStatus: hostPresentation.status)
            if projected != .unknown { return projected }
        }
        if let disposition = resultDisposition {
            return switch disposition {
            case .executionFailed: .executionFailed
            case .blocked: .resultBlocked
            }
        }
        if wasPreventedFromStartingByPrerequisite { return .dependencyBlocked }
        return MessageTaskPresentationStatus(taskStatus: normalizedStatus)
    }
}

public extension MessageTaskReference {
    var blocksDependentExecution: Bool {
        let lifecycle = status?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if ["failed", "error", "execution_failed", "blocked", "cancelled", "canceled", "stopped"]
            .contains(lifecycle ?? "") { return true }
        guard let result = resultStatus?
            .trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !result.isEmpty else { return false }
        return result != "succeeded"
    }
}

public extension MessageTaskPresentationStatus {
    init(taskStatus: String?) {
        switch taskStatus?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "pending", "ready", "queued": self = .waiting
        case "running", "processing", "in_progress", "doing", "executing": self = .running
        case "completed", "succeeded", "success", "done": self = .completed
        case "failed", "error", "execution_failed": self = .executionFailed
        case "result_blocked": self = .resultBlocked
        case "dependency_blocked", "dependency_delivery_blocked": self = .dependencyBlocked
        case "blocked": self = .blocked
        case "evidence_incomplete": self = .evidenceIncomplete
        case "acceptance_failed": self = .acceptanceFailed
        case "acceptance_passed": self = .acceptancePassed
        case "cancelled", "canceled", "stopped": self = .cancelled
        case "reviewing_followup": self = .reviewingFollowup
        case "waiting_confirmation": self = .waitingConfirmation
        default: self = .unknown
        }
    }
}
