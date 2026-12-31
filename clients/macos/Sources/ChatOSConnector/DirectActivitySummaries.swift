import ChatOSCore
import Foundation

private struct ActivityQuery: Encodable, Sendable {
    let type = "batch_direct_activity"
    let owner_user_id, agent_id: String
    let targets: [Target]
    struct Target: Encodable, Sendable {
        let room_id, message_id, graph_id, task_id: String
    }
}

private struct ActivityPage: Decodable, Sendable {
    let type: String
    let items: [Row]
    struct Row: Decodable, Sendable {
        let graph_id, task_id, title, status: String
        let run_id, run_status: String?
        let updated_at_unix_ms, version: Int64
        let held: Bool
        let operation_in_flight: Bool?

        func pauseStatus(room: DirectRoomExecutionState) -> String? {
            guard held, !AgentTaskState.ended(status) else { return nil }
            // A hold stops new claims. Older hosts only report in-flight tools
            // at room level, and a pending tool batch alone is not a claim.
            if let operation_in_flight { return operation_in_flight ? "pausing" : "paused" }
            if run_status == "model_running" { return "pausing" }
            if run_status == "waiting_tool_result", room == .pausing { return "pausing" }
            return "paused"
        }
    }
}

extension NativeLocalAgentDirectProjectTasks {
    /// A durable blocked report survives Host retention. Only a live version
    /// of that same task can enable cancellation in the history panel.
    public func refreshBlockedActivities(
        _ page: [LocalAgentDirectTaskActivity], owner: String, agent: String
    ) async throws -> [LocalAgentDirectTaskActivity] {
        let blocked = page.filter { $0.taskStatus == "blocked" }
        guard !blocked.isEmpty else { return page }
        let store = try await groupChat.store()
        var requests: [(LocalAgentDirectTaskRequest, Bool)] = []
        for item in blocked {
            guard let request = try await store.directTaskRequest(ownerUserID: owner, graphID: item.id),
                  request.source.agentID == agent, request.source.roomID == item.roomID,
                  request.source.triggerMessageID == item.sourceMessageID,
                  try await store.activeDirectTaskProfile(request) != nil else { continue }
            requests.append((request, true))
        }
        let rows = try await activitySummaries(requests, owner: owner, agent: agent, roomStates: [:])
        return page.map { item in
            rows.first { $0.id == item.id && $0.version != nil } ?? item
        }
    }

    func activitySummaries(
        _ requests: [(LocalAgentDirectTaskRequest, Bool)], owner: String, agent: String,
        roomStates: [String: DirectRoomExecutionState]
    ) async throws -> [LocalAgentDirectTaskActivity] {
        var result: [LocalAgentDirectTaskActivity] = []
        for start in stride(from: 0, to: requests.count, by: 64) {
            try Task.checkCancellation()
            let slice = requests[start..<min(start + 64, requests.count)]
            let targets = slice.map { pair in
                let request = pair.0
                return ActivityQuery.Target(room_id: request.source.roomID, message_id: request.source.triggerMessageID,
                                            graph_id: request.graphID, task_id: request.taskID)
            }
            let page: ActivityPage = try await client.host.request(ActivityQuery(
                owner_user_id: owner, agent_id: agent, targets: targets
            ))
            guard page.type == "direct_activities" else { throw NativeLocalAgentHostError.invalidResponse }
            let rows = Dictionary(grouping: page.items, by: \.graph_id)
            for (request, published) in slice {
                let source = request.source
                guard source.ownerUserID == owner, source.agentID == agent else { continue }
                let room = roomStates[source.roomID] ?? .active
                guard let matches = rows[request.graphID], matches.count == 1,
                      let row = matches.first, row.task_id == request.taskID else {
                    guard case let .object(command) = request.command,
                          case let .array(tasks)? = command["tasks"], case let .object(task)? = tasks.first,
                          case let .string(title)? = task["title"] else { continue }
                    result.append(.init(id: request.graphID, roomID: source.roomID, sourceMessageID: source.triggerMessageID,
                        projectName: request.displayName, title: title, taskStatus: published ? "unavailable" : nil,
                        runStatus: room == .paused ? "paused" : nil, activity: nil))
                    continue
                }
                let runStatus = row.pauseStatus(room: room) ?? row.run_status
                let detail: String? = switch runStatus {
                case "waiting_tool_result": "正在执行本地工具"
                case "waiting_user": "等待你的回复"
                case "needs_review": "需要检查执行结果"
                case "retry_scheduled": "等待本地重试"
                case "model_running": "正在准备模型请求"
                default: nil
                }
                let kind: PetActivityKind = switch row.status {
                case "succeeded": .succeeded
                case "failed": .failed
                case "blocked": .blocked
                case "cancelled": .cancelled
                default: row.run_status == "waiting_user" ? .waitingForUser :
                    (row.run_status == "needs_review" ? .reviewing : .working)
                }
                let activity = PetActivity(
                    id: "local-task:" + row.task_id, source: .taskExecution, kind: kind,
                    title: row.title, detail: detail,
                    route: .init(projectID: request.project?.id, taskID: row.task_id, runID: row.run_id),
                    updatedAt: Date(timeIntervalSince1970: Double(row.updated_at_unix_ms) / 1000)
                )
                result.append(.init(id: request.graphID, roomID: source.roomID, sourceMessageID: source.triggerMessageID,
                    projectName: request.displayName, title: row.title, taskStatus: row.status,
                    runStatus: runStatus, activity: activity, version: UInt64(exactly: row.version)))
            }
        }
        return result
    }
}

extension NativeLocalAgentMessageTaskGraphService {
    /// The pet and the process sheet inspect a run independently of the room.
    /// Do not turn an unclaimed tool in a paused batch into live progress.
    func directTaskIsPaused(_ task: LocalAgentTaskRecord, runID: String) async -> Bool {
        guard task.sourceEntityType == "agent_direct_message", task.activeRunID == runID,
              let room = Self.string("agent_direct_room_id", in: task.input),
              let agent = Self.string("agent_id", in: task.input) else { return false }
        let query = ActivityQuery(owner_user_id: task.ownerUserID, agent_id: agent, targets: [
            .init(room_id: room, message_id: task.sourceEntityID, graph_id: task.graphID, task_id: task.taskID)
        ])
        guard let page: ActivityPage = try? await client.host.request(query),
              page.type == "direct_activities", page.items.count == 1, let row = page.items.first,
              row.graph_id == task.graphID, row.task_id == task.taskID, row.run_id == runID else { return false }
        if row.held, row.operation_in_flight == nil, row.run_status == "waiting_tool_result" {
            let key = DirectRoomKey(owner: task.ownerUserID, room: room)
            guard let state = try? await client.hostPause(key, nil), state.paused else { return false }
            return row.pauseStatus(room: state.draining ? .pausing : .paused) == "paused"
        }
        return row.pauseStatus(room: .active) == "paused"
    }
}
