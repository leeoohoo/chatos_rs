import Foundation

/// Application use case for loading the Task Graph and deciding when realtime events
/// require a durable graph refresh.
public struct MessageTaskGraphUseCase: Sendable {
    private let graphService: any MessageTaskGraphServicing

    public init(graphService: any MessageTaskGraphServicing) {
        self.graphService = graphService
    }

    public func loadTask(
        messageID: String,
        taskID: String,
        lookup: MessageTaskLookup?,
        reader: (any MessageTaskInspectorReading)? = nil
    ) async throws -> MessageTask {
        try await (reader ?? graphService).fetchTask(
            messageID: messageID,
            taskID: taskID,
            lookup: lookup
        )
    }

    /// Loads the latest graph without allowing a transient empty gateway response to erase
    /// a graph that has already been observed for this message.
    public func loadGraph(
        messageID: String,
        lookup: MessageTaskLookup?,
        preservingStable current: MessageTaskGraphSnapshot?
    ) async throws -> MessageTaskGraphSnapshot {
        try await readWorkspaceGraph(messageID: messageID, lookup: lookup, preservingStable: current).graph
    }

    public func readWorkspaceGraph(
        messageID: String,
        lookup: MessageTaskLookup?,
        preservingStable current: MessageTaskGraphSnapshot?
    ) async throws -> MessageTaskGraphRead {
        let fetched = try await graphService.readWorkspaceGraph(
            messageID: messageID,
            lookup: lookup
        )
        guard fetched.graph.nodes.isEmpty,
              let current,
              !current.nodes.isEmpty else {
            return fetched
        }
        return MessageTaskGraphRead(graph: current)
    }

    /// Reconcile is session-wide. Terminal and persistence signals refresh only the turn
    /// whose Task Graph they belong to.
    public func shouldRefreshWorkspace(
        for signal: ConversationRealtimeSignal,
        turnID: String,
        graph: MessageTaskGraphSnapshot? = nil
    ) -> Bool {
        if !signal.taskGraphTurnIDs.isEmpty {
            return signal.taskGraphTurnIDs.contains(turnID) || graph?.nodes.contains { node in
                guard let source = node.task.sourceTurnID else { return false }
                return signal.taskGraphTurnIDs.contains(source)
            } == true
        }
        if signal.kind == .reconcile { return true }
        guard signal.turnID == turnID else { return false }
        return switch signal.kind {
        case .completed, .failed, .cancelled, .persisted:
            true
        case .reconcile, .started, .updated, .unknown:
            false
        }
    }

    @discardableResult
    public func retryRun(
        messageID: String,
        taskID: String,
        lookup: MessageTaskLookup?,
        instruction: String?
    ) async throws -> MessageTaskRun {
        try await graphService.retryRun(
            messageID: messageID,
            taskID: taskID,
            lookup: lookup,
            instruction: instruction
        )
    }

    public func startTaskWithoutTerminal(taskID: String, lookup: MessageTaskLookup?) async throws {
        try await graphService.startTaskWithoutTerminal(taskID: taskID, lookup: lookup)
    }

    public func cancelTask(
        messageID: String,
        taskID: String,
        lookup: MessageTaskLookup?,
        reason: String? = nil
    ) async throws {
        try await graphService.cancelTask(
            messageID: messageID,
            taskID: taskID,
            lookup: lookup,
            reason: reason
        )
    }

    @discardableResult
    public func restartTask(
        messageID: String,
        taskID: String,
        lookup: MessageTaskLookup?,
        reason: String
    ) async throws -> MessageTaskRun {
        try await graphService.restartTask(
            messageID: messageID,
            taskID: taskID,
            lookup: lookup,
            reason: reason
        )
    }
}
