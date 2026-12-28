import ChatOSAgentRuntime
import ChatOSConnector
import ChatOSCore
import Foundation

/// A deliberately small projection of a Run for the task board. Keeping the full Run out of the
/// view tree avoids diffing megabytes of messages/events and parsing tool receipts during layout.
struct TeamTodoRunPresentation: Equatable, Sendable {
    let runID: UUID
    let status: AgentRunCheckpoint.Status
    let receiptCount: Int
    let committedPaths: [String]
    let latestAuthorizedRetryAtUnixMs: Int64?
    let waitingForUser: Bool

    static func presentationsByTodoID(
        runs: [LocalAgentGroupChatRun],
        deliveriesByRunID: [UUID: ProjectAgentDelivery]
    ) -> [String: TeamTodoRunPresentation] {
        ChatOSPerformanceSignpost.measure(.todoPresentationBuild) {
            var result: [String: TeamTodoRunPresentation] = [:]
            for run in runs {
                guard let delivery = deliveriesByRunID[run.id],
                      let todoID = delivery.todoID else { continue }
                guard result[todoID] == nil else { continue }
                result[todoID] = .init(run: run)
            }
            return result
        }
    }

    static func presentationsByTodoID(
        summaries: [LocalAgentTodoRunSummary]
    ) -> [String: TeamTodoRunPresentation] {
        ChatOSPerformanceSignpost.measure(.todoPresentationBuild) {
            Dictionary(uniqueKeysWithValues: summaries.map { summary in
                (summary.todoID, TeamTodoRunPresentation(summary: summary))
            })
        }
    }

    init(summary: LocalAgentTodoRunSummary) {
        runID = summary.runID
        status = summary.status
        receiptCount = summary.receiptCount
        committedPaths = summary.committedPaths
        latestAuthorizedRetryAtUnixMs = summary.latestAuthorizedRetryAtUnixMs
        waitingForUser = summary.waitingForUser
    }

    init(run: LocalAgentGroupChatRun) {
        runID = run.id
        status = run.checkpoint.status
        receiptCount = run.checkpoint.receipts.count
        waitingForUser = run.checkpoint.waitingForUser == true
        latestAuthorizedRetryAtUnixMs = run.events.lazy
            .filter { $0.kind == "retry_authorized" }
            .map(\.date.timeIntervalSince1970).max().map { Int64($0 * 1_000) }

        var paths: Set<String> = []
        for receipt in run.checkpoint.receipts.values where !receipt.isError {
            guard !Task.isCancelled else { break }
            guard let data = receipt.content.data(using: .utf8),
                  let value = try? JSONSerialization.jsonObject(with: data) else { continue }
            Self.collectCommittedPaths(from: value, into: &paths)
        }
        committedPaths = paths.sorted()
    }

    private static func collectCommittedPaths(from value: Any, into paths: inout Set<String>) {
        guard !Task.isCancelled else { return }
        if let object = value as? [String: Any] {
            if let committed = object["committed_paths"] as? [String] {
                paths.formUnion(committed)
            }
            for nested in object.values {
                guard !Task.isCancelled else { return }
                collectCommittedPaths(from: nested, into: &paths)
            }
        } else if let array = value as? [Any] {
            for nested in array {
                guard !Task.isCancelled else { return }
                collectCommittedPaths(from: nested, into: &paths)
            }
        }
    }
}

// Historical team records retain their original review and summary rules.
extension TeamTodoRunPresentation {
    nonisolated static func recoveredIssueIDs(
        dashboard: LocalAgentProjectDashboard,
        todoStatuses: [String: LocalAgentTodoStatus],
        runsByTodoID: [String: TeamTodoRunPresentation]
    ) -> Set<String> {
        let linkedIssues = dashboard.issues.filter { $0.owner == .human && $0.relatedTodoID != nil }
        let issuesByTodo = Dictionary(grouping: linkedIssues, by: \.relatedTodoID)
        return Set(issuesByTodo.compactMap { todoID, issues in
            // Older brief entries have no action type. Require a single linked action
            // and a verified recovery newer than the brief before hiding it.
            guard let todoID, issues.count == 1, let issue = issues.first,
                  let todoStatus = todoStatuses[todoID], let run = runsByTodoID[todoID],
                  let retriedAt = run.latestAuthorizedRetryAtUnixMs, retriedAt > dashboard.updatedAtUnixMs
            else { return nil }
            switch (todoStatus, run.status) {
            case (.inProgress, .running), (.completed, .completed):
                return issue.id
            default:
                return nil
            }
        })
    }
}

enum TeamTodoCardText {
    static func collapsedSummary(
        _ value: String,
        maximumCharacters: Int = 220
    ) -> String {
        let normalized = value
            .split(whereSeparator: \Character.isWhitespace)
            .joined(separator: " ")
        guard maximumCharacters > 0, normalized.count > maximumCharacters else {
            return normalized
        }
        let end = normalized.index(normalized.startIndex, offsetBy: maximumCharacters)
        return normalized[..<end].trimmingCharacters(in: .whitespacesAndNewlines) + "…"
    }
}
