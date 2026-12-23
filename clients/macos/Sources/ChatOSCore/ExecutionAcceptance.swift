import Foundation

/// Canonical acceptance vocabulary for ordinary conversation Task reports.
/// Persisted wire values intentionally match Local Agent Host's task acceptance protocol.
public enum AgentExecutionAcceptanceStatus: String, Codable, Sendable, CaseIterable {
    case pending
    case inProgress = "in_progress"
    case passed
    case failed
    case notVerified = "not_verified"
    case blocked
    case notApplicable = "not_applicable"
}
