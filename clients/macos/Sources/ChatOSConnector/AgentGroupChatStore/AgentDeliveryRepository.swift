import ChatOSCore

enum AgentDeliveryRepository {
    static func insert(
        _ handle: DesktopPostgres,
        deliveries: [ProjectAgentDelivery],
        preparedStatement: () -> Void
    ) throws {
        guard !deliveries.isEmpty else { return }
        let placeholders = Array(
            repeating: "(?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)",
            count: deliveries.count
        ).joined(separator: ",")
        let values = deliveries.flatMap { delivery in
            [
                AgentGroupChatDatabase.Value.text(delivery.ownerUserID),
                .text(delivery.id),
                .text(delivery.roomID),
                .text(delivery.messageID),
                .text(delivery.rootMessageID),
                .text(delivery.targetAgentID),
                .text(delivery.triggerKind.rawValue),
                .text(delivery.status.rawValue),
                .integer(Int64(delivery.attempt)),
                .integer(Int64(delivery.hopCount)),
                .text(delivery.deduplicationKey),
                .optionalText(delivery.responseMessageID),
                .optionalText(delivery.lastError),
                delivery.claimedAtUnixMs.map(AgentGroupChatDatabase.Value.integer) ?? .null,
                delivery.completedAtUnixMs.map(AgentGroupChatDatabase.Value.integer) ?? .null,
                .integer(delivery.createdAtUnixMs),
            ]
        }
        preparedStatement()
        try AgentGroupChatDatabase.execute(
            handle,
            """
            INSERT INTO project_agent_deliveries (
                owner_user_id, id, room_id, message_id, root_message_id,
                target_agent_id, trigger_kind, status, attempt, hop_count,
                deduplication_key, response_message_id, last_error,
                claimed_at_unix_ms, completed_at_unix_ms, created_at_unix_ms
            ) VALUES \(placeholders)
            """,
            values
        )
    }

    static func reactivateFailed(
        _ handle: DesktopPostgres,
        ownerUserID: String,
        deliveryIDs: [String],
        preparedStatement: () -> Void
    ) throws -> Int {
        guard !deliveryIDs.isEmpty else { return 0 }
        let placeholders = Array(repeating: "?", count: deliveryIDs.count)
            .joined(separator: ",")
        let values = [.text(ownerUserID)]
            + deliveryIDs.map(AgentGroupChatDatabase.Value.text)
        preparedStatement()
        try AgentGroupChatDatabase.execute(
            handle,
            """
            UPDATE project_agent_deliveries
            SET status = 'pending', response_message_id = NULL, last_error = NULL,
                claimed_at_unix_ms = NULL, completed_at_unix_ms = NULL
            WHERE owner_user_id = ? AND id IN (\(placeholders)) AND status = 'failed'
            """,
            values
        )
        return Int(handle.changes)
    }

    static func delivery(
        _ handle: DesktopPostgres,
        ownerUserID: String,
        deliveryID: String,
        forUpdate: Bool = false,
        preparedStatement: () -> Void
    ) throws -> ProjectAgentDelivery? {
        preparedStatement()
        return try AgentGroupChatDatabase.query(
            handle,
            "SELECT \(columns) FROM project_agent_deliveries WHERE owner_user_id = ? AND id = ?" + (forUpdate ? " FOR UPDATE" : ""),
            [.text(ownerUserID), .text(deliveryID)],
            row: AgentGroupChatRowMapper.delivery
        ).first
    }

    struct TodoAttempt {
        let delivery: ProjectAgentDelivery
        let archived: Bool
    }

    /// The first attempt has the bare key. Later attempts use a suffix. Bound
    /// each lookup to that Todo's range in the owner/deduplication index.
    static func latestTodoAttempts(
        _ handle: DesktopPostgres, ownerUserID: String, todoIDsJSON: String,
        preparedStatement: () -> Void
    ) throws -> [String: TodoAttempt] {
        preparedStatement()
        let rows = try AgentGroupChatDatabase.query(
            handle,
            """
            WITH selected(todo) AS (SELECT value FROM json_array_elements_text(?2::json))
            SELECT \(columns), selected.todo, EXISTS (
                SELECT 1 FROM local_agent_todo_attempt_history h
                WHERE h.owner_user_id = ?1 AND h.todo_id = selected.todo AND h.delivery_id = d.id
            )
            FROM selected JOIN project_agent_deliveries d ON d.insertion_order = (
                SELECT p.insertion_order FROM project_agent_deliveries p
                WHERE p.owner_user_id = ?1 AND p.trigger_kind = 'todo'
                  AND p.deduplication_key BETWEEN 'todo:' || selected.todo AND 'todo:' || selected.todo || ':attempt:~'
                  AND (p.deduplication_key = 'todo:' || selected.todo
                       OR p.deduplication_key LIKE 'todo:' || selected.todo || ':attempt:%')
                ORDER BY p.created_at_unix_ms DESC, p.insertion_order DESC LIMIT 1
            )
            """,
            [.text(ownerUserID), .text(todoIDsJSON)]
        ) { row in
            (string(row, 16), TodoAttempt(delivery: try AgentGroupChatRowMapper.delivery(row),
                                          archived: row.integer(17) != 0))
        }
        return Dictionary(uniqueKeysWithValues: rows)
    }

    static func delivery(
        _ handle: DesktopPostgres,
        ownerUserID: String,
        deduplicationKey: String,
        preparedStatement: () -> Void
    ) throws -> ProjectAgentDelivery? {
        preparedStatement()
        return try AgentGroupChatDatabase.query(
            handle,
            "SELECT \(columns) FROM project_agent_deliveries WHERE owner_user_id = ? AND deduplication_key = ? LIMIT 1",
            [.text(ownerUserID), .text(deduplicationKey)],
            row: AgentGroupChatRowMapper.delivery
        ).first
    }

    static func deliveries(
        _ handle: DesktopPostgres,
        ownerUserID: String,
        deliveryIDs: [String],
        preparedStatement: () -> Void
    ) throws -> [ProjectAgentDelivery] {
        let placeholders = Array(repeating: "?", count: deliveryIDs.count).joined(separator: ",")
        let values = [.text(ownerUserID)] + deliveryIDs.map(AgentGroupChatDatabase.Value.text)
        preparedStatement()
        return try AgentGroupChatDatabase.query(
            handle,
            "SELECT \(columns) FROM project_agent_deliveries WHERE owner_user_id = ? AND id IN (\(placeholders))",
            values,
            row: AgentGroupChatRowMapper.delivery
        )
    }

    static func deliveries(
        _ handle: DesktopPostgres,
        ownerUserID: String,
        deduplicationKeys: [String],
        preparedStatement: () -> Void
    ) throws -> [ProjectAgentDelivery] {
        let keys = Array(Set(deduplicationKeys)).sorted()
        guard !keys.isEmpty else { return [] }
        let placeholders = Array(repeating: "?", count: keys.count).joined(separator: ",")
        let values = [.text(ownerUserID)] + keys.map(AgentGroupChatDatabase.Value.text)
        preparedStatement()
        return try AgentGroupChatDatabase.query(
            handle,
            "SELECT \(columns) FROM project_agent_deliveries WHERE owner_user_id = ? AND deduplication_key IN (\(placeholders))",
            values,
            row: AgentGroupChatRowMapper.delivery
        )
    }

    static func nextPendingDeliveryID(
        _ handle: DesktopPostgres,
        ownerUserID: String,
        agentID: String,
        roomID: String?,
        lane: LocalAgentRunLane?,
        preparedStatement: () -> Void
    ) throws -> String? {
        var sql = """
            SELECT d.id FROM project_agent_deliveries d
            JOIN project_agent_rooms r
              ON r.owner_user_id = d.owner_user_id AND r.id = d.room_id
            JOIN project_agent_room_members m
              ON m.owner_user_id = d.owner_user_id
             AND m.room_id = d.room_id AND m.agent_id = d.target_agent_id
            WHERE d.owner_user_id = ? AND d.target_agent_id = ?
              AND d.status = 'pending' AND r.status = 'active' AND m.status = 'active' AND r.execution_paused = 0
              AND NOT EXISTS (
                SELECT 1 FROM project_agent_deliveries active
                JOIN project_agent_rooms busy ON busy.owner_user_id = active.owner_user_id
                  AND busy.id = active.room_id AND busy.execution_paused = 0
                WHERE active.owner_user_id = d.owner_user_id
                  AND active.target_agent_id = d.target_agent_id
                  AND active.status = 'running'
                  AND (
                    (d.trigger_kind = 'todo' AND active.trigger_kind = 'todo'
                     AND active.room_id = d.room_id)
                    OR
                    (d.trigger_kind != 'todo' AND active.trigger_kind != 'todo'
                     AND (d.room_id = active.room_id OR NOT EXISTS (
                       SELECT 1 FROM project_agent_messages source
                       WHERE source.owner_user_id = d.owner_user_id
                         AND source.id IN (d.message_id, active.message_id)
                         AND source.project_selection_json IS NOT NULL
                     )))
                  )
              )
            """
        var values: [AgentGroupChatDatabase.Value] = [.text(ownerUserID), .text(agentID)]
        if let roomID {
            sql += " AND d.room_id = ?"
            values.append(.text(roomID))
        }
        if let lane {
            switch lane {
            case .manager:
                sql += " AND d.trigger_kind != 'todo'"
            case .executor:
                sql += " AND d.trigger_kind = 'todo'"
            }
        }
        sql += " ORDER BY d.created_at_unix_ms, d.id LIMIT 1"
        preparedStatement()
        return try AgentGroupChatDatabase.query(handle, sql, values) {
            string($0, 0)
        }.first
    }

    static func completeObservedManagerWakes(
        _ handle: DesktopPostgres, ownerUserID: String, agentID: String,
        cursors: [ProjectAgentReadCursor], nowUnixMs: Int64, preparedStatement: () -> Void
    ) throws {
        guard !cursors.isEmpty else { return }
        let placeholders = Array(repeating: "(?, ?, ?)", count: cursors.count).joined(separator: ",")
        let values = cursors.flatMap { cursor in
            [AgentGroupChatDatabase.Value.text(cursor.roomID), .integer(cursor.messageCreatedAtUnixMs), .text(cursor.messageID)]
        }
        preparedStatement()
        try AgentGroupChatDatabase.execute(handle, """
            WITH read_through(room_id, created_at, message_id) AS (VALUES \(placeholders))
            UPDATE project_agent_deliveries
            SET status = 'completed', completed_at_unix_ms = ?
            WHERE owner_user_id = ? AND target_agent_id = ?
              AND status = 'pending' AND trigger_kind IN ('mention', 'default_agent', 'agent_mention')
              AND NOT EXISTS (
                SELECT 1 FROM project_agent_rooms paused
                WHERE paused.owner_user_id = project_agent_deliveries.owner_user_id
                  AND paused.id = project_agent_deliveries.room_id AND paused.execution_paused = 1
              )
              AND NOT EXISTS (
                SELECT 1 FROM local_agent_group_chat_runs run
                WHERE run.owner_user_id = project_agent_deliveries.owner_user_id
                  AND run.delivery_id = project_agent_deliveries.id
              )
              AND EXISTS (
                SELECT 1 FROM read_through boundary
                JOIN project_agent_messages source
                  ON source.owner_user_id = project_agent_deliveries.owner_user_id
                 AND source.room_id = boundary.room_id
                 AND source.id = project_agent_deliveries.message_id
                WHERE source.project_selection_json IS NULL
                  AND (source.created_at_unix_ms < boundary.created_at
                   OR (source.created_at_unix_ms = boundary.created_at AND source.id <= boundary.message_id))
              )
            """, values + [.integer(nowUnixMs), .text(ownerUserID), .text(agentID)])
    }

    static func outstandingCount(
        _ handle: DesktopPostgres,
        ownerUserID: String,
        targetAgentID: String,
        triggerKind: ProjectAgentDeliveryTriggerKind,
        preparedStatement: () -> Void
    ) throws -> Int64 {
        preparedStatement()
        return try AgentGroupChatDatabase.scalarInt64(
            handle,
            """
            SELECT COUNT(*) FROM project_agent_deliveries
            WHERE owner_user_id = ? AND target_agent_id = ?
              AND trigger_kind = '\(triggerKind.rawValue)' AND status IN ('pending', 'running')
            """,
            [.text(ownerUserID), .text(targetAgentID)]
        )
    }

    static func hasOutstandingDeliveries(
        _ handle: DesktopPostgres,
        ownerUserID: String,
        lane: LocalAgentRunLane?,
        preparedStatement: () -> Void
    ) throws -> Bool {
        preparedStatement()
        return try AgentGroupChatDatabase.scalarInt64(
            handle,
            """
            SELECT EXISTS(
                SELECT 1 FROM project_agent_deliveries d
                JOIN project_agent_rooms r ON r.owner_user_id = d.owner_user_id AND r.id = d.room_id
                WHERE d.owner_user_id = ? AND d.status IN ('pending', 'running') AND r.execution_paused = 0
                  AND (?::text IS NULL OR CASE WHEN trigger_kind = 'todo' THEN 'executor' ELSE 'manager' END = ?)
                LIMIT 1
            )
            """,
            [.text(ownerUserID), .optionalText(lane?.rawValue), .optionalText(lane?.rawValue)]
        ) == 1
    }

    static func hasPendingDeliveries(
        _ handle: DesktopPostgres,
        ownerUserID: String,
        roomID: String?,
        lane: LocalAgentRunLane?,
        preparedStatement: () -> Void
    ) throws -> Bool {
        var sql = """
            SELECT EXISTS(
                SELECT 1 FROM project_agent_deliveries d
                JOIN project_agent_rooms r
                  ON r.owner_user_id = d.owner_user_id AND r.id = d.room_id
                JOIN project_agent_room_members m
                  ON m.owner_user_id = d.owner_user_id
                 AND m.room_id = d.room_id AND m.agent_id = d.target_agent_id
                WHERE d.owner_user_id = ? AND d.status = 'pending'
                  AND r.status = 'active' AND m.status = 'active' AND r.execution_paused = 0
            """
        var values: [AgentGroupChatDatabase.Value] = [.text(ownerUserID)]
        if let roomID {
            sql += " AND d.room_id = ?"
            values.append(.text(roomID))
        }
        if let lane {
            switch lane {
            case .manager:
                sql += " AND d.trigger_kind != 'todo'"
            case .executor:
                sql += " AND d.trigger_kind = 'todo'"
            }
        }
        sql += " LIMIT 1)"
        preparedStatement()
        return try AgentGroupChatDatabase.scalarInt64(handle, sql, values) == 1
    }

    static func countForRootMessage(
        _ handle: DesktopPostgres,
        ownerUserID: String,
        rootMessageID: String,
        preparedStatement: () -> Void
    ) throws -> Int64 {
        preparedStatement()
        return try AgentGroupChatDatabase.scalarInt64(
            handle,
            """
            SELECT COUNT(*) FROM project_agent_deliveries
            WHERE owner_user_id = ? AND root_message_id = ?
            """,
            [.text(ownerUserID), .text(rootMessageID)]
        )
    }

    static func lockOutstandingDeliveries(
        _ handle: DesktopPostgres,
        ownerUserID: String,
        roomID: String,
        preparedStatement: () -> Void
    ) throws -> [(id: String, isTodo: Bool)] {
        preparedStatement()
        return try AgentGroupChatDatabase.query(
            handle,
            """
            SELECT id, trigger_kind FROM project_agent_deliveries
            WHERE owner_user_id = ? AND room_id = ? AND status IN ('pending', 'running')
            ORDER BY created_at_unix_ms, id FOR UPDATE
            """,
            [.text(ownerUserID), .text(roomID)]
        ) { (string($0, 0), string($0, 1) == "todo") }
    }

    static func outstandingDeliveryIDs(
        _ handle: DesktopPostgres,
        ownerUserID: String,
        agentID: String,
        preparedStatement: () -> Void
    ) throws -> [String] {
        preparedStatement()
        return try AgentGroupChatDatabase.query(
            handle,
            """
            SELECT id FROM project_agent_deliveries
            WHERE owner_user_id = ? AND target_agent_id = ?
              AND status IN ('pending', 'running')
            ORDER BY created_at_unix_ms, id
            """,
            [.text(ownerUserID), .text(agentID)]
        ) { string($0, 0) }
    }

    private static func string(_ statement: PGRow, _ index: Int32) -> String {
        statement.text(index) ?? ""
    }

    private static let columns = "owner_user_id, id, room_id, message_id, root_message_id, target_agent_id, trigger_kind, status, attempt, hop_count, deduplication_key, response_message_id, last_error, claimed_at_unix_ms, completed_at_unix_ms, created_at_unix_ms"
}
