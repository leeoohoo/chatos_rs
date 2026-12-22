import ChatOSCore

enum AgentCommunicationMetricRepository {
    static func snapshot(
        _ handle: DesktopPostgres,
        ownerUserID: String,
        preparedStatement: () -> Void
    ) throws -> [AgentCommunicationMetricRow] {
        preparedStatement()
        return try AgentGroupChatDatabase.query(
            handle,
            """
            SELECT metric_name, dimension, event_count, total_value, maximum_value,
                   updated_at_unix_ms
            FROM local_agent_communication_metrics
            WHERE owner_user_id = ?
            ORDER BY metric_name, dimension
            """,
            [.text(ownerUserID)]
        ) { statement in
            AgentCommunicationMetricRow(
                name: string(statement, 0),
                dimension: string(statement, 1),
                count: statement.integer(2),
                totalValue: statement.integer(3),
                maximumValue: statement.integer(4),
                updatedAtUnixMs: statement.integer(5)
            )
        }
    }

    private static func string(_ statement: PGRow, _ index: Int32) -> String {
        statement.text(index) ?? ""
    }
}
