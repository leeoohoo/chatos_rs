import ChatOSAgentRuntime
import ChatOSCore
import CryptoKit
import Foundation

extension PostgresAgentGroupChatStore {
    typealias Value = AgentGroupChatDatabase.Value

    func query<T>(
        _ sql: String,
        _ values: [Value] = [],
        row: (PGRow) throws -> T
    ) throws -> [T] {
        recordPreparedStatement()
        return try AgentGroupChatDatabase.query(database, sql, values, row: row)
    }

    func execute(_ sql: String, _ values: [Value] = []) throws {
        recordPreparedStatement()
        try AgentGroupChatDatabase.execute(database, sql, values)
    }

    func scalarInt64(_ sql: String, _ values: [Value]) throws -> Int64 {
        recordPreparedStatement()
        return try AgentGroupChatDatabase.scalarInt64(database, sql, values)
    }

    func transaction<T>(_ body: () throws -> T) throws -> T {
        let start = pendingInterrupts.count
        do {
            let result = try AgentGroupChatDatabase.transaction(
                database, preparedStatement: recordPreparedStatement, body: body
            )
            // A nested post only released a savepoint. Never interrupt on rollback.
            if !pendingInterrupts.isEmpty, !database.inTransaction {
                let committed = pendingInterrupts
                pendingInterrupts.removeAll()
                for id in committed { activeReplies[id]?.interrupt() }
            }
            return result
        } catch {
            pendingInterrupts.removeSubrange(start...)
            throw error
        }
    }

    func recordPreparedStatement() {
#if DEBUG
        debugPreparedStatementCount += 1
#endif
    }

    func encodeStrings(_ values: [String]) throws -> String {
        String(decoding: try JSONEncoder().encode(values), as: UTF8.self)
    }

    func encodeJSON<Value: Encodable>(_ value: Value) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return String(decoding: try encoder.encode(value), as: UTF8.self)
    }

    static func string(_ statement: PGRow, _ index: Int32) -> String {
        statement.text(index) ?? ""
    }

    static func optionalString(_ statement: PGRow, _ index: Int32) -> String? {
        statement.text(index)
    }

    static func optionalInt64(_ statement: PGRow, _ index: Int32) -> Int64? {
        statement.text(index) == nil
            ? nil
            : statement.integer(index)
    }

    static func now() -> Int64 { Int64(Date().timeIntervalSince1970 * 1_000) }

    static let messageColumns = "owner_user_id, id, room_id, sender_kind, sender_id, content, reply_to_message_id, source_run_id, causation_id, root_message_id, hop_count, created_at_unix_ms"
    static let todoColumns = "owner_user_id, id, agent_id, team_room_id, source_room_id, source_message_id, title, detail, priority, sort_order, request_key, status, blocked_reason, result, created_at_unix_ms, updated_at_unix_ms, execution_plan_json, execution_contract_json"
}
