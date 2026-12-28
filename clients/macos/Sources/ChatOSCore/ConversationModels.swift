import Foundation

public enum TurnStatus: String, Codable, Sendable, CaseIterable {
    case queued
    case streaming
    case completed
    case failed
    case cancelled
}

public struct ChatMessage: Identifiable, Codable, Sendable, Equatable {
    public enum Role: String, Codable, Sendable {
        case user
        case assistant
        case system
    }

    public let id: String
    public let role: Role
    public var text: String
    public var createdAt: Date
    public var attachments: [ConversationAttachmentReference]
    public var storageOrdinal: UInt64?

    public init(
        id: String,
        role: Role,
        text: String,
        createdAt: Date,
        attachments: [ConversationAttachmentReference] = [],
        storageOrdinal: UInt64? = nil
    ) {
        self.id = id
        self.role = role
        self.text = text
        self.createdAt = createdAt
        self.attachments = attachments
        self.storageOrdinal = storageOrdinal
    }
}

public struct TurnProcessEvent: Identifiable, Codable, Sendable, Equatable {
    public let id: String
    public var title: String
    public var detail: String?
    public var status: TurnStatus

    public init(id: String, title: String, detail: String? = nil, status: TurnStatus) {
        self.id = id
        self.title = title
        self.detail = detail
        self.status = status
    }
}

public struct TaskExecutionCallbackReference: Codable, Sendable, Equatable {
    public var taskID: String
    public var runID: String?
    public var event: String?
    public var status: String?
    public var sourceSessionID: String?
    public var sourceTurnID: String?
    public var sourceUserMessageID: String?

    public init(
        taskID: String,
        runID: String? = nil,
        event: String? = nil,
        status: String? = nil,
        sourceSessionID: String? = nil,
        sourceTurnID: String? = nil,
        sourceUserMessageID: String? = nil
    ) {
        self.taskID = taskID
        self.runID = runID
        self.event = event
        self.status = status
        self.sourceSessionID = sourceSessionID
        self.sourceTurnID = sourceTurnID
        self.sourceUserMessageID = sourceUserMessageID
    }
}

public struct ConversationAssistantReply: Identifiable, Codable, Sendable, Equatable {
    public var id: String { message.id }
    public var message: ChatMessage
    public var taskCallback: TaskExecutionCallbackReference?
    public var replacementKey: String?
    public var planReviewSurveyID: String?
    public var requirementActionID: String?

    public init(
        message: ChatMessage,
        taskCallback: TaskExecutionCallbackReference? = nil,
        replacementKey: String? = nil,
        planReviewSurveyID: String? = nil,
        requirementActionID: String? = nil
    ) {
        self.message = message
        self.taskCallback = taskCallback
        self.replacementKey = replacementKey
        self.planReviewSurveyID = planReviewSurveyID
        self.requirementActionID = requirementActionID
    }
}

public struct ConversationTurn: Identifiable, Codable, Sendable, Equatable {
    enum CodingKeys: String, CodingKey {
        case id, sessionID, sequence, revision, userMessage, additionalUserMessages
        case processEvents, finalAssistantMessage, assistantReplies, messageTaskLookup
        case isTaskGraphAvailable, status, startedAt, completedAt
    }

    public let id: String
    public let sessionID: String
    public var sequence: Int64
    public var revision: Int64
    public var userMessage: ChatMessage
    public var additionalUserMessages: [ChatMessage]
    public var processEvents: [TurnProcessEvent]
    public var finalAssistantMessage: ChatMessage?
    public var assistantReplies: [ConversationAssistantReply]
    public var messageTaskLookup: MessageTaskLookup?
    public var isTaskGraphAvailable: Bool
    // Page-local observation. Never persist this with the capability flag.
    public var hasStoredTaskGraph: Bool?
    public var hasActiveTaskGraph: Bool?
    public var status: TurnStatus
    public var startedAt: Date
    public var completedAt: Date?

    public init(
        id: String,
        sessionID: String,
        sequence: Int64,
        revision: Int64,
        userMessage: ChatMessage,
        additionalUserMessages: [ChatMessage] = [],
        processEvents: [TurnProcessEvent] = [],
        finalAssistantMessage: ChatMessage? = nil,
        assistantReplies: [ConversationAssistantReply] = [],
        messageTaskLookup: MessageTaskLookup? = nil,
        isTaskGraphAvailable: Bool = true,
        hasStoredTaskGraph: Bool? = nil,
        hasActiveTaskGraph: Bool? = nil,
        status: TurnStatus,
        startedAt: Date,
        completedAt: Date? = nil
    ) {
        self.id = id
        self.sessionID = sessionID
        self.sequence = sequence
        self.revision = revision
        self.userMessage = userMessage
        self.additionalUserMessages = additionalUserMessages
        self.processEvents = processEvents
        self.finalAssistantMessage = finalAssistantMessage
        self.assistantReplies = assistantReplies
        self.messageTaskLookup = messageTaskLookup
        self.isTaskGraphAvailable = isTaskGraphAvailable
        self.hasStoredTaskGraph = hasStoredTaskGraph
        self.hasActiveTaskGraph = hasActiveTaskGraph
        self.status = status
        self.startedAt = startedAt
        self.completedAt = completedAt
    }
}

public struct ViewportAnchor: Codable, Sendable, Equatable {
    public var turnID: String
    public var relativeOffset: Double
    public var isPinnedToBottom: Bool

    public init(turnID: String, relativeOffset: Double, isPinnedToBottom: Bool) {
        self.turnID = turnID
        self.relativeOffset = relativeOffset
        self.isPinnedToBottom = isPinnedToBottom
    }
}

public struct HistoryPage: Sendable, Equatable {
    public var pendingTurnIDs: Set<String>?
    public var unavailableTurnIDs: Set<String>
    public var turns: [ConversationTurn]
    public var olderCursor: String?
    public var hasOlder: Bool
    public var snapshotRevision: Int64
    public var requestGeneration: Int64

    public init(
        turns: [ConversationTurn],
        olderCursor: String?,
        hasOlder: Bool,
        snapshotRevision: Int64,
        requestGeneration: Int64,
        unavailableTurnIDs: Set<String> = [],
        pendingTurnIDs: Set<String>? = nil
    ) {
        self.pendingTurnIDs = pendingTurnIDs
        self.unavailableTurnIDs = unavailableTurnIDs
        self.turns = turns
        self.olderCursor = olderCursor
        self.hasOlder = hasOlder
        self.snapshotRevision = snapshotRevision
        self.requestGeneration = requestGeneration
    }
}

public enum ConversationHistoryPageOrigin: Sendable, Equatable {
    case latest
    case older
    case live
    case localPreview
}

public enum ConversationHistorySource: Sendable, Equatable {
    case initial
    case localPreview
    case transcript
}

public struct RealtimeTurnEvent: Sendable, Equatable {
    public var eventID: String
    public var eventSequence: Int64
    public var turn: ConversationTurn

    public init(eventID: String, eventSequence: Int64, turn: ConversationTurn) {
        self.eventID = eventID
        self.eventSequence = eventSequence
        self.turn = turn
    }
}

public struct ConversationHistorySnapshot: Sendable, Equatable {
    public var source: ConversationHistorySource
    public var pendingTurnCount: Int?
    public var unavailableTurnCount: Int
    public var sessionID: String
    public var turns: [ConversationTurn]
    public var olderCursor: String?
    public var hasOlder: Bool
    public var snapshotRevision: Int64
    public var presentationSequence: UInt64
    public var viewportAnchor: ViewportAnchor?
    public var unreadNewerCount: Int

    public init(
        sessionID: String,
        turns: [ConversationTurn],
        olderCursor: String?,
        hasOlder: Bool,
        snapshotRevision: Int64,
        viewportAnchor: ViewportAnchor?,
        unreadNewerCount: Int,
        presentationSequence: UInt64 = 0,
        unavailableTurnCount: Int = 0,
        source: ConversationHistorySource = .initial,
        pendingTurnCount: Int? = nil
    ) {
        self.source = source
        self.pendingTurnCount = pendingTurnCount
        self.unavailableTurnCount = unavailableTurnCount
        self.sessionID = sessionID
        self.turns = turns
        self.olderCursor = olderCursor
        self.hasOlder = hasOlder
        self.snapshotRevision = snapshotRevision
        self.presentationSequence = presentationSequence
        self.viewportAnchor = viewportAnchor
        self.unreadNewerCount = unreadNewerCount
    }
}
