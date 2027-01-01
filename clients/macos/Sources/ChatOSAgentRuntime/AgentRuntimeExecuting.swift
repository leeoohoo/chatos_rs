import Foundation

/// Execution boundary used by long-lived Agent tasks. The in-process runtime and the dedicated
/// worker client implement the same contract, so application wiring can require a process boundary
/// without moving Postgres ownership or tool authority into the worker.
public protocol AgentRuntimeExecuting: Sendable {
    /// Checks whether a new durable delivery may be claimed for this runtime. Implementations
    /// with a shared process boundary use this hook to reject work while that boundary is in
    /// crash backoff, before the scheduler changes persistent delivery state.
    func checkExecutionAdmission() async throws

    func executeRun(
        checkpoint: AgentRunCheckpoint,
        scope: String,
        policy: AgentRunPolicy,
        model: any AgentModelClient,
        tools: [AgentToolDefinition],
        execute: @escaping AgentRuntime.Executor,
        completionCheck: @escaping AgentRuntime.CompletionCheck,
        incompletionReminder: @escaping AgentRuntime.IncompletionReminder,
        contextProvider: (any AgentContextProviding)?,
        shouldPause: @escaping @Sendable () async -> Bool,
        record: @escaping AgentRuntime.Recorder
    ) async throws -> AgentRunCheckpoint
}

public extension AgentRuntimeExecuting {
    func checkExecutionAdmission() async throws {}

    func executeRun(
        checkpoint: AgentRunCheckpoint,
        scope: String,
        policy: AgentRunPolicy,
        model: any AgentModelClient,
        tools: [AgentToolDefinition],
        execute: @escaping AgentRuntime.Executor,
        completionCheck: @escaping AgentRuntime.CompletionCheck,
        contextProvider: (any AgentContextProviding)?,
        shouldPause: @escaping @Sendable () async -> Bool = { false },
        record: @escaping AgentRuntime.Recorder
    ) async throws -> AgentRunCheckpoint {
        try await executeRun(
            checkpoint: checkpoint,
            scope: scope,
            policy: policy,
            model: model,
            tools: tools,
            execute: execute,
            completionCheck: completionCheck,
            incompletionReminder: { nil },
            contextProvider: contextProvider,
            shouldPause: shouldPause,
            record: record
        )
    }
}

extension AgentRuntime: AgentRuntimeExecuting {
    public func executeRun(
        checkpoint: AgentRunCheckpoint,
        scope: String,
        policy: AgentRunPolicy,
        model: any AgentModelClient,
        tools: [AgentToolDefinition],
        execute: @escaping AgentRuntime.Executor,
        completionCheck: @escaping AgentRuntime.CompletionCheck,
        incompletionReminder: @escaping AgentRuntime.IncompletionReminder,
        contextProvider: (any AgentContextProviding)?,
        shouldPause: @escaping @Sendable () async -> Bool = { false },
        record: @escaping AgentRuntime.Recorder
    ) async throws -> AgentRunCheckpoint {
        try await run(
            checkpoint: checkpoint,
            scope: scope,
            policy: policy,
            model: model,
            tools: tools,
            execute: execute,
            completionCheck: completionCheck,
            incompletionReminder: incompletionReminder,
            contextProvider: contextProvider,
            shouldPause: shouldPause,
            record: record
        )
    }
}

/// Preserves retry semantics when a model callback crosses an IPC boundary.
public struct AgentRemoteCallbackError: LocalizedError, Sendable {
    public let detail: String
    public let transient: Bool
    public let retryAfterSeconds: Int?

    public init(detail: String, transient: Bool, retryAfterSeconds: Int? = nil) {
        self.detail = detail
        self.transient = transient
        self.retryAfterSeconds = retryAfterSeconds
    }

    public var errorDescription: String? { detail }
}
