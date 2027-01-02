import ChatOSCore
import Foundation

public struct LocalAgentTaskRecord: Decodable, Sendable, Equatable {
    public let graphID: String
    public let ownerUserID: String
    public let sourceEntityType: String
    public let sourceEntityID: String
    public let taskID: String
    public let title: String
    public let modelConfigRef: String
    public let modelConfigRevision: String?
    public let input: LocalAgentJSONValue
    public let status: String
    public let displayStatus: String?
    public let runEvidenceVersion: UInt8?
    public let activeRunID: String?
    public let terminalRunID: String?
    public let resultSummary: String?
    public var cancelReason: String? = nil
    public var replacementTaskIDs: [String]? = nil
    public let version: UInt64
    public let createdAtUnixMs: Int64
    public let updatedAtUnixMs: Int64

    private enum CodingKeys: String, CodingKey {
        case graphID = "graph_id"
        case ownerUserID = "owner_user_id"
        case sourceEntityType = "source_entity_type"
        case sourceEntityID = "source_entity_id"
        case taskID = "task_id"
        case title
        case modelConfigRef = "model_config_ref"
        case modelConfigRevision = "model_config_revision"
        case input, status
        case displayStatus = "display_status"
        case runEvidenceVersion = "run_evidence_version"
        case activeRunID = "active_run_id"
        case terminalRunID = "terminal_run_id"
        case resultSummary = "result_summary"
        case cancelReason = "cancel_reason"
        case replacementTaskIDs = "replacement_task_ids"
        case version
        case createdAtUnixMs = "created_at_unix_ms"
        case updatedAtUnixMs = "updated_at_unix_ms"
    }
}

public struct LocalAgentMessageTaskGraphRunSummary: Decodable, Sendable, Equatable {
    public let runID: String
    public let ownerEntityID: String
    public let status: String
    public let terminalOutcome: LocalAgentJSONValue?
    public let nextAttemptAtUnixMs: Int64?
    public let createdAtUnixMs: Int64
    public let updatedAtUnixMs: Int64

    private enum CodingKeys: String, CodingKey {
        case runID = "run_id"
        case ownerEntityID = "owner_entity_id"
        case status
        case terminalOutcome = "terminal_outcome"
        case nextAttemptAtUnixMs = "next_attempt_at_unix_ms"
        case createdAtUnixMs = "created_at_unix_ms"
        case updatedAtUnixMs = "updated_at_unix_ms"
    }
}

public struct LocalAgentTaskDependency: Decodable, Sendable, Equatable {
    public let taskID: String
    public let prerequisiteTaskID: String

    private enum CodingKeys: String, CodingKey {
        case taskID = "task_id"
        case prerequisiteTaskID = "prerequisite_task_id"
    }
}

public struct LocalAgentTaskGraph: Decodable, Sendable, Equatable {
    public let graphID: String
    public let ownerUserID: String
    public let sourceEntityType: String
    public let sourceEntityID: String
    public let status: String
    public let tasks: [LocalAgentTaskRecord]
    public let dependencies: [LocalAgentTaskDependency]
    public let createdAtUnixMs: Int64

    private enum CodingKeys: String, CodingKey {
        case graphID = "graph_id"
        case ownerUserID = "owner_user_id"
        case sourceEntityType = "source_entity_type"
        case sourceEntityID = "source_entity_id"
        case status, tasks, dependencies
        case createdAtUnixMs = "created_at_unix_ms"
    }
}

public struct LocalAgentTaskGraphSummary: Decodable, Sendable, Equatable {
    public let graphID: String
    public let sourceEntityType: String
    public let sourceEntityID: String
    public let updatedAtUnixMs: Int64

    private enum CodingKeys: String, CodingKey {
        case graphID = "graph_id"
        case sourceEntityType = "source_entity_type"
        case sourceEntityID = "source_entity_id"
        case updatedAtUnixMs = "updated_at_unix_ms"
    }
}

public struct LocalAgentTaskGraphPage: Decodable, Sendable, Equatable {
    public let graphs: [LocalAgentTaskGraphSummary]
    let deliveryTasks: [DeliveryTaskRow]?
    public let nextBeforeUpdatedAtUnixMs: Int64?
    public let nextBeforeGraphID: String?

    private enum CodingKeys: String, CodingKey {
        case graphs
        case deliveryTasks = "delivery_tasks"
        case nextBeforeUpdatedAtUnixMs = "next_before_updated_at_unix_ms"
        case nextBeforeGraphID = "next_before_graph_id"
    }
}

public struct LocalAgentMessageTaskGraphNode: Decodable, Sendable, Equatable {
    public let task: LocalAgentTaskRecord
    public let presentation: MessageTaskHostPresentation?
    public let latestRun: LocalAgentMessageTaskGraphRunSummary?

    var linkedRun: LocalAgentMessageTaskGraphRunSummary? {
        guard let latestRun, latestRun.ownerEntityID == task.taskID,
              latestRun.runID == (task.activeRunID ?? task.terminalRunID) else { return nil }
        return latestRun
    }

    public let writeLockBlocker: MessageTaskWriteLockBlocker?
    /// Distinguishes an authoritative `null` (the Host batch query found no Run) from an older
    /// fixture/peer that omitted the field and still requires the compatibility lookup path.
    public let hasEmbeddedLatestRun: Bool
    public let depth: UInt32
    public let isRoot: Bool
    public let isCurrentMessage: Bool

    private enum CodingKeys: String, CodingKey {
        case task, depth, presentation
        case latestRun = "latest_run"
        case writeLockBlocker = "write_lock_blocker"
        case isRoot = "is_root"
        case isCurrentMessage = "is_current_message"
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        task = try container.decode(LocalAgentTaskRecord.self, forKey: .task)
        presentation = try container.decodeIfPresent(MessageTaskHostPresentation.self, forKey: .presentation)
        hasEmbeddedLatestRun = container.contains(.latestRun)
        latestRun = try container.decodeIfPresent(
            LocalAgentMessageTaskGraphRunSummary.self,
            forKey: .latestRun
        )
        writeLockBlocker = try container.decodeIfPresent(
            MessageTaskWriteLockBlocker.self,
            forKey: .writeLockBlocker
        )
        depth = try container.decode(UInt32.self, forKey: .depth)
        isRoot = try container.decode(Bool.self, forKey: .isRoot)
        isCurrentMessage = try container.decode(Bool.self, forKey: .isCurrentMessage)
    }
}

public struct LocalAgentMessageTaskGraphEdge: Decodable, Sendable, Equatable {
    public let sourceTaskID: String
    public let targetTaskID: String
    public let kind: String

    private enum CodingKeys: String, CodingKey {
        case kind
        case sourceTaskID = "source_task_id"
        case targetTaskID = "target_task_id"
    }
}

public struct LocalAgentMessageTaskGraph: Decodable, Sendable, Equatable {
    public let refreshPolicy: MessageTaskGraphRefreshPolicy?
    public let rootTaskIDs: [String]
    public let nodes: [LocalAgentMessageTaskGraphNode]
    public let edges: [LocalAgentMessageTaskGraphEdge]
    public let sourceConversationID: String
    public let sourceTurnID: String
    public let sourceUserMessageID: String?

    private enum CodingKeys: String, CodingKey {
        case nodes, edges
        case refreshPolicy = "refresh_policy"
        case rootTaskIDs = "root_task_ids"
        case sourceConversationID = "source_conversation_id"
        case sourceTurnID = "source_turn_id"
        case sourceUserMessageID = "source_user_message_id"
    }
}

public struct NativeLocalAgentTaskClient: Sendable {
    let host: any LocalAgentHostClientServicing

    public init(host: any LocalAgentHostClientServicing) {
        self.host = host
    }

    public func listGraphs(
        ownerUserID: String,
        projectID: String? = nil,
        sourceEntityType: String? = nil,
        sourceEntityID: String? = nil,
        beforeUpdatedAtUnixMs: Int64? = nil,
        beforeGraphID: String? = nil,
        limit: UInt32 = 100
    ) async throws -> LocalAgentTaskGraphPage {
        let result: TaskGraphsResult = try await host.request(ListGraphsCommand(
            type: "list_task_graphs",
            ownerUserID: ownerUserID,
            scope: "all",
            projectID: projectID,
            sourceEntityType: sourceEntityType,
            sourceEntityID: sourceEntityID,
            beforeUpdatedAtUnixMs: beforeUpdatedAtUnixMs,
            beforeGraphID: beforeGraphID,
            limit: limit
        ))
        guard result.type == "task_graphs" else { throw NativeLocalAgentHostError.invalidResponse }
        return result.page
    }

    func createGraph(_ command: LocalAgentJSONValue) async throws -> LocalAgentTaskGraph {
        try await mutate(command)
    }

    public func graph(ownerUserID: String, graphID: String) async throws -> LocalAgentTaskGraph {
        let result: TaskGraphResult = try await host.request(GetGraphCommand(
            type: "get_task_graph",
            ownerUserID: ownerUserID,
            graphID: graphID
        ))
        guard result.type == "task_graph" else { throw NativeLocalAgentHostError.invalidResponse }
        return result.graph
    }

    func graph(ownerUserID: String, containingTaskID taskID: String) async throws -> LocalAgentTaskGraph {
        let result: TaskGraphResult = try await host.request(GetTaskGraphForTaskCommand(
            type: "get_task_graph_for_task",
            ownerUserID: ownerUserID,
            taskID: taskID
        ))
        guard result.type == "task_graph" else { throw NativeLocalAgentHostError.invalidResponse }
        return result.graph
    }

    public func messageGraph(
        ownerUserID: String,
        sourceConversationID: String,
        sourceTurnID: String,
        sourceUserMessageID: String?
    ) async throws -> LocalAgentMessageTaskGraph {
        let result: MessageTaskGraphResult = try await host.request(GetMessageTaskGraphCommand(
            type: "get_message_task_graph",
            ownerUserID: ownerUserID,
            sourceConversationID: sourceConversationID,
            sourceTurnID: sourceTurnID,
            sourceUserMessageID: sourceUserMessageID
        ))
        guard result.type == "message_task_graph" else {
            throw NativeLocalAgentHostError.invalidResponse
        }
        return result.graph
    }

    public func runs(
        ownerUserID: String,
        taskID: String,
        limit: UInt32 = 100
    ) async throws -> [LocalAgentRunRecord] {
        let result: TaskRunsResult = try await host.request(GetTaskRunsCommand(
            type: "get_task_runs",
            ownerUserID: ownerUserID,
            taskID: taskID,
            limit: limit
        ))
        guard result.type == "task_runs", result.taskID == taskID else {
            throw NativeLocalAgentHostError.invalidResponse
        }
        return result.runs
    }

    public func run(ownerUserID: String, runID: String) async throws -> LocalAgentRunRecord {
        let result: RunResult = try await host.request(GetRunCommand(
            type: "get_run",
            ownerUserID: ownerUserID,
            runID: runID
        ))
        guard result.type == "run", result.run.runID == runID else {
            throw NativeLocalAgentHostError.invalidResponse
        }
        return result.run
    }

    func legacyTerminalLaunches(owner: String, run: String) async throws -> [LegacyTerminalLaunch] {
        struct Result: Decodable, Sendable {
            let type: String
            let run_id: String
            let launches: [LegacyTerminalLaunch]
        }
        let result: Result = try await host.request(GetRunCommand(
            type: "get_legacy_terminal_launches", ownerUserID: owner, runID: run
        ))
        guard result.type == "legacy_terminal_launches", result.run_id == run else {
            throw NativeLocalAgentHostError.invalidResponse
        }
        return result.launches
    }

    func taskRunEvidence(
        ownerUserID: String, taskID: String, runID: String
    ) async throws -> NativeLocalAgentTaskRunEvidence {
        struct Result: Decodable, Sendable {
            let type: String
            let evidence: NativeLocalAgentTaskRunEvidence
        }
        let result: Result = try await host.request(GetRunCommand(
            type: "get_task_run_evidence", ownerUserID: ownerUserID, runID: runID
        ))
        guard result.type == "task_run_evidence", result.evidence.taskID == taskID,
              result.evidence.runID == runID else { throw NativeLocalAgentHostError.invalidResponse }
        return result.evidence
    }

    public func events(
        ownerUserID: String,
        runID: String,
        afterCursor: Int64 = 0,
        limit: UInt32 = 100,
        eventType: String? = nil,
        newestFirst: Bool = false,
        payloadMode: LocalAgentEventPayloadMode = .full
    ) async throws -> LocalAgentEventPage {
        let result: EventsResult = try await host.request(ListEventsCommand(
            type: "list_events",
            ownerUserID: ownerUserID,
            afterCursor: afterCursor,
            limit: limit,
            runID: runID,
            eventType: eventType,
            newestFirst: newestFirst,
            payloadMode: payloadMode
        ))
        guard result.type == "events" else { throw NativeLocalAgentHostError.invalidResponse }
        return .init(events: result.events, nextCursor: result.nextCursor)
    }

    public func cancel(
        ownerUserID: String,
        taskID: String,
        expectedVersion: UInt64?,
        reason: String
    ) async throws -> LocalAgentTaskGraph {
        try await mutate(CancelTaskCommand(
            type: "cancel_task",
            ownerUserID: ownerUserID,
            taskID: taskID,
            expectedVersion: expectedVersion,
            reason: reason
        ))
    }

    func guide(_ update: GuideTaskCommand, operation: UUID) async throws {
        let graph = try await mutate(update, operation: operation)
        guard graph.ownerUserID == update.owner_user_id, graph.graphID == update.graph_id,
              graph.tasks.count == 1, graph.tasks.first?.taskID == update.task_id,
              (graph.tasks.first?.activeRunID ?? "") == update.run_id else { throw NativeLocalAgentHostError.invalidResponse }
    }

    public func retry(
        ownerUserID: String,
        taskID: String,
        expectedVersion: UInt64,
        retryInstruction: String?,
        operation: UUID? = nil
    ) async throws -> LocalAgentTaskGraph {
        try await retry(ownerUserID: ownerUserID, taskID: taskID, expectedVersion: expectedVersion,
                        retryInstruction: retryInstruction, operation: operation, resumeMessage: nil)
    }

    func retry(ownerUserID: String, taskID: String, expectedVersion: UInt64, retryInstruction: String?,
               operation: UUID?, resumeMessage: TaskResumeMessage?) async throws -> LocalAgentTaskGraph {
        try await mutate(RetryTaskCommand(
            type: "retry_task",
            ownerUserID: ownerUserID,
            taskID: taskID,
            expectedVersion: expectedVersion,
            retryInstruction: retryInstruction,
            resumeMessage: resumeMessage
        ), operation: operation)
    }

    public func restart(
        ownerUserID: String,
        taskID: String,
        expectedVersion: UInt64,
        reason: String
    ) async throws -> LocalAgentTaskGraph {
        try await mutate(RestartTaskCommand(
            type: "restart_task",
            ownerUserID: ownerUserID,
            taskID: taskID,
            expectedVersion: expectedVersion,
            reason: reason
        ))
    }

    public func startWithoutTerminal(
        ownerUserID: String,
        taskID: String,
        expectedVersion: UInt64
    ) async throws {
        _ = try await mutate(StartTaskWithoutTerminalCommand(
            ownerUserID: ownerUserID,
            taskID: taskID,
            expectedVersion: expectedVersion
        ))
    }

    private func mutate<Command: Encodable & Sendable>(
        _ command: Command, operation: UUID? = nil
    ) async throws -> LocalAgentTaskGraph {
        let result: TaskGraphResult
        if let operation, let replayable = host as? any LocalAgentReplayableHost {
            try Task.checkCancellation()
            let bytes = try await replayable.request(command: JSONEncoder().encode(command), operation: operation)
            result = try JSONDecoder().decode(TaskGraphResult.self, from: bytes)
        } else {
            result = try await host.request(command)
        }
        guard result.type == "task_graph" else { throw NativeLocalAgentHostError.invalidResponse }
        return result.graph
    }
}

private struct ListGraphsCommand: Encodable, Sendable {
    let type: String
    let ownerUserID: String
    let scope: String
    let projectID: String?
    let sourceEntityType: String?
    let sourceEntityID: String?
    let beforeUpdatedAtUnixMs: Int64?
    let beforeGraphID: String?
    let limit: UInt32

    private enum CodingKeys: String, CodingKey {
        case type, scope, limit
        case projectID = "project_id"
        case ownerUserID = "owner_user_id"
        case sourceEntityType = "source_entity_type"
        case sourceEntityID = "source_entity_id"
        case beforeUpdatedAtUnixMs = "before_updated_at_unix_ms"
        case beforeGraphID = "before_graph_id"
    }
}

private struct GetGraphCommand: Encodable, Sendable {
    let type: String
    let ownerUserID: String
    let graphID: String
    private enum CodingKeys: String, CodingKey {
        case type
        case ownerUserID = "owner_user_id"
        case graphID = "graph_id"
    }
}

private struct GetTaskGraphForTaskCommand: Encodable, Sendable {
    let type: String
    let ownerUserID: String
    let taskID: String

    private enum CodingKeys: String, CodingKey {
        case type
        case ownerUserID = "owner_user_id"
        case taskID = "task_id"
    }
}

private struct GetMessageTaskGraphCommand: Encodable, Sendable {
    let type: String
    let ownerUserID: String
    let sourceConversationID: String
    let sourceTurnID: String
    let sourceUserMessageID: String?

    private enum CodingKeys: String, CodingKey {
        case type
        case ownerUserID = "owner_user_id"
        case sourceConversationID = "source_conversation_id"
        case sourceTurnID = "source_turn_id"
        case sourceUserMessageID = "source_user_message_id"
    }
}

private struct MessageTaskGraphResult: Decodable, Sendable {
    let type: String
    let graph: LocalAgentMessageTaskGraph
}

private struct GetTaskRunsCommand: Encodable, Sendable {
    let type: String
    let ownerUserID: String
    let taskID: String
    let limit: UInt32
    private enum CodingKeys: String, CodingKey {
        case type, limit
        case ownerUserID = "owner_user_id"
        case taskID = "task_id"
    }
}

private struct GetRunCommand: Encodable, Sendable {
    let type: String
    let ownerUserID: String
    let runID: String
    private enum CodingKeys: String, CodingKey {
        case type
        case ownerUserID = "owner_user_id"
        case runID = "run_id"
    }
}

private struct ListEventsCommand: Encodable, Sendable {
    let type: String
    let ownerUserID: String
    let afterCursor: Int64
    let limit: UInt32
    let runID: String
    let eventType: String?
    let newestFirst: Bool
    let payloadMode: LocalAgentEventPayloadMode
    private enum CodingKeys: String, CodingKey {
        case type, limit
        case ownerUserID = "owner_user_id"
        case afterCursor = "after_cursor"
        case runID = "run_id"
        case eventType = "event_type"
        case newestFirst = "newest_first"
        case payloadMode = "payload_mode"
    }
}

private struct CancelTaskCommand: Encodable, Sendable {
    let type: String
    let ownerUserID: String
    let taskID: String
    let expectedVersion: UInt64?
    let reason: String
    private enum CodingKeys: String, CodingKey {
        case type, reason
        case ownerUserID = "owner_user_id"
        case taskID = "task_id"
        case expectedVersion = "expected_version"
    }
}

struct GuideTaskCommand: Codable, Sendable, Equatable {
    var type = "guide_task"
    let owner_user_id, task_id, graph_id, run_id, room_id, agent_id: String
    let source_message_id, message_id: String
    let expected_version: UInt64
    let instruction: String
    let source: TaskMessageSource?
    let also: [Target]
    var source_order: Int64?

    struct Target: Codable, Sendable, Equatable {
        let task_id, graph_id, run_id, source_message_id: String
        let expected_version: UInt64
    }

    var graphs: [String] { [graph_id] + also.map(\.graph_id) }
}

struct TaskResumeMessage: Encodable, Sendable {
    let room_id, agent_id, message_id: String
    let source_order: Int64
    let source: TaskMessageSource
}

private struct RetryTaskCommand: Encodable, Sendable {
    let type: String
    let ownerUserID: String
    let taskID: String
    let expectedVersion: UInt64
    let retryInstruction: String?
    let resumeMessage: TaskResumeMessage?
    private enum CodingKeys: String, CodingKey {
        case type
        case ownerUserID = "owner_user_id"
        case taskID = "task_id"
        case expectedVersion = "expected_version"
        case retryInstruction = "retry_instruction"
        case resumeMessage = "resume_message"
    }
}

private struct StartTaskWithoutTerminalCommand: Encodable, Sendable {
    let type = "start_task_without_terminal"
    let ownerUserID: String
    let taskID: String
    let expectedVersion: UInt64

    private enum CodingKeys: String, CodingKey {
        case type
        case ownerUserID = "owner_user_id"
        case taskID = "task_id"
        case expectedVersion = "expected_version"
    }
}

private struct RestartTaskCommand: Encodable, Sendable {
    let type: String
    let ownerUserID: String
    let taskID: String
    let expectedVersion: UInt64
    let reason: String
    private enum CodingKeys: String, CodingKey {
        case type, reason
        case ownerUserID = "owner_user_id"
        case taskID = "task_id"
        case expectedVersion = "expected_version"
    }
}

private struct TaskGraphResult: Decodable, Sendable {
    let type: String
    let graph: LocalAgentTaskGraph
}

private struct TaskGraphsResult: Decodable, Sendable {
    let type: String
    let page: LocalAgentTaskGraphPage
}

private struct TaskRunsResult: Decodable, Sendable {
    let type: String
    let taskID: String
    let runs: [LocalAgentRunRecord]
    private enum CodingKeys: String, CodingKey {
        case type, runs
        case taskID = "task_id"
    }
}

private struct RunResult: Decodable, Sendable {
    let type: String
    let run: LocalAgentRunRecord
}

private struct EventsResult: Decodable, Sendable {
    let type: String
    let events: [LocalAgentEventRecord]
    let nextCursor: Int64
    private enum CodingKeys: String, CodingKey {
        case type, events
        case nextCursor = "next_cursor"
    }
}
