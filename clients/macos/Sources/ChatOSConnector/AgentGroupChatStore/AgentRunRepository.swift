import ChatOSAgentRuntime
import ChatOSCore
import Foundation

enum AgentRunRepository {
    struct FailedRunUpdate {
        let id: UUID
        let json: String
        let updatedAtUnixMs: Int64
    }

    static func markFailed(
        _ handle: DesktopPostgres,
        ownerUserID: String,
        updates: [FailedRunUpdate],
        preparedStatement: () -> Void
    ) throws -> Int {
        guard !updates.isEmpty else { return 0 }
        let placeholders = Array(repeating: "(?, ?, ?)", count: updates.count)
            .joined(separator: ",")
        let values = updates.flatMap { update in
            [
                AgentGroupChatDatabase.Value.text(update.id.uuidString.lowercased()),
                .text(update.json),
                .integer(update.updatedAtUnixMs),
            ]
        } + [.text(ownerUserID)]
        preparedStatement()
        try AgentGroupChatDatabase.execute(
            handle,
            """
            WITH run_updates(id, run_json, updated_at_unix_ms) AS (
                VALUES \(placeholders)
            )
            UPDATE local_agent_group_chat_runs
            SET status = 'failed',
                run_json = (
                    SELECT run_json FROM run_updates
                    WHERE run_updates.id = local_agent_group_chat_runs.id
                ),
                updated_at_unix_ms = (
                    SELECT updated_at_unix_ms FROM run_updates
                    WHERE run_updates.id = local_agent_group_chat_runs.id
                )
            WHERE owner_user_id = ? AND id IN (SELECT id FROM run_updates)
            """,
            values
        )
        return Int(handle.changes)
    }

    static func run(
        _ handle: DesktopPostgres,
        ownerUserID: String,
        runID: UUID,
        preparedStatement: () -> Void
    ) throws -> LocalAgentGroupChatRun? {
        preparedStatement()
        let values: [String] = try AgentGroupChatDatabase.query(
            handle,
            """
            SELECT run_json FROM local_agent_group_chat_runs
            WHERE owner_user_id = ? AND id = ? LIMIT 1
            """,
            [.text(ownerUserID), .text(runID.uuidString.lowercased())]
        ) { string($0, 0) }
        guard let json = values.first else { return nil }
        return try AgentGroupChatRowMapper.run(json)
    }

    static func run(
        _ handle: DesktopPostgres,
        ownerUserID: String,
        deliveryID: String,
        preparedStatement: () -> Void
    ) throws -> LocalAgentGroupChatRun? {
        preparedStatement()
        let values: [String] = try AgentGroupChatDatabase.query(
            handle,
            """
            SELECT run_json FROM local_agent_group_chat_runs
            WHERE owner_user_id = ? AND delivery_id = ? LIMIT 1
            """,
            [.text(ownerUserID), .text(deliveryID)]
        ) { string($0, 0) }
        guard let json = values.first else { return nil }
        return try AgentGroupChatRowMapper.run(json)
    }

    /// Loads Runs whose durable Delivery is still pending or running in one room. A room-wide
    /// stop must update every matching Run, but reading them must remain constant-query as the
    /// number of active Agents grows.
    static func listForOutstandingDeliveries(
        _ handle: DesktopPostgres,
        ownerUserID: String,
        roomID: String,
        preparedStatement: () -> Void
    ) throws -> [LocalAgentGroupChatRun] {
        preparedStatement()
        let values: [String] = try AgentGroupChatDatabase.query(
            handle,
            """
            SELECT run.run_json
            FROM local_agent_group_chat_runs run
            JOIN project_agent_deliveries delivery
              ON delivery.owner_user_id = run.owner_user_id
             AND delivery.id = run.delivery_id
            WHERE run.owner_user_id = ? AND delivery.room_id = ?
              AND delivery.status IN ('pending', 'running')
            ORDER BY run.id
            """,
            [.text(ownerUserID), .text(roomID)]
        ) { string($0, 0) }
        return try values.map(AgentGroupChatRowMapper.run)
    }

    /// Loads every durable Run which still owns a queued or running Delivery for one Agent.
    /// Agent archival uses this to close only that Agent's work without interrupting teammates.
    static func listForOutstandingDeliveries(
        _ handle: DesktopPostgres,
        ownerUserID: String,
        agentID: String,
        preparedStatement: () -> Void
    ) throws -> [LocalAgentGroupChatRun] {
        preparedStatement()
        let values: [String] = try AgentGroupChatDatabase.query(
            handle,
            """
            SELECT run.run_json
            FROM local_agent_group_chat_runs run
            JOIN project_agent_deliveries delivery
              ON delivery.owner_user_id = run.owner_user_id
             AND delivery.id = run.delivery_id
            WHERE run.owner_user_id = ? AND delivery.target_agent_id = ?
              AND delivery.status IN ('pending', 'running')
            ORDER BY run.id
            """,
            [.text(ownerUserID), .text(agentID)]
        ) { string($0, 0) }
        return try values.map(AgentGroupChatRowMapper.run)
    }

    static func listUnfinished(
        _ handle: DesktopPostgres,
        ownerUserID: String,
        projectID: String,
        limit: Int,
        preparedStatement: () -> Void
    ) throws -> [LocalAgentGroupChatRun] {
        preparedStatement()
        let values: [String] = try AgentGroupChatDatabase.query(
            handle,
            """
            SELECT run_json FROM local_agent_group_chat_runs
            WHERE owner_user_id = ? AND project_id = ?
              AND status NOT IN ('completed', 'failed', 'superseded')
            ORDER BY updated_at_unix_ms DESC, id DESC LIMIT ?
            """,
            [.text(ownerUserID), .text(projectID), .integer(Int64(limit))]
        ) { string($0, 0) }
        return try values.map(AgentGroupChatRowMapper.run)
    }

    /// Loads only Runs whose durable Delivery still owns an execution lane. A checkpoint can
    /// remain paused or needs-review after its Delivery has already reached a terminal state, so
    /// filtering only `run.status` makes every room refresh decode stale, potentially very large
    /// Run JSON values forever.
    static func listForRunningDeliveries(
        _ handle: DesktopPostgres,
        ownerUserID: String,
        projectID: String,
        limit: Int,
        preparedStatement: () -> Void
    ) throws -> [LocalAgentGroupChatRun] {
        preparedStatement()
        let values: [String] = try AgentGroupChatDatabase.query(
            handle,
            """
            WITH candidates AS (
                SELECT run.id, run.updated_at_unix_ms
                FROM local_agent_group_chat_runs run
                JOIN project_agent_deliveries delivery
                  ON delivery.owner_user_id = run.owner_user_id
                 AND delivery.id = run.delivery_id
                WHERE run.owner_user_id = ? AND run.project_id = ?
                  AND delivery.status = 'running'
                ORDER BY run.updated_at_unix_ms DESC, run.id DESC LIMIT ?
            )
            SELECT run.run_json
            FROM candidates
            JOIN local_agent_group_chat_runs run
              ON run.owner_user_id = ? AND run.id = candidates.id
            ORDER BY candidates.updated_at_unix_ms DESC, candidates.id DESC
            """,
            [
                .text(ownerUserID), .text(projectID), .integer(Int64(limit)),
                .text(ownerUserID),
            ]
        ) { string($0, 0) }
        return try values.map(AgentGroupChatRowMapper.run)
    }

    /// Matches the former recovery scan semantics in one statement: only the latest twenty Runs
    /// per active Agent are considered, and only those whose durable Delivery is still running
    /// become candidates. Agent ordering remains identical to `listAgents`.
    static func listInterrupted(
        _ handle: DesktopPostgres,
        ownerUserID: String,
        limit: Int,
        dueAtUnixMs: Int64,
        lane: LocalAgentRunLane?,
        preparedStatement: () -> Void
    ) throws -> [LocalAgentGroupChatRun] {
        preparedStatement()
        let values: [String] = try AgentGroupChatDatabase.query(
            handle,
            """
            WITH ranked AS (
                SELECT run.delivery_id, run.agent_id, run.updated_at_unix_ms,
                       run.id, agent.name,
                       ROW_NUMBER() OVER (
                           PARTITION BY run.agent_id
                           ORDER BY run.updated_at_unix_ms DESC, run.id DESC
                       ) AS agent_rank
                FROM local_agent_group_chat_runs run
                JOIN project_agent_rooms room ON room.owner_user_id = run.owner_user_id
                  AND room.id = run.room_id AND room.execution_paused = 0
                JOIN local_agent_profiles agent
                  ON agent.owner_user_id = run.owner_user_id
                 AND agent.id = run.agent_id
                WHERE run.owner_user_id = ? AND agent.status = 'active'
            )
            SELECT run.run_json
            FROM ranked
            JOIN project_agent_deliveries delivery
              ON delivery.owner_user_id = ? AND delivery.id = ranked.delivery_id
            JOIN local_agent_group_chat_runs run
              ON run.owner_user_id = ? AND run.id = ranked.id
            WHERE delivery.status = 'running'
              AND (ranked.agent_rank <= 20 OR (run.status = 'paused'
                   AND run.run_json::json #>> '{checkpoint,pausedByUser}' = 'true'))
              AND (?::text IS NULL OR CASE WHEN delivery.trigger_kind = 'todo' THEN 'executor' ELSE 'manager' END = ?)
              AND (run.status != 'paused' OR COALESCE((run.run_json::json #>> '{contextRetryAtUnixMs}')::bigint, 0) <= ?)
            ORDER BY ranked.name, ranked.agent_id,
                     ranked.updated_at_unix_ms DESC, ranked.id DESC
            LIMIT ?
            """,
            [
                .text(ownerUserID), .text(ownerUserID), .text(ownerUserID),
                .optionalText(lane?.rawValue), .optionalText(lane?.rawValue),
                .integer(dueAtUnixMs), .integer(Int64(limit)),
            ]
        ) { string($0, 0) }
        return try values.map(AgentGroupChatRowMapper.run)
    }

    static func listForAgent(
        _ handle: DesktopPostgres,
        ownerUserID: String,
        agentID: String,
        limit: Int,
        preparedStatement: () -> Void
    ) throws -> [LocalAgentGroupChatRun] {
        preparedStatement()
        let values: [String] = try AgentGroupChatDatabase.query(
            handle,
            """
            SELECT run_json FROM local_agent_group_chat_runs
            WHERE owner_user_id = ? AND agent_id = ?
            ORDER BY updated_at_unix_ms DESC, id DESC LIMIT ?
            """,
            [.text(ownerUserID), .text(agentID), .integer(Int64(limit))]
        ) { string($0, 0) }
        return try values.map(AgentGroupChatRowMapper.run)
    }

    static func listForRoom(
        _ handle: DesktopPostgres,
        ownerUserID: String,
        roomID: String,
        limit: Int,
        preparedStatement: () -> Void
    ) throws -> [LocalAgentGroupChatRun] {
        preparedStatement()
        let values: [String] = try AgentGroupChatDatabase.query(
            handle,
            """
            SELECT run_json FROM local_agent_group_chat_runs
            WHERE owner_user_id = ? AND room_id = ?
            ORDER BY updated_at_unix_ms DESC, id DESC LIMIT ?
            """,
            [.text(ownerUserID), .text(roomID), .integer(Int64(limit))]
        ) { string($0, 0) }
        return try values.map(AgentGroupChatRowMapper.run)
    }

    /// Projects run-history rows without materializing the large checkpoint and event payloads.
    static func listHistorySummariesForRoom(
        _ handle: DesktopPostgres,
        ownerUserID: String,
        roomID: String,
        limit: Int,
        preparedStatement: () -> Void
    ) throws -> [LocalAgentRunHistorySummary] {
        try listHistorySummaries(
            handle, ownerUserID: ownerUserID, scopeColumn: "room_id", scopeID: roomID,
            limit: limit, preparedStatement: preparedStatement
        )
    }

    static func listHistorySummariesForAgent(
        _ handle: DesktopPostgres,
        ownerUserID: String,
        agentID: String,
        limit: Int,
        preparedStatement: () -> Void
    ) throws -> [LocalAgentRunHistorySummary] {
        try listHistorySummaries(
            handle, ownerUserID: ownerUserID, scopeColumn: "agent_id", scopeID: agentID,
            limit: limit, preparedStatement: preparedStatement
        )
    }

    private static func listHistorySummaries(
        _ handle: DesktopPostgres,
        ownerUserID: String,
        scopeColumn: String,
        scopeID: String,
        limit: Int,
        preparedStatement: () -> Void
    ) throws -> [LocalAgentRunHistorySummary] {
        precondition(scopeColumn == "room_id" || scopeColumn == "agent_id")
        preparedStatement()
        return try AgentGroupChatDatabase.query(
            handle,
            """
            SELECT run.id, run.agent_id, run.delivery_id, run.project_id, run.room_id,
                   delivery.message_id, delivery.trigger_kind, run.status,
                   COALESCE(json_array_length(run.run_json::json->'events'), 0),
                   COALESCE((run.run_json::json #>> '{checkpoint,modelCalls}')::bigint, 0),
                   (run.run_json::json #>> '{checkpoint,memory,scope,threadID}'),
                   (run.run_json::json #>> '{checkpoint,stopReason}'),
                   (SELECT (event.value::json #>> '{detail}')
                    FROM json_array_elements(run.run_json::json->'events') WITH ORDINALITY event
                    WHERE (event.value::json #>> '{kind}') IN ('needs_review', 'resume_failed')
                    ORDER BY event.ordinality DESC LIMIT 1),
                   COALESCE((run.run_json::json #>> '{checkpoint,elapsedSeconds}')::double precision, 0),
                   CASE WHEN length(trim(COALESCE(
                       (run.run_json::json #>> '{checkpoint,result}'),
                       (run.run_json::json #>> '{checkpoint,completionResult}'), ''
                   ))) > 0 THEN 1 ELSE 0 END,
                   run.updated_at_unix_ms,
                   CASE WHEN run.status = 'paused' AND run.run_json::json #>> '{events,-1,kind}' = 'no_progress'
                        THEN (SELECT CASE WHEN (e.value::json #>> '{kind}') = 'tool_rejected'
                                          THEN (e.value::json #>> '{detail}') END
                              FROM json_array_elements(run.run_json::json->'events') WITH ORDINALITY e
                              WHERE (e.value::json #>> '{kind}') IN ('tool_rejected', 'tool_completed')
                              ORDER BY e.ordinality DESC LIMIT 1) END
            FROM local_agent_group_chat_runs run
            JOIN project_agent_deliveries delivery
              ON delivery.owner_user_id = run.owner_user_id
             AND delivery.id = run.delivery_id
            WHERE run.owner_user_id = ? AND run.\(scopeColumn) = ?
            ORDER BY run.updated_at_unix_ms DESC, run.id DESC
            LIMIT ?
            """,
            [.text(ownerUserID), .text(scopeID), .integer(Int64(limit))]
        ) { try historySummary($0) }
    }

    /// Projects only the newest Todo Run per Todo. Postgres's JSON functions inspect receipts in
    /// place, avoiding allocation and Codable decoding of historical model messages and events.
    static func listLatestTodoSummariesForRoom(
        _ handle: DesktopPostgres,
        ownerUserID: String,
        roomID: String,
        limit: Int,
        preparedStatement: () -> Void
    ) throws -> [LocalAgentTodoRunSummary] {
        preparedStatement()
        return try AgentGroupChatDatabase.query(
            handle,
            """
            WITH todo_runs AS (
                SELECT CASE
                           WHEN strpos(substr(delivery.deduplication_key, 6), ':attempt:') > 0
                           THEN substr(
                               substr(delivery.deduplication_key, 6),
                               1,
                               strpos(substr(delivery.deduplication_key, 6), ':attempt:') - 1
                           )
                           ELSE substr(delivery.deduplication_key, 6)
                       END AS todo_id,
                       run.id AS run_id, run.status, run.updated_at_unix_ms
                FROM local_agent_group_chat_runs run
                JOIN project_agent_deliveries delivery
                  ON delivery.owner_user_id = run.owner_user_id
                 AND delivery.id = run.delivery_id
                WHERE run.owner_user_id = ? AND run.room_id = ?
                  AND delivery.trigger_kind = 'todo'
                  AND delivery.deduplication_key LIKE 'todo:%'
            ), ranked AS (
                SELECT todo_id, run_id, status, updated_at_unix_ms,
                       ROW_NUMBER() OVER (
                           PARTITION BY todo_id
                           ORDER BY updated_at_unix_ms DESC, run_id DESC
                       ) AS recency_rank
                FROM todo_runs
            )
            SELECT ranked.todo_id, ranked.run_id, ranked.status,
                   (SELECT COUNT(*)
                    FROM json_each(run.run_json::json #> '{checkpoint,receipts}')),
                   COALESCE((
                       SELECT json_agg(path ORDER BY path)::text FROM (
                           SELECT DISTINCT item #>> '{}' AS path
                           FROM jsonb_each(run.run_json::jsonb #> '{checkpoint,receipts}') AS entry(id, receipt)
                           CROSS JOIN LATERAL jsonb_path_query(
                               CASE WHEN (receipt->>'content') IS JSON THEN (receipt->>'content')::jsonb ELSE '{}' END,
                               'strict $.**.committed_paths[*]', '{}', true
                           ) AS item
                           WHERE COALESCE(receipt->>'isError','false') NOT IN ('true','1')
                             AND jsonb_typeof(item) = 'string'
                       ) paths
                   ), '[]'),
                   ranked.updated_at_unix_ms,
                   (SELECT CAST((MAX((event.value::json #>> '{date}')::double precision)
                            + \(Date.timeIntervalBetween1970AndReferenceDate)) * 1000 AS BIGINT)
                    FROM json_array_elements(run.run_json::json->'events') WITH ORDINALITY event
                    WHERE (event.value::json #>> '{kind}') = 'retry_authorized'
                      AND json_typeof(event.value->'date') = 'number'),
                   COALESCE((run.run_json::json #>> '{checkpoint,waitingForUser}')::boolean::int, 0)
            FROM ranked
            JOIN local_agent_group_chat_runs run
              ON run.owner_user_id = ? AND run.id = ranked.run_id
            WHERE recency_rank = 1
            ORDER BY ranked.updated_at_unix_ms DESC, ranked.run_id DESC
            LIMIT ?
            """,
            [
                .text(ownerUserID), .text(roomID), .text(ownerUserID),
                .integer(Int64(limit)),
            ]
        ) { statement in
            guard let runID = UUID(uuidString: string(statement, 1)),
                  let status = AgentRunCheckpoint.Status(rawValue: string(statement, 2)),
                  let pathsData = string(statement, 4).data(using: .utf8),
                  let committedPaths = try? JSONDecoder().decode([String].self, from: pathsData)
            else {
                throw AgentGroupChatError.storage("invalid Todo Run summary")
            }
            return LocalAgentTodoRunSummary(
                todoID: string(statement, 0),
                runID: runID,
                status: status,
                receiptCount: Int(statement.integer(3)),
                committedPaths: committedPaths,
                updatedAtUnixMs: statement.integer(5),
                latestAuthorizedRetryAtUnixMs: statement.text(6) == nil
                    ? nil : statement.integer(6),
                waitingForUser: statement.integer(7) != 0
            )
        }
    }

    private static func string(_ statement: PGRow, _ index: Int32) -> String {
        statement.text(index) ?? ""
    }

    private static func optionalString(_ statement: PGRow, _ index: Int32) -> String? {
        guard statement.text(index) != nil else { return nil }
        return string(statement, index)
    }

    private static func historySummary(
        _ statement: PGRow
    ) throws -> LocalAgentRunHistorySummary {
        guard let id = UUID(uuidString: string(statement, 0)),
              let triggerKind = ProjectAgentDeliveryTriggerKind(rawValue: string(statement, 6)),
              let status = AgentRunCheckpoint.Status(rawValue: string(statement, 7)) else {
            throw AgentGroupChatError.storage("invalid Run history summary")
        }
        return LocalAgentRunHistorySummary(
            id: id,
            agentID: string(statement, 1),
            deliveryID: string(statement, 2),
            projectID: string(statement, 3),
            roomID: string(statement, 4),
            triggerMessageID: string(statement, 5),
            lane: triggerKind == .todo ? .executor : .manager,
            triggerKind: triggerKind,
            status: status,
            eventCount: Int(statement.integer(8)),
            modelCalls: Int(statement.integer(9)),
            memoryThreadID: optionalString(statement, 10),
            stopReason: optionalString(statement, 16).flatMap(HistoryReadFailure.reason(forRejectedTool:))
                ?? optionalString(statement, 11),
            diagnosticReason: optionalString(statement, 12),
            elapsedSeconds: statement.double(13),
            hasResult: statement.integer(14) != 0,
            updatedAtUnixMs: statement.integer(15)
        )
    }
}
