import ChatOSAgentRuntime
import ChatOSCore
import Foundation

extension AgentRunCheckpoint {
    /// A resumed run keeps the language that produced its original system instructions.
    var agentPromptLanguage: ChatOSLanguage {
        let snapshot = instructionBundleItems.first { $0.name == LocalAgentCompactCommunicationSkill.name }
        return ChatOSLanguage(promptLanguage: snapshot?.language)
    }
}

public struct LocalAgentGroupChatRun: Codable, Sendable, Equatable, Identifiable {
    public let id: UUID
    public let context: LocalAgentChatRunContext
    public let modelConfigID: String
    public let policy: AgentRunPolicy
    public let profileUpdatedAtUnixMs: Int64?
    // Older checkpoints predate identity snapshots.
    var identity: AgentIdentitySnapshot?
    public var checkpoint: AgentRunCheckpoint
    public var events: [AgentRunEvent]
    public let createdAtUnixMs: Int64
    public var updatedAtUnixMs: Int64
    var contextRetryAtUnixMs: Int64?
    var wasStopped: Bool { events.last?.kind == "stopped_all" || events.last?.kind == "reply_interrupted" }

    public init(
        id: UUID,
        context: LocalAgentChatRunContext,
        modelConfigID: String,
        policy: AgentRunPolicy,
        profileUpdatedAtUnixMs: Int64? = nil,
        checkpoint: AgentRunCheckpoint,
        events: [AgentRunEvent] = [],
        createdAtUnixMs: Int64,
        updatedAtUnixMs: Int64
    ) throws {
        self.id = id
        self.context = context
        self.modelConfigID = modelConfigID
        self.policy = policy
        self.profileUpdatedAtUnixMs = profileUpdatedAtUnixMs
        self.checkpoint = checkpoint
        self.events = events
        self.createdAtUnixMs = createdAtUnixMs
        self.updatedAtUnixMs = updatedAtUnixMs
        try validate()
    }

    public func validate() throws {
        try AgentGroupChatValidation.identifier(modelConfigID, field: "modelConfigID")
        try policy.validate()
        guard checkpoint.id == id,
              identity.map({ $0.agentID == context.agentID && $0.revision == profileUpdatedAtUnixMs }) ?? true,
              checkpoint.scope == Self.runtimeScope(for: context),
              createdAtUnixMs >= 0,
              updatedAtUnixMs >= createdAtUnixMs else {
            throw AgentGroupChatError.invalidField("run")
        }
    }

    /// Resume only at a failed model request. The checkpoint retains the completed tool
    /// receipts. An interrupted write or a partially executed batch needs separate review.
    public var canRetryUnavailableModel: Bool {
        guard context.lane == .manager, checkpoint.status == .failed,
              checkpoint.inFlightCallID == nil, checkpoint.pendingCalls.isEmpty,
              checkpoint.completionResult == nil, checkpoint.result == nil,
              checkpoint.modelCalls > 0, checkpoint.modelCalls < policy.maximumModelCalls,
              let stopped = events.last, stopped.kind == "stopped",
              stopped.modelCalls == checkpoint.modelCalls,
              let failure = events.dropLast().last, failure.modelCalls == checkpoint.modelCalls else {
            return false
        }
        if failure.kind == "model_service_unavailable" || failure.kind == "model_request_timeout" { return true }
        // Backward compatibility for checkpoints recorded before the typed failure event.
        return failure.kind == "model_request_failed"
            && stopped.detail == checkpoint.stopReason
            && AgentRuntimeError.unavailableHTTPStatus(in: stopped.detail) != nil
            && failure.detail.hasSuffix(stopped.detail)
    }

    public var historyPauseReason: String? {
        guard checkpoint.status == .paused, events.last?.kind == "no_progress",
              let last = checkpoint.messages.reversed().lazy.compactMap({ $0.toolCalls.last }).first,
              last.name == LocalAgentChatToolProvider.readMessagesToolName,
              let receipt = checkpoint.receipts[last.id], receipt.isError else { return nil }
        return HistoryReadFailure(receipt.content)?.reason
    }

    /// Only resume a read-only prefix, never a previously sent reply or an uncertain call.
    public var canRetryHistoryLookup: Bool {
        guard context.lane == .manager, historyPauseReason != nil,
              checkpoint.contextFailure == nil, checkpoint.waitingForUser != true,
              checkpoint.inFlightCallID == nil, checkpoint.pendingCalls.isEmpty,
              checkpoint.completionResult == nil, checkpoint.result == nil,
              checkpoint.modelCalls < policy.maximumModelCalls,
              checkpoint.toolVisibility?.openedNames.contains(LocalAgentChatToolProvider.readMessagesToolName) == true
        else { return false }
        let readOnly: Set<String> = [
            LocalAgentChatToolProvider.inboxToolName, LocalAgentChatToolProvider.workspaceSnapshotToolName,
            LocalAgentChatToolProvider.agentSkillActivateToolName, LocalAgentChatToolProvider.agentSkillReadResourceToolName,
            LocalAgentChatToolProvider.readMessagesToolName, LocalAgentChatToolProvider.todoListToolName,
        ]
        return checkpoint.messages.allSatisfy { message in
            message.toolCalls.allSatisfy { readOnly.contains($0.name) && checkpoint.receipts[$0.id] != nil }
        }
    }

    // Older builds persisted only the localized error. Recognize the exact pre-model
    // timeout shape for explicit retries of old, failed Todo notifications.
    var canRetryTodoWakeup: Bool {
        guard context.lane == .manager else { return false }
        if checkpoint.contextFailure == .requiredTool {
            return checkpoint.status == .paused && checkpoint.inFlightCallID == nil
        }
        guard checkpoint.isBeforeFirstModelCall else { return false }
        if checkpoint.hasTransientContextFailure {
            return checkpoint.status == .paused
                || (checkpoint.status == .failed
                    && events.last?.kind == LocalAgentGroupChatScheduler.automaticRecoveryCircuitOpenEventKind)
        }
        guard let reason = checkpoint.stopReason else { return false }
        return checkpoint.contextFailure == nil && checkpoint.status == .paused
            && events.last?.kind == "context_paused"
            && events.contains { $0.kind == "memory_synced" }
            && [URLError(.timedOut).localizedDescription, "请求超时。", "The request timed out."]
                .contains(reason)
    }

    public static func runtimeScope(for context: LocalAgentChatRunContext) -> String {
        "account:\(context.ownerUserID):project:\(context.projectID):room:\(context.roomID):agent:\(context.agentID):delivery:\(context.deliveryID)"
    }
}

/// Lightweight task-board projection produced directly by Postgres. The task board must not decode
/// every historical Run (including model messages and tool payloads) just to display four fields.
public struct LocalAgentTodoRunSummary: Sendable, Equatable, Identifiable {
    public var id: UUID { runID }
    public let todoID: String
    public let runID: UUID
    public let status: AgentRunCheckpoint.Status
    public let receiptCount: Int
    public let committedPaths: [String]
    public let updatedAtUnixMs: Int64
    public let latestAuthorizedRetryAtUnixMs: Int64?
    public let waitingForUser: Bool

    public init(
        todoID: String,
        runID: UUID,
        status: AgentRunCheckpoint.Status,
        receiptCount: Int,
        committedPaths: [String],
        updatedAtUnixMs: Int64,
        latestAuthorizedRetryAtUnixMs: Int64? = nil,
        waitingForUser: Bool = false
    ) {
        self.todoID = todoID
        self.runID = runID
        self.status = status
        self.receiptCount = receiptCount
        self.committedPaths = committedPaths
        self.updatedAtUnixMs = updatedAtUnixMs
        self.latestAuthorizedRetryAtUnixMs = latestAuthorizedRetryAtUnixMs
        self.waitingForUser = waitingForUser
    }
}

/// Lightweight history-row projection produced directly by Postgres. The run-history list only
/// needs presentation metadata; model messages, tool receipts and event payloads are decoded when
/// the Human opens one Run in the inspector.
public struct LocalAgentRunHistorySummary: Sendable, Equatable, Identifiable {
    public let id: UUID
    public let agentID: String
    public let deliveryID: String
    public let projectID: String
    public let roomID: String
    public let triggerMessageID: String
    public let lane: LocalAgentRunLane
    public let triggerKind: ProjectAgentDeliveryTriggerKind
    public let status: AgentRunCheckpoint.Status
    public let eventCount: Int
    public let modelCalls: Int
    public let memoryThreadID: String?
    public let stopReason: String?
    public let diagnosticReason: String?
    public let elapsedSeconds: Double
    public let hasResult: Bool
    public let updatedAtUnixMs: Int64

    public init(
        id: UUID,
        agentID: String,
        deliveryID: String,
        projectID: String,
        roomID: String,
        triggerMessageID: String,
        lane: LocalAgentRunLane,
        triggerKind: ProjectAgentDeliveryTriggerKind,
        status: AgentRunCheckpoint.Status,
        eventCount: Int,
        modelCalls: Int,
        memoryThreadID: String?,
        stopReason: String?,
        diagnosticReason: String?,
        elapsedSeconds: Double,
        hasResult: Bool,
        updatedAtUnixMs: Int64
    ) {
        self.id = id
        self.agentID = agentID
        self.deliveryID = deliveryID
        self.projectID = projectID
        self.roomID = roomID
        self.triggerMessageID = triggerMessageID
        self.lane = lane
        self.triggerKind = triggerKind
        self.status = status
        self.eventCount = eventCount
        self.modelCalls = modelCalls
        self.memoryThreadID = memoryThreadID
        self.stopReason = stopReason
        self.diagnosticReason = diagnosticReason
        self.elapsedSeconds = elapsedSeconds
        self.hasResult = hasResult
        self.updatedAtUnixMs = updatedAtUnixMs
    }

    public init(run: LocalAgentGroupChatRun, triggerKind: ProjectAgentDeliveryTriggerKind) {
        self.init(
            id: run.id,
            agentID: run.context.agentID,
            deliveryID: run.context.deliveryID,
            projectID: run.context.projectID,
            roomID: run.context.roomID,
            triggerMessageID: run.context.triggerMessageID,
            lane: run.context.lane,
            triggerKind: triggerKind,
            status: run.checkpoint.status,
            eventCount: run.events.count,
            modelCalls: run.checkpoint.modelCalls,
            memoryThreadID: run.checkpoint.memory?.scope.threadID,
            stopReason: run.historyPauseReason ?? run.checkpoint.stopReason,
            diagnosticReason: run.events.last(where: {
                $0.kind == "needs_review" || $0.kind == "resume_failed"
            })?.detail,
            elapsedSeconds: run.checkpoint.elapsedSeconds,
            hasResult: [run.checkpoint.result, run.checkpoint.completionResult]
                .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
                .contains(where: { !$0.isEmpty }),
            updatedAtUnixMs: run.updatedAtUnixMs
        )
    }
}

public protocol LocalAgentGroupChatRunStoring: Sendable {
    func saveRun(_ run: LocalAgentGroupChatRun) async throws
    func run(ownerUserID: String, deliveryID: String) async throws -> LocalAgentGroupChatRun?
    func listInterruptedRuns(
        ownerUserID: String,
        limit: Int,
        dueAtUnixMs: Int64,
        lane: LocalAgentRunLane?
    ) async throws -> [LocalAgentGroupChatRun]
    func listUnfinishedRuns(
        ownerUserID: String,
        projectID: String,
        limit: Int
    ) async throws -> [LocalAgentGroupChatRun]
}

actor LocalAgentGroupChatRunSession {
    private var run: LocalAgentGroupChatRun
    private let store: any LocalAgentGroupChatRunStoring
    private let now: @Sendable () -> Int64
    private let didPersist: @Sendable (LocalAgentGroupChatRun) async -> Void

    init(
        run: LocalAgentGroupChatRun,
        store: any LocalAgentGroupChatRunStoring,
        now: @escaping @Sendable () -> Int64,
        didPersist: @escaping @Sendable (LocalAgentGroupChatRun) async -> Void = { _ in }
    ) {
        self.run = run
        self.store = store
        self.now = now
        self.didPersist = didPersist
    }

    func record(checkpoint: AgentRunCheckpoint, event: AgentRunEvent) async throws {
        guard checkpoint.id == run.id,
              checkpoint.scope == run.checkpoint.scope else {
            throw AgentGroupChatError.conflict
        }
        run.checkpoint = checkpoint
        run.events.append(event)
        run.updatedAtUnixMs = max(now(), run.updatedAtUnixMs)
        if event.kind == "context_paused" {
            scheduleContextRetry()
        } else if checkpoint.status != .paused {
            run.contextRetryAtUnixMs = nil
        }
        try await store.saveRun(run)
        await didPersist(run)
    }

    func finish(checkpoint: AgentRunCheckpoint) async throws -> LocalAgentGroupChatRun {
        guard checkpoint.id == run.id,
              checkpoint.scope == run.checkpoint.scope else {
            throw AgentGroupChatError.conflict
        }
        run.checkpoint = checkpoint
        run.updatedAtUnixMs = max(now(), run.updatedAtUnixMs)
        if !checkpoint.isRetryableContextPause {
            run.contextRetryAtUnixMs = nil
        } else if run.contextRetryAtUnixMs == nil {
            scheduleContextRetry()
        }
        try await store.saveRun(run)
        await didPersist(run)
        return run
    }

    private func scheduleContextRetry() {
        guard run.context.lane == .manager, run.checkpoint.isRetryableContextPause else { return }
        let count = LocalAgentGroupChatScheduler.consecutiveAutomaticRecoveryCount(run.events)
        let delays: [Int64] = [5_000, 15_000, 45_000]
        let delay = count < delays.count ? delays[count] : 0
        run.contextRetryAtUnixMs = run.updatedAtUnixMs + delay
    }
}

extension AgentRunCheckpoint {
    var isBeforeFirstModelCall: Bool {
        modelCalls == 0 && pendingCalls.isEmpty && inFlightCallID == nil && receipts.isEmpty
    }

    var hasTransientContextFailure: Bool {
        contextFailure == .transientConnection || contextFailure == .transientCompose
    }

    var isRetryableContextPause: Bool {
        status == .paused && hasTransientContextFailure && isBeforeFirstModelCall
    }
}
