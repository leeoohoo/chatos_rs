import ChatOSAgentRuntime
import ChatOSCore
import Foundation

public enum LocalAgentTodoWakeupState: Sendable, Equatable {
    case queued
    case dispatching
    case retrying
    case failed
}

extension PostgresAgentGroupChatStore {
    public func todoWakeupStates(
        ownerUserID: String,
        teamRoomID: String
    ) throws -> [String: LocalAgentTodoWakeupState] {
        let candidates = try todoWakeupRuns(ownerUserID: ownerUserID, teamRoomID: teamRoomID, todoID: nil)
        return Dictionary(uniqueKeysWithValues: candidates.compactMap { candidate in
            switch candidate.status {
            case .pending: return (candidate.todoID, .queued)
            case .running:
                return (candidate.todoID, candidate.retrying ? .retrying : .dispatching)
            case .failed:
                return candidate.run?.canRetryTodoWakeup == true ? (candidate.todoID, .failed) : nil
            default: return nil
            }
        })
    }

    // Retry only the latest ready notification for the still-pending Todo. It is claimed via
    // the ordinary manager queue, which resumes the original Run under the per-Agent lease.
    func requeueTodoWakeup(
        ownerUserID: String,
        teamRoomID: String,
        todoID: String,
        nowUnixMs: Int64
    ) throws {
        try AgentGroupChatValidation.identifier(todoID, field: "todoID")
        try transaction {
            guard let candidate = try todoWakeupRuns(
                ownerUserID: ownerUserID, teamRoomID: teamRoomID, todoID: todoID
            ).first, candidate.status == .failed, var run = candidate.run, run.canRetryTodoWakeup else {
                throw AgentGroupChatError.conflict
            }

            run.checkpoint.status = .paused
            run.contextRetryAtUnixMs = nil
            run.events.append(.init(
                kind: "retry_authorized", detail: "Human 已请求重试 Todo 就绪通知。",
                modelCalls: run.checkpoint.modelCalls
            ))
            run.updatedAtUnixMs = max(nowUnixMs, run.updatedAtUnixMs)
            try saveRunInTransaction(run)
            try execute(
                """
                UPDATE project_agent_deliveries
                SET status = 'pending', last_error = NULL, completed_at_unix_ms = NULL,
                    claimed_at_unix_ms = NULL
                WHERE owner_user_id = ? AND id = ? AND status = 'failed'
                """,
                [.text(ownerUserID), .text(run.context.deliveryID)]
            )
            guard database.changes == 1 else { throw AgentGroupChatError.conflict }
        }
    }

    func teamRoomForTodoWakeup(ownerUserID: String, deliveryID: String) throws -> String? {
        try query(
            """
            SELECT todo.team_room_id FROM local_agent_todo_event_recipients event
            JOIN local_agent_todos todo
              ON todo.owner_user_id = event.owner_user_id AND todo.id = event.todo_id
            WHERE event.owner_user_id = ? AND event.delivery_id = ? AND event.event_kind = 'ready'
            LIMIT 1
            """,
            [.text(ownerUserID), .text(deliveryID)]
        ) { Self.string($0, 0) }.first
    }

    private func todoWakeupRuns(
        ownerUserID: String,
        teamRoomID: String,
        todoID: String?
    ) throws -> [(todoID: String, status: ProjectAgentDeliveryStatus, retrying: Bool, run: LocalAgentGroupChatRun?)] {
        try AgentGroupChatValidation.identifier(ownerUserID, field: "ownerUserID")
        try AgentGroupChatValidation.identifier(teamRoomID, field: "teamRoomID")
        return try query(
            """
            SELECT todo.id, delivery.status,
                   (run.run_json::json #>> '{contextRetryAtUnixMs}')::bigint IS NOT NULL,
                   CASE WHEN delivery.status = 'failed' THEN run.run_json END
            FROM local_agent_todos todo
            JOIN project_agent_rooms team ON team.owner_user_id = todo.owner_user_id
              AND team.id = todo.team_room_id AND team.status = 'active'
            JOIN project_agent_room_members assignee ON assignee.owner_user_id = todo.owner_user_id
              AND assignee.room_id = todo.team_room_id AND assignee.agent_id = todo.agent_id
              AND assignee.status = 'active'
            JOIN local_agent_profiles profile ON profile.owner_user_id = todo.owner_user_id
              AND profile.id = todo.agent_id AND profile.status = 'active'
            JOIN local_agent_todo_event_recipients event ON event.insertion_order = (
                SELECT latest.insertion_order FROM local_agent_todo_event_recipients latest
                WHERE latest.owner_user_id = todo.owner_user_id AND latest.todo_id = todo.id
                  AND latest.event_kind = 'ready' AND latest.recipient_agent_id = todo.agent_id
                ORDER BY latest.created_at_unix_ms DESC, latest.insertion_order DESC LIMIT 1
            )
            JOIN project_agent_deliveries delivery ON delivery.owner_user_id = event.owner_user_id
              AND delivery.id = event.delivery_id AND delivery.target_agent_id = todo.agent_id
              AND delivery.trigger_kind = 'todo_status' AND delivery.status IN ('pending', 'running', 'failed')
            LEFT JOIN local_agent_group_chat_runs run ON run.owner_user_id = delivery.owner_user_id
              AND run.delivery_id = delivery.id
            WHERE todo.owner_user_id = ? AND todo.team_room_id = ? AND todo.status = 'pending'
              AND (?::text IS NULL OR todo.id = ?)
              AND NOT EXISTS (
                  SELECT 1 FROM local_agent_todo_dependencies dependency
                  JOIN local_agent_todos prerequisite
                    ON prerequisite.owner_user_id = dependency.owner_user_id
                   AND prerequisite.id = dependency.prerequisite_todo_id
                  WHERE dependency.owner_user_id = todo.owner_user_id
                    AND dependency.todo_id = todo.id AND prerequisite.status != 'completed'
              )
            """,
            [.text(ownerUserID), .text(teamRoomID), .optionalText(todoID), .optionalText(todoID)]
        ) { statement in
            guard let status = ProjectAgentDeliveryStatus(rawValue: Self.string(statement, 1)) else {
                throw AgentGroupChatError.conflict
            }
            return (
                Self.string(statement, 0), status, statement.integer(2) != 0,
                try Self.optionalString(statement, 3).map(AgentGroupChatRowMapper.run)
            )
        }
    }
}
