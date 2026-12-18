import Foundation

public struct MessageTaskLookup: Codable, Sendable, Equatable {
    public var sessionID: String?
    public var turnID: String?
    public var sourceUserMessageID: String?

    public init(
        sessionID: String? = nil,
        turnID: String? = nil,
        sourceUserMessageID: String? = nil
    ) {
        self.sessionID = sessionID
        self.turnID = turnID
        self.sourceUserMessageID = sourceUserMessageID
    }
}

public struct MessageTaskWriteLockBlocker: Decodable, Sendable, Equatable {
    public let taskID: String
    public let title: String
    public let paused: Bool
    public var canStartWithoutTerminal: Bool { startWithoutTerminal == true }
    private let startWithoutTerminal: Bool?

    private enum CodingKeys: String, CodingKey {
        case taskID = "task_id"
        case title, paused
        case startWithoutTerminal = "can_start_without_terminal"
    }
}

/// Valid for one Host graph snapshot. Historical Runs and older hosts use the local fallback.
public struct MessageTaskHostPresentation: Decodable, Sendable, Equatable {
    public let status: String
    public let canRetry: Bool
    public let canCancel: Bool
    public let canForceRestart: Bool

    private enum CodingKeys: String, CodingKey {
        case status
        case canRetry = "can_retry"
        case canCancel = "can_cancel"
        case canForceRestart = "can_force_restart"
    }
}

public struct MessageTask: Identifiable, Sendable, Equatable {
    public var hostPresentation: MessageTaskHostPresentation?
    public let id: String
    public var title: String
    public var description: String?
    public var objective: String?
    public var hostAcceptance: MessageTaskAcceptanceProgress?
    public var acceptanceCriteria: [String] {
        didSet { if acceptanceCriteria != oldValue { hostAcceptance = nil } }
    }
    public var acceptanceProgress: [MessageTaskAcceptanceReport.Check]
    public var status: String? {
        didSet { if status != oldValue { hostPresentation = nil } }
    }
    public var priority: Int?
    public var tags: [String]
    public var defaultModelConfigID: String?
    public var defaultModelConfig: MessageTaskModelConfigSummary?
    public var thinkingLevel: String?
    public var creatorUserID: String?
    public var creatorUsername: String?
    public var creatorDisplayName: String?
    public var resultSummary: String?
    public var processLog: String?
    public var lastRunID: String? {
        didSet {
            if lastRunID != oldValue {
                hostPresentation = nil
                hostAcceptance = nil
            }
        }
    }
    public var lastRunStatus: String? {
        didSet { if lastRunStatus != oldValue { hostPresentation = nil } }
    }
    public var lastRun: MessageTaskLastRunSummary? {
        didSet {
            if lastRun?.id != oldValue?.id || lastRun?.acceptanceReport != oldValue?.acceptanceReport {
                hostAcceptance = nil
            }
            if lastRun?.id != oldValue?.id || lastRun?.status != oldValue?.status
                || lastRun?.errorMessage != oldValue?.errorMessage
                || lastRun?.acceptanceReport != oldValue?.acceptanceReport {
                hostPresentation = nil
            }
        }
    }
    public var writeLockBlocker: MessageTaskWriteLockBlocker? {
        didSet { if writeLockBlocker != oldValue { hostPresentation = nil } }
    }
    public var parentTaskID: String?
    public var parentTask: MessageTaskReference?
    public var sourceRunID: String?
    public var sourceRun: MessageTaskLastRunSummary?
    public var sourceSessionID: String?
    public var sourceTurnID: String?
    public var sourceUserMessageID: String?
    public var prerequisiteTaskIDs: [String] {
        didSet { if prerequisiteTaskIDs != oldValue { hostPresentation = nil } }
    }
    public var prerequisiteTasks: [MessageTaskReference]
    public var projectTaskID: String?
    public var executionClientRef: String?
    public var dependencyContextRefs: [String]
    public var scheduleJSON: String?
    public var taskToolStateJSON: String?
    public var mcpConfigJSON: String?
    public var inputPayloadJSON: String?
    public var createdAt: Date?
    public var updatedAt: Date?

    public init(
        id: String,
        title: String,
        description: String? = nil,
        objective: String? = nil,
        acceptanceCriteria: [String] = [],
        acceptanceProgress: [MessageTaskAcceptanceReport.Check] = [],
        status: String? = nil,
        priority: Int? = nil,
        tags: [String] = [],
        defaultModelConfigID: String? = nil,
        defaultModelConfig: MessageTaskModelConfigSummary? = nil,
        thinkingLevel: String? = nil,
        creatorUserID: String? = nil,
        creatorUsername: String? = nil,
        creatorDisplayName: String? = nil,
        resultSummary: String? = nil,
        processLog: String? = nil,
        lastRunID: String? = nil,
        lastRunStatus: String? = nil,
        lastRun: MessageTaskLastRunSummary? = nil,
        parentTaskID: String? = nil,
        parentTask: MessageTaskReference? = nil,
        sourceRunID: String? = nil,
        sourceRun: MessageTaskLastRunSummary? = nil,
        sourceSessionID: String? = nil,
        sourceTurnID: String? = nil,
        sourceUserMessageID: String? = nil,
        prerequisiteTaskIDs: [String] = [],
        prerequisiteTasks: [MessageTaskReference] = [],
        projectTaskID: String? = nil,
        executionClientRef: String? = nil,
        dependencyContextRefs: [String] = [],
        scheduleJSON: String? = nil,
        taskToolStateJSON: String? = nil,
        mcpConfigJSON: String? = nil,
        inputPayloadJSON: String? = nil,
        createdAt: Date? = nil,
        updatedAt: Date? = nil
    ) {
        self.id = id
        self.title = title
        self.description = description
        self.objective = objective
        self.acceptanceCriteria = acceptanceCriteria
        self.acceptanceProgress = acceptanceProgress
        self.status = status
        self.priority = priority
        self.tags = tags
        self.defaultModelConfigID = defaultModelConfigID
        self.defaultModelConfig = defaultModelConfig
        self.thinkingLevel = thinkingLevel
        self.creatorUserID = creatorUserID
        self.creatorUsername = creatorUsername
        self.creatorDisplayName = creatorDisplayName
        self.resultSummary = resultSummary
        self.processLog = processLog
        self.lastRunID = lastRunID
        self.lastRunStatus = lastRunStatus
        self.lastRun = lastRun
        self.parentTaskID = parentTaskID
        self.parentTask = parentTask
        self.sourceRunID = sourceRunID
        self.sourceRun = sourceRun
        self.sourceSessionID = sourceSessionID
        self.sourceTurnID = sourceTurnID
        self.sourceUserMessageID = sourceUserMessageID
        self.prerequisiteTaskIDs = prerequisiteTaskIDs
        self.prerequisiteTasks = prerequisiteTasks
        self.projectTaskID = projectTaskID
        self.executionClientRef = executionClientRef
        self.dependencyContextRefs = dependencyContextRefs
        self.scheduleJSON = scheduleJSON
        self.taskToolStateJSON = taskToolStateJSON
        self.mcpConfigJSON = mcpConfigJSON
        self.inputPayloadJSON = inputPayloadJSON
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }
}

public extension MessageTask {
    var normalizedStatus: String {
        status?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? "unknown"
    }

    var isActive: Bool {
        [
            "pending", "queued", "ready", "running", "processing", "in_progress", "doing",
            "reviewing_followup", "waiting_confirmation",
        ].contains(normalizedStatus)
    }
}

public struct MessageTaskGraphNode: Identifiable, Sendable, Equatable {
    public var id: String { task.id }
    public var task: MessageTask
    public var depth: Int
    public var isRoot: Bool
    public var isCurrentMessage: Bool
    public var groupedTasks: [MessageTask]

    public init(
        task: MessageTask,
        depth: Int,
        isRoot: Bool,
        isCurrentMessage: Bool,
        groupedTasks: [MessageTask] = []
    ) {
        self.task = task
        self.depth = depth
        self.isRoot = isRoot
        self.isCurrentMessage = isCurrentMessage
        self.groupedTasks = groupedTasks
    }
}

public struct MessageTaskGraphEdge: Identifiable, Sendable, Equatable {
    public let id: String
    public var sourceID: String
    public var targetID: String
    public var kind: String

    public init(id: String, sourceID: String, targetID: String, kind: String = "prerequisite") {
        self.id = id
        self.sourceID = sourceID
        self.targetID = targetID
        self.kind = kind
    }
}

public struct MessageTaskGraphSnapshot: Sendable, Equatable {
    public var refreshPolicy: MessageTaskGraphRefreshPolicy?
    public var rootTaskIDs: [String]
    public var nodes: [MessageTaskGraphNode]
    public var edges: [MessageTaskGraphEdge]
    public var goal: String?
    public var decompositionRationale: String?
    public var finalDeliveryTaskID: String?
    public var sourceSessionID: String?
    public var sourceTurnID: String?
    public var sourceUserMessageID: String?

    public init(
        rootTaskIDs: [String],
        nodes: [MessageTaskGraphNode],
        edges: [MessageTaskGraphEdge],
        goal: String? = nil,
        decompositionRationale: String? = nil,
        finalDeliveryTaskID: String? = nil,
        sourceSessionID: String? = nil,
        sourceTurnID: String? = nil,
        sourceUserMessageID: String? = nil,
        refreshPolicy: MessageTaskGraphRefreshPolicy? = nil
    ) {
        self.refreshPolicy = refreshPolicy
        self.rootTaskIDs = rootTaskIDs
        self.nodes = nodes
        self.edges = edges
        self.goal = goal
        self.decompositionRationale = decompositionRationale
        self.finalDeliveryTaskID = finalDeliveryTaskID
        self.sourceSessionID = sourceSessionID
        self.sourceTurnID = sourceTurnID
        self.sourceUserMessageID = sourceUserMessageID
    }
}
