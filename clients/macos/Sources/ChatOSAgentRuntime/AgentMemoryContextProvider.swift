import Foundation

public struct AgentPreparedContext: Codable, Equatable, Sendable {
    public let checkpoint: AgentRunCheckpoint
    public let messages: [AgentMessage]

    public init(checkpoint: AgentRunCheckpoint, messages: [AgentMessage]) {
        self.checkpoint = checkpoint
        self.messages = messages
    }
}

public struct AgentContextPreparationFailure: Error, Sendable {
    public let checkpoint: AgentRunCheckpoint
    public let reason: String
    public let cancelled: Bool

    public init(checkpoint: AgentRunCheckpoint, reason: String, cancelled: Bool) {
        self.checkpoint = checkpoint
        self.reason = reason
        self.cancelled = cancelled
    }
}

/// Transient observations belong to the current model request, never to
/// immutable Memory, tool receipts or a resumed checkpoint.
public struct AgentLiveContext: Codable, Equatable, Sendable {
    public let content: String?
    public let revisions: Set<String>

    public init(content: String? = nil, revisions: Set<String> = []) {
        self.content = content
        self.revisions = revisions
    }
}

public protocol AgentContextProviding: Sendable {
    var liveContextTools: [String] { get }
    func liveContext(beforeModel: Bool) async throws -> AgentLiveContext?
    var scope: AgentMemoryScope { get }
    func prepare(
        checkpoint initial: AgentRunCheckpoint,
        tools: [AgentToolDefinition],
        modelCapability: AgentModelCapabilitySnapshot,
        deadline: Date,
        synchronizeOnly: Bool,
        shouldPause: @escaping @Sendable () async -> Bool,
        record: @escaping AgentRuntime.Recorder
    ) async throws -> AgentPreparedContext
    func finalizeMemory() async throws
}

public extension AgentContextProviding {
    var liveContextTools: [String] { [] }
    func liveContext(beforeModel: Bool) async throws -> AgentLiveContext? { nil }
    func finalizeMemory() async throws {}
}

/// No credentials or network configuration are stored in checkpoints.
public struct AgentMemoryContextProvider: AgentContextProviding, Sendable {
    private static let foregroundCompactionWaitSeconds = 5.0
    public let scope: AgentMemoryScope
    private let service: any AgentMemoryServicing
    private let transcriptManagedByChat: Bool

    public init(scope: AgentMemoryScope, service: any AgentMemoryServicing, transcriptManagedByChat: Bool = false) {
        self.scope = scope; self.service = service
        self.transcriptManagedByChat = transcriptManagedByChat
    }

    /// Binds the application-selected Memory Engine scope to a durable checkpoint.
    public func bind(_ checkpoint: AgentRunCheckpoint) throws -> AgentRunCheckpoint {
        guard checkpoint.id == scope.runID, checkpoint.scope == scope.runtimeScope else { throw AgentRuntimeError.scopeMismatch }
        var checkpoint = checkpoint
        if let memory = checkpoint.memory {
            guard memory.scope == scope, (memory.deviceMemory == true) == service.usesDeviceMemory else { throw AgentRuntimeError.scopeMismatch }
        } else {
            guard checkpoint.modelCalls == 0, checkpoint.pendingCalls.isEmpty, !checkpoint.messages.isEmpty,
                  checkpoint.messages.allSatisfy({ [.system, .user].contains($0.role) && $0.toolCalls.isEmpty && $0.toolCallID == nil }) else {
                throw AgentContextError.invalidHistory
            }
            checkpoint.memory = .init(scope: scope, pinnedMessageCount: checkpoint.messages.count,
                                      deviceMemory: service.usesDeviceMemory)
        }
        return checkpoint
    }

    public func finalizeMemory() async throws {
        guard scope.projectAggregationSubjectID != nil else { return }
        try await service.flushSummary()
    }

    public func prepare(checkpoint initial: AgentRunCheckpoint, tools: [AgentToolDefinition],
                        modelCapability: AgentModelCapabilitySnapshot,
                        deadline: Date, synchronizeOnly: Bool = false,
                        shouldPause: @escaping @Sendable () async -> Bool = { false },
                        record: @escaping AgentRuntime.Recorder) async throws -> AgentPreparedContext {
        var state = initial
        do {
            guard let bound = state.memory, (bound.deviceMemory == true) == service.usesDeviceMemory,
                  bound.scope == scope, state.scope == scope.runtimeScope,
                  state.id == scope.runID, bound.syncedMessageCount >= 0,
                  bound.syncedMessageCount <= state.messages.count else { throw AgentContextError.invalidHistory }
            // A write-only flush is valid while an assistant tool call is pending:
            // the call itself must reach Memory Engine before tool execution. Only
            // context composition requires a quiescent call/result boundary.
            if !synchronizeOnly,
               (!state.pendingCalls.isEmpty || state.inFlightCallID != nil) {
                throw AgentContextError.invalidHistory
            }
            if bound.syncedMessageCount > 0 {
                guard try AgentContextBudget.digest(state.messages.prefix(bound.syncedMessageCount)) == bound.syncedDigest else {
                    throw AgentContextError.invalidHistory
                }
            }
            try await check(deadline: deadline, shouldPause: shouldPause)
            if !bound.threadCreated {
                try await emit(state, "memory_connecting", "正在连接当前运行的 Memory Engine 历史", record: record)
                try await service.ensureThread()
                state.memory!.threadCreated = true
                try await emit(state, "memory_connected", "运行历史已连接", record: record)
            }
            while state.memory!.syncedMessageCount < state.messages.count {
                try await check(deadline: deadline, shouldPause: shouldPause)
                let start = state.memory!.syncedMessageCount
                let reconciling = state.memory!.syncInFlightEnd != nil
                let end = state.memory!.syncInFlightEnd ?? min(start + 32, state.messages.count)
                guard end > start, end <= state.messages.count, end - start <= 32 else { throw AgentContextError.invalidHistory }
                // Direct chats publish the real conversation from the durable message outbox.
                // Checkpoints contain internal wake messages, not a second transcript.
                if !transcriptManagedByChat {
                    let entries = try (start..<end).map { index in
                        AgentMemoryEntry(
                            id: scope.recordID(at: index),
                            index: index,
                            message: state.messages[index],
                            createdAt: bound.recordEpoch.addingTimeInterval(Double(index) / 1_000),
                            conversationTurnID: conversationTurnID(state.messages, index: index),
                            toolExchange: try toolExchange(state.messages, index: index)
                        )
                    }
                    state.memory!.syncInFlightEnd = end
                    try await emit(state, "memory_syncing", "正在同步运行记录 \(start + 1)–\(end)", record: record)
                    try await service.sync(entries, reconciling: reconciling)
                }
                state.memory!.syncedMessageCount = end
                state.memory!.syncInFlightEnd = nil
                state.memory!.syncedDigest = try AgentContextBudget.digest(state.messages.prefix(end))
                if !transcriptManagedByChat {
                    try await emit(state, "memory_synced", "已同步 \(end) 条运行记录", record: record)
                }
            }
            if synchronizeOnly { return .init(checkpoint: state, messages: []) }
            try await check(deadline: deadline, shouldPause: shouldPause)

            // The engine owns durable records and summaries. This same compose path is used at
            // turn boundaries and when an active tool loop must shrink its recalled history.
            let currentUserIndex = try AgentContextAssembler.currentTurnStart(in: state.messages)
            let fixedMessages = try AgentContextAssembler.assembleFixed(
                checkpoint: state, memory: state.memory!
            )
            let fixedTokens = try AgentContextBudget.estimate(messages: fixedMessages, tools: tools)
            // A provider may publish no window. Only the local compose IPC bound applies then.
            let available = modelCapability.contextWindowTokens == 0
                ? AgentMemoryComposeRequest.maximumBridgeTokens
                : modelCapability.contextWindowTokens - modelCapability.outputReserveTokens - fixedTokens
            // A live turn may itself consume the whole soft recall budget. Memory Engine rejects
            // zero-token budgets, and asking it to summarize into one token is both invalid in
            // practice and unnecessary. Preserve the active turn for the provider.
            guard available > 0 else {
                try await emit(
                    state,
                    "memory_recall_skipped",
                    "当前活动轮次已占满 Memory 召回预算，未附加历史召回",
                    record: record
                )
                try await check(deadline: deadline, shouldPause: shouldPause)
                return .init(checkpoint: state, messages: fixedMessages)
            }
            let composeRequest = try AgentMemoryComposeRequest(
                modelCapability: modelCapability,
                queryText: state.messages[currentUserIndex].content,
                currentTurnID: conversationTurnID(state.messages, index: currentUserIndex),
                availableMemoryTokens: available
            )
            let context: AgentMemoryContext
            do {
                context = try await service.compose(composeRequest)
            } catch {
                if !Task.isCancelled, Date() < deadline, AgentRuntimeError.isTransient(error) {
                    state.contextFailure = .transientCompose
                }
                throw error
            }
            if context.needsCompaction {
                try await emit(
                    state,
                    "memory_compacting",
                    "Memory Engine 正在后台压缩尚未摘要的历史；本轮继续使用已按预算组合的 Memory 上下文",
                    record: record
                )
                do {
                    try await withAgentTimeout(seconds: Self.foregroundCompactionWaitSeconds) {
                        try await service.compactSummary()
                    }
                    try await emit(
                        state,
                        "memory_compaction_started",
                        "Memory Engine 历史压缩已在后台启动；本轮继续使用已按预算组合的 Memory 上下文",
                        record: record
                    )
                } catch {
                    let reason: String
                    if let failure = error as? AgentMemoryCompactionFailure {
                        reason = failure.reason
                    } else if AgentRuntimeError.isTransient(error) {
                        reason = error.localizedDescription
                    } else {
                        throw error
                    }
                    try await emit(
                        state,
                        "memory_compaction_deferred",
                        "Memory Engine 历史压缩本次未能启动；本轮继续使用已按预算组合的 Memory 上下文，下轮会重试，历史记录仍完整保留。\(reason.prefix(400))",
                        record: record
                    )
                }
                try await check(deadline: deadline, shouldPause: shouldPause)
            }
            let messages = try AgentContextAssembler.assemble(
                checkpoint: state, memory: state.memory!, context: context
            )
            try await check(deadline: deadline, shouldPause: shouldPause)
            return .init(checkpoint: state, messages: messages)
        } catch {
            // Preserve the last acknowledged record-sync cursor on every exit. Summary progress
            // is recovered from Memory Engine itself on the next prepare call.
            if state.contextFailure == nil { state.contextFailure = .other }
            throw AgentContextPreparationFailure(checkpoint: state, reason: error.localizedDescription,
                                                 cancelled: error is CancellationError)
        }
    }

    private func conversationTurnID(_ messages: [AgentMessage], index: Int) -> String {
        let start = messages[...index].lastIndex(where: { $0.role == .user }) ?? index
        return "agent:\(scope.runID.uuidString):turn:\(start)"
    }

    private func toolExchange(_ messages: [AgentMessage], index: Int) throws -> AgentMemoryToolExchange? {
        let message = messages[index]
        guard message.role == .tool else {
            guard message.toolCallID == nil else { throw AgentContextError.invalidHistory }
            return nil
        }
        guard let callID = message.toolCallID,
              let assistantIndex = messages[..<index].lastIndex(where: { candidate in
                  candidate.role == .assistant && candidate.toolCalls.contains(where: { $0.id == callID })
              }),
              let ordinal = messages[assistantIndex].toolCalls.firstIndex(where: { $0.id == callID }) else {
            throw AgentContextError.invalidHistory
        }
        let calls = messages[assistantIndex].toolCalls
        return try .init(
            assistantRecordID: scope.recordID(at: assistantIndex),
            exchangeID: "agent:\(scope.runID.uuidString):tool:\(assistantIndex)",
            callID: callID,
            resultOrdinal: ordinal,
            resultCount: calls.count
        )
    }

    private func check(deadline: Date, shouldPause: @escaping @Sendable () async -> Bool) async throws {
        try Task.checkCancellation()
        if await shouldPause() { throw CancellationError() }
        guard Date() < deadline else { throw AgentRuntimeError.timeout }
    }

    private func emit(_ checkpoint: AgentRunCheckpoint, _ kind: String, _ detail: String,
                      record: @escaping AgentRuntime.Recorder) async throws {
        try await record(checkpoint, .init(kind: kind, detail: detail, modelCalls: checkpoint.modelCalls))
    }
}
