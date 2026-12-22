import ChatOSCore
import Foundation

extension PostgresAgentGroupChatStore {
    public func applyManagerTodoUpdate(
        expected: LocalAgentTodo, manager: String, runID: String, update: LocalAgentTodoUpdate,
        sources: [LocalAgentTodoSourceDraft], dependencies: [LocalAgentTodoDependencyDraft]?, nowUnixMs: Int64
    ) throws -> LocalAgentTodo {
        let owner = expected.ownerUserID
        let agent = expected.agentID
        let id = expected.id
        return try transaction {
            guard let room = try readRoom(ownerUserID: owner, roomID: expected.teamRoomID),
                  room.status == .active, room.projectManagerAgentID == manager else {
                throw AgentGroupChatError.permissionDenied
            }
            guard try readTodo(ownerUserID: owner, agentID: agent, todoID: id) == expected else {
                throw AgentGroupChatError.conflict
            }
            let todo = try updateAgentTodo(ownerUserID: owner, agentID: agent, todoID: id,
                                           update: update, nowUnixMs: nowUnixMs)
            if !sources.isEmpty {
                _ = try linkAgentTodoSources(ownerUserID: owner, agentID: agent, todoID: id,
                                             sources: sources, nowUnixMs: nowUnixMs)
            }
            if let dependencies {
                _ = try setAgentTodoDependencies(ownerUserID: owner, agentID: agent, todoID: id,
                                                  dependencies: dependencies, nowUnixMs: nowUnixMs)
            }
            if todo.status == .cancelled, expected.status != .cancelled {
                _ = try appendAgentTodoProgress(
                    ownerUserID: owner, agentID: agent, todoID: id, kind: .cancelled, runID: runID,
                    stage: "cancelled", detail: "项目经理已停止该任务。", assetUpdateSuggestions: [], nowUnixMs: nowUnixMs
                )
                _ = try enqueueAgentTodoStatus(ownerUserID: owner, agentID: agent, todoID: id,
                                                excludingAgentID: manager, nowUnixMs: nowUnixMs)
            } else if todo.status == .pending, agent != manager {
                _ = try enqueueAgentTodoReady(ownerUserID: owner, agentID: agent, todoID: id, nowUnixMs: nowUnixMs)
            }
            return todo
        }
    }

    func archiveTodoAttempt(_ todo: LocalAgentTodo, nowUnixMs: Int64) throws {
        guard let delivery = try AgentDeliveryRepository.latestTodoAttempts(
            database, ownerUserID: todo.ownerUserID, todoIDsJSON: encodeStrings([todo.id]),
            preparedStatement: recordPreparedStatement
        )[todo.id]?.delivery else { return }
        let snapshots = try listTodoTeamAssetSnapshots(ownerUserID: todo.ownerUserID, todoID: todo.id)
        try execute("""
            INSERT INTO local_agent_todo_attempt_history
            (owner_user_id, todo_id, delivery_id, todo_json, snapshots_json, archived_at_unix_ms)
            VALUES (?, ?, ?, ?, ?, ?)
            ON CONFLICT DO NOTHING
            """, [.text(todo.ownerUserID), .text(todo.id), .text(delivery.id),
                  .text(try encodeJSON(todo)), .text(try encodeJSON(snapshots)), .integer(nowUnixMs)])
        try execute("DELETE FROM local_agent_todo_asset_snapshots WHERE owner_user_id = ? AND todo_id = ?",
                    [.text(todo.ownerUserID), .text(todo.id)])
    }
}
