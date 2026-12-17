import ChatOSCore
import ChatOSConnector
import Combine
import Foundation
import XCTest
@testable import ChatOSApp

actor DelayedAskUserPromptServiceStub: AskUserPromptServicing {
    enum StubError: Error {
        case rejected
    }

    private let pendingPrompt = AskUserPrompt(
        id: "prompt-1",
        sessionID: "session-1",
        turnID: "turn-1",
        kind: "choice",
        status: .pending,
        title: "Choose",
        message: "Pick one",
        allowsCancel: true
    )
    private var fetchCount = 0
    private var delayedFetchContinuation: CheckedContinuation<Void, Never>?
    private var shouldDelayNextSubmit = false
    private var delayedSubmitContinuation: CheckedContinuation<Void, Never>?
    private var submitCount = 0
    private var shouldFailNextSubmit = false
    private var shouldFailNextCancel = false

    func fetchPrompts(sessionID: String, limit: Int) async throws -> [AskUserPrompt] {
        fetchCount += 1
        if fetchCount > 1 {
            await withCheckedContinuation { continuation in
                delayedFetchContinuation = continuation
            }
        }
        return [pendingPrompt]
    }

    func submit(
        promptID: String,
        sessionID: String,
        submission: AskUserSubmission
    ) async throws -> AskUserPrompt {
        submitCount += 1
        if shouldFailNextSubmit {
            shouldFailNextSubmit = false
            throw StubError.rejected
        }
        if shouldDelayNextSubmit {
            shouldDelayNextSubmit = false
            await withCheckedContinuation { continuation in
                delayedSubmitContinuation = continuation
            }
        }
        var submitted = pendingPrompt
        submitted.status = .ok
        return submitted
    }

    func cancel(promptID: String, sessionID: String) async throws -> AskUserPrompt {
        if shouldFailNextCancel {
            shouldFailNextCancel = false
            throw StubError.rejected
        }
        var canceled = pendingPrompt
        canceled.status = .canceled
        return canceled
    }

    func hasDelayedFetch() -> Bool { delayedFetchContinuation != nil }

    func fetchCallCount() -> Int { fetchCount }

    func delayNextSubmit() {
        shouldDelayNextSubmit = true
    }

    func failNextSubmit() {
        shouldFailNextSubmit = true
    }

    func failNextCancel() {
        shouldFailNextCancel = true
    }

    func hasDelayedSubmit() -> Bool { delayedSubmitContinuation != nil }

    func submitCallCount() -> Int { submitCount }

    func resumeDelayedFetch() {
        delayedFetchContinuation?.resume()
        delayedFetchContinuation = nil
    }

    func resumeDelayedSubmit() {
        delayedSubmitContinuation?.resume()
        delayedSubmitContinuation = nil
    }
}

actor ConversationRemoteServiceStub: ConversationRemoteServicing {
    private var queries: [ConversationHistoryQuery] = []
    private var fetchDelayMilliseconds = 0

    func fetchHistory(_ query: ConversationHistoryQuery) async throws -> HistoryPage {
        queries.append(query)
        let revision = Int64(queries.count)
        let delay = fetchDelayMilliseconds
        if delay > 0 {
            try await Task.sleep(for: .milliseconds(delay))
        }
        return HistoryPage(
            turns: [Self.turn(revision: revision)],
            olderCursor: nil,
            hasOlder: false,
            snapshotRevision: revision,
            requestGeneration: query.requestGeneration
        )
    }

    func issueWebSocketTicket() async throws -> String {
        "ticket"
    }

    func requestedSessionIDs() -> [String] {
        queries.map(\.sessionID)
    }

    func requestCount() -> Int {
        queries.count
    }

    func setFetchDelay(milliseconds: Int) {
        fetchDelayMilliseconds = milliseconds
    }

    static func turn(revision: Int64) -> ConversationTurn {
        ConversationTurn(
            id: "turn-1",
            sessionID: "session-1",
            sequence: 1,
            revision: revision,
            userMessage: ChatMessage(
                id: "message-1",
                role: .user,
                text: "执行任务",
                createdAt: Date(timeIntervalSince1970: 1)
            ),
            finalAssistantMessage: revision > 1
                ? ChatMessage(
                    id: "assistant-1",
                    role: .assistant,
                    text: "任务已完成",
                    createdAt: Date(timeIntervalSince1970: 2)
                )
                : nil,
            status: revision > 1 ? .completed : .streaming,
            startedAt: Date(timeIntervalSince1970: 1),
            completedAt: revision > 1 ? Date(timeIntervalSince1970: 2) : nil
        )
    }
}

actor LiveConversationHistoryStub: ConversationRemoteServicing {
    private var remoteHistory: CheckedContinuation<Void, Never>?
    private var queries: [[String]] = []
    var completed = false

    func fetchHistory(_ query: ConversationHistoryQuery) async -> HistoryPage {
        let status: String
        let revision: Int64
        if let turnIDs = query.localTurnIDs {
            queries.append(turnIDs)
            status = completed ? "completed" : "running"
            revision = completed ? 3 : 2
        } else {
            await withCheckedContinuation { remoteHistory = $0 }
            status = "running"
            revision = 1
        }
        var turn = ConversationRemoteServiceStub.turn(revision: revision)
        turn.finalAssistantMessage = nil
        turn.assistantReplies = [
            .init(
                message: .init(
                    id: "task-card", role: .assistant, text: status,
                    createdAt: Date(timeIntervalSince1970: 2)
                ),
                taskCallback: .init(taskID: "task-1", status: status)
            ),
        ]
        return .init(
            turns: [turn],
            olderCursor: query.localTurnIDs == nil ? "remote-cursor" : nil,
            hasOlder: query.localTurnIDs == nil,
            snapshotRevision: revision,
            requestGeneration: query.requestGeneration
        )
    }

    func issueWebSocketTicket() async -> String { "ticket" }

    func completeTask() { completed = true }

    func isRemoteHistoryBlocked() -> Bool { remoteHistory != nil }

    func targetQueries() -> [[String]] { queries }

    func releaseRemoteHistory() {
        remoteHistory?.resume()
        remoteHistory = nil
    }
}

actor DelayedOlderConversationRemoteServiceStub: ConversationRemoteServicing {
    private var olderContinuation: CheckedContinuation<Void, Never>?

    func fetchHistory(_ query: ConversationHistoryQuery) async -> HistoryPage {
        if query.before != nil {
            await withCheckedContinuation { continuation in
                olderContinuation = continuation
            }
            return HistoryPage(
                turns: [Self.turn(id: "turn-older", sequence: 1)],
                olderCursor: nil,
                hasOlder: false,
                snapshotRevision: 2,
                requestGeneration: query.requestGeneration
            )
        }
        return HistoryPage(
            turns: [Self.turn(id: "turn-current", sequence: 2)],
            olderCursor: "older-cursor",
            hasOlder: true,
            snapshotRevision: 1,
            requestGeneration: query.requestGeneration
        )
    }

    func issueWebSocketTicket() async -> String { "ticket" }

    func hasDelayedOlderRequest() -> Bool { olderContinuation != nil }

    func resumeOlderRequest() {
        olderContinuation?.resume()
        olderContinuation = nil
    }

    static func turn(id: String, sequence: Int64) -> ConversationTurn {
        ConversationTurn(
            id: id,
            sessionID: "session-1",
            sequence: sequence,
            revision: 1,
            userMessage: ChatMessage(
                id: "message-\(id)",
                role: .user,
                text: id,
                createdAt: Date(timeIntervalSince1970: TimeInterval(sequence))
            ),
            status: .completed,
            startedAt: Date(timeIntervalSince1970: TimeInterval(sequence))
        )
    }
}

actor ConversationRealtimeServiceStub: ConversationRealtimeStreaming {
    private var subscriptions = 0
    private var continuations: [
        String: AsyncThrowingStream<ConversationRealtimeSignal, Error>.Continuation
    ] = [:]

    func events(
        sessionID: String
    ) async -> AsyncThrowingStream<ConversationRealtimeSignal, Error> {
        let (stream, continuation) = AsyncThrowingStream.makeStream(
            of: ConversationRealtimeSignal.self,
            throwing: Error.self
        )
        subscriptions += 1
        continuations[sessionID] = continuation
        continuation.onTermination = { [weak self] _ in
            Task { await self?.markTerminated(sessionID: sessionID) }
        }
        return stream
    }

    func subscriptionCount() -> Int { subscriptions }

    func finish(sessionID: String) {
        continuations[sessionID]?.finish(throwing: CocoaError(.fileReadUnknown))
    }

    func hasSubscriber(sessionID: String) -> Bool {
        continuations[sessionID] != nil
    }

    func yield(_ signal: ConversationRealtimeSignal) {
        continuations[signal.sessionID]?.yield(signal)
    }

    private var terminatedSessionIDs: Set<String> = []

    func wasTerminated(sessionID: String) -> Bool {
        terminatedSessionIDs.contains(sessionID)
    }

    private func markTerminated(sessionID: String) {
        continuations.removeValue(forKey: sessionID)
        terminatedSessionIDs.insert(sessionID)
    }
}
