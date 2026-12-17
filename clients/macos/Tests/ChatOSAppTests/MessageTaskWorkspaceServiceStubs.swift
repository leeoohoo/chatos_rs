import ChatOSCore
import Foundation
import XCTest
@testable import ChatOSApp

actor CancellationMessageTaskGraphServiceStub: MessageTaskGraphServicing {
    private var cancelledID: String?
    var reason: String?

    func cancelledTaskID() -> String? { cancelledID }
    func cancellationReason() -> String? { reason }

    func fetchGraph(
        messageID _: String,
        lookup _: MessageTaskLookup?
    ) async throws -> MessageTaskGraphSnapshot {
        .workspaceEmpty
    }

    func fetchTask(
        messageID _: String,
        taskID: String,
        lookup _: MessageTaskLookup?
    ) async throws -> MessageTask {
        MessageTask(id: taskID, title: "正在执行的任务", status: "running")
    }

    func fetchRun(
        messageID _: String,
        runID: String,
        lookup _: MessageTaskLookup?,
        includeEvents _: Bool,
        eventLimit _: Int,
        eventOffset _: Int
    ) async throws -> MessageTaskRunDetail {
        let task = MessageTask(id: "task-running", title: "正在执行的任务", status: "running")
        return .init(task: task, run: .init(id: runID, taskID: task.id), events: [])
    }

    func retryRun(
        messageID _: String,
        taskID: String,
        lookup _: MessageTaskLookup?,
        instruction _: String?
    ) async throws -> MessageTaskRun {
        .init(id: "retry-\(taskID)", taskID: taskID)
    }

    func cancelTask(
        messageID _: String,
        taskID: String,
        lookup _: MessageTaskLookup?,
        reason: String?
    ) async throws {
        cancelledID = taskID
        self.reason = reason
    }
}

actor NeverEndingWorkspaceRealtimeServiceStub: ConversationRealtimeStreaming {
    func events(
        sessionID _: String
    ) -> AsyncThrowingStream<ConversationRealtimeSignal, Error> {
        AsyncThrowingStream { _ in }
    }
}

actor DelayedWorkspaceRefreshInspectorServiceStub: MessageTaskGraphServicing {
    var taskRequestCount = 0
    private var refreshContinuation: CheckedContinuation<Void, Never>?

    func hasDelayedRefreshRequest() -> Bool { refreshContinuation != nil }

    func resumeRefreshRequest() {
        refreshContinuation?.resume()
        refreshContinuation = nil
    }

    func fetchGraph(
        messageID _: String,
        lookup _: MessageTaskLookup?
    ) async throws -> MessageTaskGraphSnapshot {
        .workspacePopulated
    }

    func fetchTask(
        messageID _: String,
        taskID: String,
        lookup _: MessageTaskLookup?
    ) async throws -> MessageTask {
        taskRequestCount += 1
        if taskRequestCount == 2 {
            await withCheckedContinuation { continuation in
                refreshContinuation = continuation
            }
        }
        return MessageTask(id: taskID, title: "任务", status: "running")
    }

    func fetchRun(
        messageID _: String,
        runID: String,
        lookup _: MessageTaskLookup?,
        includeEvents _: Bool,
        eventLimit _: Int,
        eventOffset _: Int
    ) async throws -> MessageTaskRunDetail {
        let task = MessageTask(id: "task-1", title: "任务", status: "running")
        return .init(task: task, run: .init(id: runID, taskID: task.id), events: [])
    }

    func retryRun(
        messageID _: String,
        taskID: String,
        lookup _: MessageTaskLookup?,
        instruction _: String?
    ) async throws -> MessageTaskRun {
        .init(id: "retry-\(taskID)", taskID: taskID)
    }

    func cancelTask(
        messageID _: String,
        taskID _: String,
        lookup _: MessageTaskLookup?,
        reason _: String?
    ) async throws {}
}

actor NonCancellableInspectorMessageTaskGraphServiceStub: MessageTaskGraphServicing {
    private var taskContinuation: CheckedContinuation<Void, Never>?

    func hasDelayedTaskRequest() -> Bool { taskContinuation != nil }

    func resumeTaskRequest() {
        taskContinuation?.resume()
        taskContinuation = nil
    }

    func fetchGraph(
        messageID _: String,
        lookup _: MessageTaskLookup?
    ) async throws -> MessageTaskGraphSnapshot {
        .workspaceEmpty
    }

    func fetchTask(
        messageID _: String,
        taskID: String,
        lookup _: MessageTaskLookup?
    ) async throws -> MessageTask {
        await withCheckedContinuation { continuation in
            taskContinuation = continuation
        }
        return MessageTask(id: taskID, title: "迟到详情", status: "completed")
    }

    func fetchRun(
        messageID _: String,
        runID: String,
        lookup _: MessageTaskLookup?,
        includeEvents _: Bool,
        eventLimit _: Int,
        eventOffset _: Int
    ) async throws -> MessageTaskRunDetail {
        let task = MessageTask(id: "task-a", title: "任务 A", status: "completed")
        return .init(task: task, run: .init(id: runID, taskID: task.id), events: [])
    }

    func retryRun(
        messageID _: String,
        taskID: String,
        lookup _: MessageTaskLookup?,
        instruction _: String?
    ) async throws -> MessageTaskRun {
        .init(id: "retry-\(taskID)", taskID: taskID)
    }

    func cancelTask(
        messageID _: String,
        taskID _: String,
        lookup _: MessageTaskLookup?,
        reason _: String?
    ) async throws {}
}

actor SequencedInspectorMessageTaskGraphServiceStub: MessageTaskGraphServicing {
    var taskRequestCount = 0
    private var modelOutputRequestCount = 0

    func requestCounts() -> (task: Int, modelOutput: Int) {
        (taskRequestCount, modelOutputRequestCount)
    }

    func fetchGraph(
        messageID _: String,
        lookup _: MessageTaskLookup?
    ) async throws -> MessageTaskGraphSnapshot {
        .workspaceEmpty
    }

    func fetchTask(
        messageID _: String,
        taskID: String,
        lookup _: MessageTaskLookup?
    ) async throws -> MessageTask {
        taskRequestCount += 1
        return MessageTask(
            id: taskID,
            title: "服务端任务详情",
            status: "completed",
            lastRunID: "run-a"
        )
    }

    func fetchRun(
        messageID _: String,
        runID: String,
        lookup _: MessageTaskLookup?,
        includeEvents _: Bool,
        eventLimit _: Int,
        eventOffset _: Int
    ) async throws -> MessageTaskRunDetail {
        modelOutputRequestCount += 1
        let task = MessageTask(
            id: "task-a",
            title: "服务端任务详情",
            status: "completed",
            lastRunID: runID
        )
        return .init(
            task: task,
            run: .init(id: runID, taskID: task.id, reportContent: "完成"),
            events: []
        )
    }

    func retryRun(
        messageID _: String,
        taskID: String,
        lookup _: MessageTaskLookup?,
        instruction _: String?
    ) async throws -> MessageTaskRun {
        .init(id: "retry-\(taskID)", taskID: taskID)
    }

    func cancelTask(
        messageID _: String,
        taskID _: String,
        lookup _: MessageTaskLookup?,
        reason _: String?
    ) async throws {}
}

actor DelayedRetryMessageTaskGraphServiceStub: MessageTaskGraphServicing {
    private var retryContinuation: CheckedContinuation<Void, Never>?

    func hasDelayedRetry() -> Bool { retryContinuation != nil }

    func resumeRetry() {
        retryContinuation?.resume()
        retryContinuation = nil
    }

    func fetchGraph(
        messageID _: String,
        lookup _: MessageTaskLookup?
    ) async throws -> MessageTaskGraphSnapshot {
        .workspaceEmpty
    }

    func fetchTask(
        messageID _: String,
        taskID: String,
        lookup _: MessageTaskLookup?
    ) async throws -> MessageTask {
        MessageTask(
            id: taskID,
            title: taskID == "task-a" ? "任务 A" : "任务 B",
            status: taskID == "task-a" ? "failed" : "completed",
            lastRunID: taskID == "task-a" ? "run-a" : "run-b"
        )
    }

    func fetchRun(
        messageID _: String,
        runID: String,
        lookup _: MessageTaskLookup?,
        includeEvents _: Bool,
        eventLimit _: Int,
        eventOffset _: Int
    ) async throws -> MessageTaskRunDetail {
        let taskID = runID == "run-a" ? "task-a" : "task-b"
        let task = try await fetchTask(messageID: "", taskID: taskID, lookup: nil)
        return .init(
            task: task,
            run: .init(id: runID, taskID: taskID),
            events: []
        )
    }

    func retryRun(
        messageID _: String,
        taskID: String,
        lookup _: MessageTaskLookup?,
        instruction _: String?
    ) async throws -> MessageTaskRun {
        await withCheckedContinuation { continuation in
            retryContinuation = continuation
        }
        return .init(id: "retry-\(taskID)", taskID: taskID)
    }

    func cancelTask(
        messageID _: String,
        taskID _: String,
        lookup _: MessageTaskLookup?,
        reason _: String?
    ) async throws {}
}

actor DelayedPollingMessageTaskGraphServiceStub: MessageTaskGraphServicing {
    private var graphContinuation: CheckedContinuation<Void, Never>?

    func fetchGraph(
        messageID: String,
        lookup: MessageTaskLookup?
    ) async throws -> MessageTaskGraphSnapshot {
        await withCheckedContinuation { continuation in
            graphContinuation = continuation
        }
        return .workspacePopulated
    }

    func hasDelayedGraphRequest() -> Bool { graphContinuation != nil }

    func resumeGraphRequest() {
        graphContinuation?.resume()
        graphContinuation = nil
    }

    func fetchTask(
        messageID: String,
        taskID: String,
        lookup: MessageTaskLookup?
    ) async throws -> MessageTask {
        MessageTask(id: taskID, title: "Task", status: "completed")
    }

    func fetchRun(
        messageID: String,
        runID: String,
        lookup: MessageTaskLookup?,
        includeEvents: Bool,
        eventLimit: Int,
        eventOffset: Int
    ) async throws -> MessageTaskRunDetail {
        let task = MessageTask(id: "task-1", title: "Task", status: "completed")
        return .init(task: task, run: .init(id: runID, taskID: task.id), events: [])
    }

    func retryRun(
        messageID: String,
        taskID: String,
        lookup: MessageTaskLookup?,
        instruction: String?
    ) async throws -> MessageTaskRun {
        .init(id: "retry-\(taskID)", taskID: taskID)
    }

    func cancelTask(
        messageID: String,
        taskID: String,
        lookup: MessageTaskLookup?,
        reason: String?
    ) async throws {}
}
