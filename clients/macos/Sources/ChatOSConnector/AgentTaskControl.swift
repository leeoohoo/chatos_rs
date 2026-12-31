import ChatOSCore
import Foundation

/// Each entry point verifies its own grant before reaching the same Host
/// version check, run cancellation and durable receipt.
enum AgentTaskCancellationOrigin {
    case message(LocalAgentChatRunContext)
    case activity
    case voice

    var reason: String {
        switch self {
        case .message: "agent_cancelled_direct_task"
        case .activity: "user_cancelled_direct_task"
        case .voice: "user_cancelled_voice_task"
        }
    }
}

extension NativeLocalAgentDirectProjectTasks {
    public func cancelActivity(
        ownerUserID owner: String, agentID: String, activity: LocalAgentDirectTaskActivity
    ) async throws {
        let store = try await groupChat.store()
        guard let version = activity.version, version > 0, !activity.isTerminal,
              let request = try await store.directTaskRequest(ownerUserID: owner, graphID: activity.id),
              request.graphID == activity.id, request.source.ownerUserID == owner,
              request.source.agentID == agentID, request.source.roomID == activity.roomID,
              request.source.triggerMessageID == activity.sourceMessageID,
              try await store.activeDirectTaskProfile(request) != nil else { throw AgentGroupChatError.permissionDenied }
        _ = try await cancelVerified(request, version: version, origin: .activity, store: store)
    }

    func cancelVerified(
        _ request: LocalAgentDirectTaskRequest, version: UInt64, origin: AgentTaskCancellationOrigin,
        store: PostgresAgentGroupChatStore
    ) async throws -> LocalAgentTaskRecord {
        let owner = request.source.ownerUserID
        let task = try await ensureGraph(request, createIfMissing: false).tasks[0]
        if let connector, await connector.state.user?.id != owner { throw AgentGroupChatError.permissionDenied }
        guard try await store.activeDirectTaskProfile(request) != nil else { throw AgentGroupChatError.permissionDenied }
        if case let .message(context) = origin, try await !store.canControlDirectTask(request, from: context) {
            throw AgentGroupChatError.permissionDenied
        }
        if task.status != "cancelled" {
            guard task.directCancellable, task.version == version else { throw AgentGroupChatError.conflict }
            try Task.checkCancellation()
            let changed = try await client.cancel(ownerUserID: owner, taskID: task.taskID, expectedVersion: version,
                                                  reason: origin.reason)
            try validate(changed, for: request)
            guard changed.tasks[0].status == "cancelled", changed.tasks[0].version > version,
                  changed.tasks[0].activeRunID == nil else { throw NativeLocalAgentHostError.invalidResponse }
        }
        let result = try await confirmCancellation(request, runID: task.activeRunID, store: store)
        await wakeWorker()
        return result
    }

    func confirmCancellation(
        _ request: LocalAgentDirectTaskRequest, runID: String? = nil, successor: String? = nil,
        store: PostgresAgentGroupChatStore
    ) async throws -> LocalAgentTaskRecord {
        let task = try await ensureGraph(request, createIfMissing: false).tasks[0]
        guard task.status == "cancelled", task.activeRunID == nil,
              runID == nil || runID == task.terminalRunID else {
            throw NativeLocalAgentHostError.invalidResponse
        }
        if let successor, task.replacementTaskIDs != [successor] {
            throw NativeLocalAgentHostError.invalidResponse
        }
        if let id = task.terminalRunID {
            let run = try await client.run(ownerUserID: request.source.ownerUserID, runID: id)
            guard run.runID == id, run.ownerUserID == request.source.ownerUserID, run.ownerEntityType == "task",
                  run.ownerEntityID == task.taskID, run.status == "cancelled" else {
                throw NativeLocalAgentHostError.invalidResponse
            }
            // The durable cancellation event remains a fallback if the app exits here.
            await releaseRun(id)
        }
        if try await store.publishDirectCancellation(request, task: task) { await notifyRoom(request.source) }
        return task
    }
}
