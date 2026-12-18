import Foundation

public struct MessageTaskGraphRefreshPolicy: Decodable, Sendable, Equatable {
    public let hasActiveTasks: Bool
    public let realtimeIntervalMs: UInt32
    public let fallbackIntervalMs: UInt32
    public let emptyRetryIntervalMs: UInt32
    public let emptyRetryLimit: UInt8

    private enum CodingKeys: String, CodingKey {
        case hasActiveTasks = "has_active_tasks"
        case realtimeIntervalMs = "realtime_interval_ms"
        case fallbackIntervalMs = "fallback_interval_ms"
        case emptyRetryIntervalMs = "empty_retry_interval_ms"
        case emptyRetryLimit = "empty_retry_limit"
    }
}

public struct MessageTaskGraphPollingSession: Sendable, Equatable {
    public let generation: UInt64
    public let requestID: UUID

    public init(generation: UInt64, requestID: UUID) {
        self.generation = generation
        self.requestID = requestID
    }
}

/// Application state for Task Graph recovery and polling decisions.
///
/// The UI owns the cancellable polling Task; this type owns the product rules that decide
/// whether another poll is needed and how aggressively it should run.
public struct MessageTaskGraphPollingState: Sendable, Equatable {
    public static let emptyGraphRetryLimit = 3

    public private(set) var emptyGraphRetryAttemptsRemaining: Int
    public private(set) var activeSession: MessageTaskGraphPollingSession?
    private var lastSessionGeneration: UInt64 = 0
    private var hasRetryBudget: Bool

    public init(
        emptyGraphRetryAttemptsRemaining: Int? = nil
    ) {
        hasRetryBudget = emptyGraphRetryAttemptsRemaining != nil
        self.emptyGraphRetryAttemptsRemaining = max(0, emptyGraphRetryAttemptsRemaining ?? Self.emptyGraphRetryLimit)
    }

    public mutating func startSession() -> MessageTaskGraphPollingSession {
        lastSessionGeneration &+= 1
        let session = MessageTaskGraphPollingSession(
            generation: lastSessionGeneration,
            requestID: UUID()
        )
        activeSession = session
        return session
    }

    public func accepts(_ session: MessageTaskGraphPollingSession) -> Bool {
        activeSession == session
    }

    public mutating func stop() {
        activeSession = nil
    }

    @discardableResult
    public mutating func finish(_ session: MessageTaskGraphPollingSession) -> Bool {
        guard accepts(session) else { return false }
        activeSession = nil
        return true
    }

    public func shouldRetryEmptyGraph(
        expectsTaskGraph: Bool,
        graph: MessageTaskGraphSnapshot?
    ) -> Bool {
        expectsTaskGraph
            && graph?.nodes.isEmpty == true
            && emptyGraphRetryAttemptsRemaining > 0
    }

    /// Resets the bounded retry budget after an explicit user refresh.
    /// Returns `nil` when the current graph must not enter recovery mode.
    public mutating func resetRetryBudgetIfNeeded(
        expectsTaskGraph: Bool,
        graph: MessageTaskGraphSnapshot?
    ) -> Bool? {
        guard graph?.nodes.isEmpty != false, expectsTaskGraph else { return nil }
        hasRetryBudget = graph != nil
        emptyGraphRetryAttemptsRemaining = graph?.refreshPolicy.map { Int($0.emptyRetryLimit) }
            ?? Self.emptyGraphRetryLimit
        return graph != nil && emptyGraphRetryAttemptsRemaining > 0
    }

    /// Records one completed empty-graph retry and returns the new awaiting state.
    public mutating func recordEmptyGraphRetry(
        expectsTaskGraph: Bool,
        graph: MessageTaskGraphSnapshot?
    ) -> Bool? {
        guard graph?.nodes.isEmpty == true else { return nil }
        hasRetryBudget = true
        emptyGraphRetryAttemptsRemaining = max(
            0,
            emptyGraphRetryAttemptsRemaining - 1
        )
        return shouldRetryEmptyGraph(
            expectsTaskGraph: expectsTaskGraph,
            graph: graph
        )
    }

    /// Applies a graph observation and returns whether the UI is awaiting initial Graph data.
    public mutating func observe(
        graph: MessageTaskGraphSnapshot,
        expectsTaskGraph: Bool
    ) -> Bool {
        if !hasRetryBudget {
            hasRetryBudget = true
            emptyGraphRetryAttemptsRemaining = graph.refreshPolicy.map { Int($0.emptyRetryLimit) }
                ?? Self.emptyGraphRetryLimit
        }
        if !graph.nodes.isEmpty {
            emptyGraphRetryAttemptsRemaining = 0
            return false
        }
        return shouldRetryEmptyGraph(
            expectsTaskGraph: expectsTaskGraph,
            graph: graph
        )
    }

    public func shouldPoll(
        graph: MessageTaskGraphSnapshot?,
        expectsTaskGraph: Bool
    ) -> Bool {
        let active = graph?.refreshPolicy?.hasActiveTasks ?? graph?.nodes.contains { $0.task.isActive } ?? false
        return active || shouldRetryEmptyGraph(
            expectsTaskGraph: expectsTaskGraph,
            graph: graph
        )
    }

    public static func interval(
        isEmptyGraphRetry: Bool,
        hasActiveRealtimeStream: Bool,
        policy: MessageTaskGraphRefreshPolicy? = nil
    ) -> Duration {
        if let policy {
            let activeInterval = hasActiveRealtimeStream ? policy.realtimeIntervalMs : policy.fallbackIntervalMs
            let delay = isEmptyGraphRetry ? policy.emptyRetryIntervalMs : activeInterval
            if delay > 0 { return .milliseconds(Int(delay)) }
        }
        // Earlier v53 hosts and the single-task reply inspector have no graph policy.
        if isEmptyGraphRetry { return .milliseconds(600) }
        return hasActiveRealtimeStream ? .seconds(60) : .seconds(2)
    }
}
