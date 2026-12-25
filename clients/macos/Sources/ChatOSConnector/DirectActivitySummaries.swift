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
    }
}

extension NativeLocalAgentDirectProjectTasks {
    func activitySummaries(
        _ requests: [(LocalAgentDirectTaskRequest, Bool)], owner: String, agent: String, pausedRooms: Set<String>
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
                let paused = pausedRooms.contains(source.roomID)
                guard let matches = rows[request.graphID], matches.count == 1,
                      let row = matches.first, row.task_id == request.taskID else {
                    guard case let .object(command) = request.command,
                          case let .array(tasks)? = command["tasks"], case let .object(task)? = tasks.first,
                          case let .string(title)? = task["title"] else { continue }
                    result.append(.init(id: request.graphID, roomID: source.roomID, sourceMessageID: source.triggerMessageID,
                        projectName: request.displayName, title: title, taskStatus: published ? "unavailable" : nil,
                        runStatus: paused ? "paused" : nil, activity: nil))
                    continue
                }
                let detail: String? = switch row.run_status {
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
                let held = row.held && !LocalAgentDirectTaskActivity.isTerminal(row.status)
                result.append(.init(id: request.graphID, roomID: source.roomID, sourceMessageID: source.triggerMessageID,
                    projectName: request.displayName, title: row.title, taskStatus: row.status,
                    runStatus: held ? "paused" : row.run_status, activity: activity))
            }
        }
        return result
    }
}
