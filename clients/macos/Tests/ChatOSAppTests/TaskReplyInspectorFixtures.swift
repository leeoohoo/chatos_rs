import ChatOSCore
import Combine
import Foundation
import XCTest
@testable import ChatOSApp

actor TaskReplyInspectorServiceStub: MessageTaskGraphServicing {
    let failRunRequest: Bool
    let failRetryRequest: Bool
    let latestRunID: String?
    let fetchTaskDelayMilliseconds: Int
    let delayRetryRequest: Bool
    let taskStatus: String
    let prerequisiteTaskIDs: [String]
    let stalledTool: Bool
    let delayRunRequest: Bool
    let delayFirstTaskRequest: Bool
    private var taskCalls = 0
    private var runCalls = 0
    private var runIDs: [String] = []
    private var retryTaskIDs: [String] = []
    private var retryContinuation: CheckedContinuation<Void, Never>?
    private var runContinuation: CheckedContinuation<Void, Never>?
    private var taskContinuation: CheckedContinuation<Void, Never>?
    private var restarts = 0

    init(
        failRunRequest: Bool = false,
        failRetryRequest: Bool = false,
        latestRunID: String? = "run-1",
        fetchTaskDelayMilliseconds: Int = 0,
        delayRetryRequest: Bool = false,
        taskStatus: String = "succeeded",
        prerequisiteTaskIDs: [String] = [],
        stalledTool: Bool = false,
        delayRunRequest: Bool = false,
        delayFirstTaskRequest: Bool = false
    ) {
        self.failRunRequest = failRunRequest
        self.failRetryRequest = failRetryRequest
        self.latestRunID = latestRunID
        self.fetchTaskDelayMilliseconds = fetchTaskDelayMilliseconds
        self.delayRetryRequest = delayRetryRequest
        self.taskStatus = taskStatus
        self.prerequisiteTaskIDs = prerequisiteTaskIDs
        self.stalledTool = stalledTool
        self.delayRunRequest = delayRunRequest
        self.delayFirstTaskRequest = delayFirstTaskRequest
    }

    func callCounts() -> (fetchTask: Int, fetchRun: Int) {
        (taskCalls, runCalls)
    }

    func requestedRunIDs() -> [String] {
        runIDs
    }

    func retriedTaskIDs() -> [String] {
        retryTaskIDs
    }

    func restartCount() -> Int { restarts }

    func hasPendingRetryRequest() -> Bool {
        retryContinuation != nil
    }

    func hasPendingTaskRequest() -> Bool {
        taskContinuation != nil
    }

    func hasPendingRunRequest() -> Bool {
        runContinuation != nil
    }

    func resumeRetryRequest() {
        retryContinuation?.resume()
        retryContinuation = nil
    }

    func resumeRunRequest() {
        runContinuation?.resume()
        runContinuation = nil
    }

    func resumeTaskRequest() {
        taskContinuation?.resume()
        taskContinuation = nil
    }

    func fetchGraph(
        messageID: String,
        lookup: MessageTaskLookup?
    ) async throws -> MessageTaskGraphSnapshot {
        MessageTaskGraphSnapshot(
            rootTaskIDs: [],
            nodes: [],
            edges: [],
            sourceSessionID: "session-1"
        )
    }

    func fetchTask(
        messageID: String,
        taskID: String,
        lookup: MessageTaskLookup?
    ) async throws -> MessageTask {
        taskCalls += 1
        if delayFirstTaskRequest, taskCalls == 1 {
            await withCheckedContinuation { continuation in
                taskContinuation = continuation
            }
        }
        if fetchTaskDelayMilliseconds > 0 {
            try await Task.sleep(for: .milliseconds(fetchTaskDelayMilliseconds))
        }
        return task(id: taskID)
    }

    func fetchRun(
        messageID: String,
        runID: String,
        lookup: MessageTaskLookup?,
        includeEvents: Bool,
        eventLimit: Int,
        eventOffset: Int
    ) async throws -> MessageTaskRunDetail {
        runCalls += 1
        runIDs.append(runID)
        if delayRunRequest {
            await withCheckedContinuation { continuation in
                runContinuation = continuation
            }
        }
        if failRunRequest {
            throw TaskReplyInspectorStubError.runUnavailable
        }
        return MessageTaskRunDetail(
            task: task(),
            run: MessageTaskRun(
                id: runID,
                taskID: "task-1",
                status: "succeeded",
                resultSummary: "完成",
                reportContent: "模型输出"
            ),
            events: []
        )
    }

    func retryRun(
        messageID: String,
        taskID: String,
        lookup: MessageTaskLookup?,
        instruction: String?
    ) async throws -> MessageTaskRun {
        retryTaskIDs.append(taskID)
        if delayRetryRequest {
            await withCheckedContinuation { continuation in
                retryContinuation = continuation
            }
        }
        if failRetryRequest {
            throw TaskReplyInspectorStubError.retryRejected
        }
        return MessageTaskRun(id: "retry-\(taskID)", taskID: taskID)
    }

    func cancelTask(
        messageID: String,
        taskID: String,
        lookup: MessageTaskLookup?,
        reason: String?
    ) async throws {}

    func restartTask(
        messageID: String,
        taskID: String,
        lookup: MessageTaskLookup?,
        reason: String
    ) async throws -> MessageTaskRun {
        restarts += 1
        return MessageTaskRun(id: "pending-restart", taskID: taskID, status: "pending")
    }

    func task(id: String = "task-1") -> MessageTask {
        MessageTask(
            id: id,
            title: "任务一",
            status: taskStatus,
            processLog: "[2026-09-08 10:00] 开始\n执行完成",
            lastRunID: latestRunID,
            lastRun: stalledTool ? MessageTaskLastRunSummary(
                id: latestRunID ?? "run-1",
                status: "waiting_tool_result",
                activity: MessageTaskRunActivity(
                    kind: .waitingTool,
                    operation: "Browser · navigate",
                    startedAt: Date().addingTimeInterval(-120),
                    lastProgressAt: Date().addingTimeInterval(-120)
                )
            ) : nil,
            prerequisiteTaskIDs: prerequisiteTaskIDs
        )
    }
}

actor TaskReplyInspectorRealtimeServiceStub: ConversationRealtimeStreaming {
    private var continuations: [
        String: AsyncThrowingStream<ConversationRealtimeSignal, Error>.Continuation
    ] = [:]

    func events(
        sessionID: String
    ) -> AsyncThrowingStream<ConversationRealtimeSignal, Error> {
        let (stream, continuation) = AsyncThrowingStream.makeStream(
            of: ConversationRealtimeSignal.self,
            throwing: Error.self
        )
        continuations[sessionID] = continuation
        return stream
    }

    func hasSubscriber(sessionID: String) -> Bool {
        continuations[sessionID] != nil
    }

    func yield(_ signal: ConversationRealtimeSignal) {
        continuations[signal.sessionID]?.yield(signal)
    }
}

private enum TaskReplyInspectorStubError: LocalizedError {
    case runUnavailable
    case retryRejected

    var errorDescription: String? {
        switch self {
        case .runUnavailable: "Run 暂时不可用"
        case .retryRejected: "重试被拒绝"
        }
    }
}
