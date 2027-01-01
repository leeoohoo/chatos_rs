import ChatOSCore
import Foundation

enum AgentGroupChatDatabase {
    typealias Value = PGValue

    static func open(at databaseURL: URL) throws -> DesktopPostgres {
        do {
            return try DesktopPostgres(at: databaseURL, component: "agent_group_chat",
                schema: DesktopPostgres.schemaResource("AgentGroupChat") + "\n" + DesktopPostgres.schemaResource("DeliveryV5")
                    + "\n" + DesktopPostgres.schemaResource("GroupChatV6") + "\n" + DesktopPostgres.schemaResource("DirectReplyV7")
                    + "\n" + DesktopPostgres.schemaResource("AgentTaskCallsV8") + "\n" + DesktopPostgres.schemaResource("AgentTaskContinuityV9")
                    + "\n" + DesktopPostgres.schemaResource("AgentTaskResumptionV10"),
                migrations: [migrateAgentPermissions, migrateDirectTaskResult, migrateDirectPause, migrateDelivery, migrateGroupChat, migrateDirectReply, migrateTaskCalls, migrateTaskContinuity, migrateTaskResumption])
        } catch {
            throw AgentGroupChatError.storage(error.localizedDescription)
        }
    }

    private static func migrateTaskResumption(_ database: DesktopPostgres) throws {
        try database.run(DesktopPostgres.schemaResource("AgentTaskResumptionV10"))
    }

    private static func migrateTaskContinuity(_ database: DesktopPostgres) throws {
        try database.run(DesktopPostgres.schemaResource("AgentTaskContinuityV9"))
    }

    private static func migrateTaskCalls(_ database: DesktopPostgres) throws {
        try database.run(DesktopPostgres.schemaResource("AgentTaskCallsV8"))
    }

    private static func migrateDirectReply(_ database: DesktopPostgres) throws {
        try database.run(DesktopPostgres.schemaResource("DirectReplyV7"))
    }

    private static func migrateGroupChat(_ database: DesktopPostgres) throws {
        try database.run(DesktopPostgres.schemaResource("GroupChatV6"))
    }

    private static func migrateDelivery(_ database: DesktopPostgres) throws {
        try database.run(DesktopPostgres.schemaResource("DeliveryV5"))
    }

    private static func migrateDirectPause(_ database: DesktopPostgres) throws {
        try database.run("""
            ALTER TABLE project_agent_rooms ADD COLUMN execution_paused SMALLINT NOT NULL DEFAULT 0
                CHECK (execution_paused IN (0, 1))
            """)
    }

    private static func migrateDirectTaskResult(_ database: DesktopPostgres) throws {
        try database.run("""
            ALTER TABLE project_agent_deliveries
            DROP CONSTRAINT project_agent_deliveries_trigger_kind_check,
            ADD CONSTRAINT project_agent_deliveries_trigger_kind_check
                CHECK(trigger_kind IN ('mention', 'default_agent', 'agent_mention', 'heartbeat', 'todo', 'todo_status', 'direct_task_result'))
            """)
    }

    private static func migrateAgentPermissions(_ database: DesktopPostgres) throws {
        try database.run("ALTER TABLE local_agent_profiles ADD COLUMN permission_ids_json TEXT NOT NULL DEFAULT '[]'")
        let profiles = try database.run("SELECT owner_user_id, id, default_skill_ids_json, role_prompt FROM local_agent_profiles")
        let decoder = JSONDecoder()
        let encoder = JSONEncoder()
        for row in profiles {
            guard let owner = row.text(0), let id = row.text(1), let raw = row.text(2), let role = row.text(3) else {
                throw AgentGroupChatError.storage("Invalid legacy Agent profile")
            }
            let ids = try decoder.decode([String].self, from: Data(raw.utf8))
            let split = LocalAgentPermission.splitLegacySkills(ids)
            let prompt = LocalAgentProfileDraft.migratedRolePrompt(role)
            guard !split.permissions.isEmpty || prompt != role else { continue }
            try database.run("""
                UPDATE local_agent_profiles
                SET default_skill_ids_json = ?, permission_ids_json = ?, role_prompt = ?
                WHERE owner_user_id = ? AND id = ?
                """, [
                    .text(String(decoding: try encoder.encode(split.skills), as: UTF8.self)),
                    .text(String(decoding: try encoder.encode(split.permissions), as: UTF8.self)),
                    .text(prompt), .text(owner), .text(id),
                ])
        }
    }

    static func query<T>(_ database: DesktopPostgres, _ sql: String, _ values: [Value] = [],
                         row: (PGRow) throws -> T) throws -> [T] {
        do {
            return try database.run(sql, values).map(row)
        } catch let error as PGFailure {
            throw AgentGroupChatError.storage(error.message)
        }
    }

    static func execute(_ database: DesktopPostgres, _ sql: String, _ values: [Value] = []) throws {
        let _: [Void] = try query(database, sql, values) { _ in }
    }

    static func scalarInt64(_ database: DesktopPostgres, _ sql: String, _ values: [Value]) throws -> Int64 {
        try query(database, sql, values) { $0.integer(0) }.first ?? 0
    }

    static func transaction<T>(_ database: DesktopPostgres, preparedStatement: () -> Void,
                               body: () throws -> T) throws -> T {
        preparedStatement()
        defer { preparedStatement() }
        do { return try database.transaction(body) }
        catch let error as PGFailure { throw AgentGroupChatError.storage(error.message) }
    }
}
