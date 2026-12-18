import ChatOSCore
import ChatOSConnector
import Combine
import Foundation
import XCTest
@testable import ChatOSApp

actor TaskCancellationMessageTaskGraphServiceStub: MessageTaskGraphServicing {
    private var messageID: String?
    var taskID: String?
    var lookup: MessageTaskLookup?
    private var reason: String?
    private var restartID: String?
    private var restartLookup: MessageTaskLookup?

    func cancelledMessageID() -> String? { messageID }
    func cancelledTaskID() -> String? { taskID }
    func cancelledLookup() -> MessageTaskLookup? { lookup }
    func cancellationReason() -> String? { reason }
    func restartedTaskID() -> String? { restartID }
    func restartedLookup() -> MessageTaskLookup? { restartLookup }

    func fetchGraph(
        messageID _: String,
        lookup _: MessageTaskLookup?
    ) async throws -> MessageTaskGraphSnapshot {
        MessageTaskGraphSnapshot(rootTaskIDs: [], nodes: [], edges: [])
    }

    func fetchTask(
        messageID _: String,
        taskID _: String,
        lookup _: MessageTaskLookup?
    ) async throws -> MessageTask {
        throw CocoaError(.featureUnsupported)
    }

    func fetchRun(
        messageID _: String,
        runID _: String,
        lookup _: MessageTaskLookup?,
        includeEvents _: Bool,
        eventLimit _: Int,
        eventOffset _: Int
    ) async throws -> MessageTaskRunDetail {
        throw CocoaError(.featureUnsupported)
    }

    func retryRun(
        messageID _: String,
        taskID _: String,
        lookup _: MessageTaskLookup?,
        instruction _: String?
    ) async throws -> MessageTaskRun {
        throw CocoaError(.featureUnsupported)
    }

    func cancelTask(
        messageID: String,
        taskID: String,
        lookup: MessageTaskLookup?,
        reason: String?
    ) async throws {
        self.messageID = messageID
        self.taskID = taskID
        self.lookup = lookup
        self.reason = reason
    }

    func restartTask(
        messageID _: String,
        taskID: String,
        lookup: MessageTaskLookup?,
        reason _: String
    ) async throws -> MessageTaskRun {
        restartID = taskID
        restartLookup = lookup
        return MessageTaskRun(id: "pending-restart", taskID: taskID, status: "pending")
    }
}

actor DelayedViewportHistoryStore: ConversationHistoryStoring {
    private let base = ConversationHistoryStore()
    private var markReadContinuation: CheckedContinuation<Void, Never>?

    func seedUnreadTurn() async {
        await base.applyRealtime(
            RealtimeTurnEvent(
                eventID: "viewport-event-1",
                eventSequence: 1,
                turn: ConversationRemoteServiceStub.turn(revision: 1)
            ),
            userIsReadingOlderContent: true
        )
    }

    func hasDelayedMarkRead() -> Bool {
        markReadContinuation != nil
    }

    func resumeMarkRead() {
        markReadContinuation?.resume()
        markReadContinuation = nil
    }

    func mergeCachedTurns(_ turns: [ConversationTurn], sessionID: String) async {
        await base.mergeCachedTurns(turns, sessionID: sessionID)
    }

    func mergePage(
        _ page: HistoryPage,
        sessionID: String,
        origin: ConversationHistoryPageOrigin
    ) async {
        await base.mergePage(page, sessionID: sessionID, origin: origin)
    }

    func applyRealtime(
        _ event: RealtimeTurnEvent,
        userIsReadingOlderContent: Bool
    ) async {
        await base.applyRealtime(
            event,
            userIsReadingOlderContent: userIsReadingOlderContent
        )
    }

    func setViewportAnchor(_ anchor: ViewportAnchor?, sessionID: String) async {
        await base.setViewportAnchor(anchor, sessionID: sessionID)
    }

    func markNewerContentRead(sessionID: String) async {
        await withCheckedContinuation { continuation in
            markReadContinuation = continuation
        }
        await base.markNewerContentRead(sessionID: sessionID)
    }

    func discardOptimisticTurn(sessionID: String, turnID: String) async {
        await base.discardOptimisticTurn(sessionID: sessionID, turnID: turnID)
    }

    func snapshot(sessionID: String) async -> ConversationHistorySnapshot {
        await base.snapshot(sessionID: sessionID)
    }
}

actor DelayedMessageTaskGraphServiceStub: MessageTaskGraphServicing {
    enum StubError: Error {
        case unexpectedCall
    }

    private var requestContinuations: [CheckedContinuation<Void, Never>] = []
    private var graphRequestCount = 0

    func requestCount() -> Int { graphRequestCount }

    func resumeNextRequest() {
        guard !requestContinuations.isEmpty else { return }
        requestContinuations.removeFirst().resume()
    }

    func fetchGraph(
        messageID _: String,
        lookup _: MessageTaskLookup?
    ) async -> MessageTaskGraphSnapshot {
        graphRequestCount += 1
        await withCheckedContinuation { continuation in
            requestContinuations.append(continuation)
        }
        let task = MessageTask(id: "task-1", title: "Task")
        return MessageTaskGraphSnapshot(
            rootTaskIDs: [task.id],
            nodes: [MessageTaskGraphNode(
                task: task,
                depth: 0,
                isRoot: true,
                isCurrentMessage: true
            )],
            edges: []
        )
    }

    func fetchTask(
        messageID _: String,
        taskID _: String,
        lookup _: MessageTaskLookup?
    ) async throws -> MessageTask {
        throw StubError.unexpectedCall
    }

    func fetchRun(
        messageID _: String,
        runID _: String,
        lookup _: MessageTaskLookup?,
        includeEvents _: Bool,
        eventLimit _: Int,
        eventOffset _: Int
    ) async throws -> MessageTaskRunDetail {
        throw StubError.unexpectedCall
    }

    func retryRun(
        messageID _: String,
        taskID _: String,
        lookup _: MessageTaskLookup?,
        instruction _: String?
    ) async throws -> MessageTaskRun {
        throw StubError.unexpectedCall
    }

    func cancelTask(
        messageID _: String,
        taskID _: String,
        lookup _: MessageTaskLookup?,
        reason _: String?
    ) async throws {
        throw StubError.unexpectedCall
    }
}

actor ConversationCommandServiceStub: ConversationCommandServicing {
    let delayNewTurn: Bool
    let rejectGuidanceAsInactive: Bool
    private var recordedCommands: [ConversationSendCommand] = []
    private var delayedNewTurnContinuation: CheckedContinuation<Void, Never>?

    init(
        delayNewTurn: Bool = false,
        rejectGuidanceAsInactive: Bool = false
    ) {
        self.delayNewTurn = delayNewTurn
        self.rejectGuidanceAsInactive = rejectGuidanceAsInactive
    }

    func sendNewTurn(_ command: ConversationSendCommand) async throws -> ConversationCommandAck {
        recordedCommands.append(command)
        if delayNewTurn {
            await withCheckedContinuation { continuation in
                delayedNewTurnContinuation = continuation
            }
        }
        return ConversationCommandAck(
            accepted: true,
            turnID: command.turnID,
            userMessageID: "message-1"
        )
    }

    func sendGuidance(_ command: ConversationSendCommand) async throws -> ConversationCommandAck {
        recordedCommands.append(command)
        if rejectGuidanceAsInactive {
            throw ConversationCommandError.guidanceTargetInactive
        }
        return ConversationCommandAck(
            accepted: true,
            turnID: command.turnID,
            userMessageID: "message-1"
        )
    }

    func stopTurn(conversationID: String, turnID: String?) async throws {}

    func commands() -> [ConversationSendCommand] { recordedCommands }

    func hasDelayedNewTurn() -> Bool {
        delayedNewTurnContinuation != nil
    }

    func resumeDelayedNewTurn() {
        delayedNewTurnContinuation?.resume()
        delayedNewTurnContinuation = nil
    }
}
