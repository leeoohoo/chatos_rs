import ChatOSCore
import Foundation

enum AgentGroupChatDatabase {
    typealias Value = PGValue

    static func open(at databaseURL: URL) throws -> DesktopPostgres {
        do {
            return try DesktopPostgres(at: databaseURL, component: "agent_group_chat",
                schema: DesktopPostgres.schemaResource("AgentGroupChat"))
        } catch {
            throw AgentGroupChatError.storage(error.localizedDescription)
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
