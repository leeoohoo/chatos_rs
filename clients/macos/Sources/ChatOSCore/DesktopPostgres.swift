import CryptoKit
import Darwin
import Foundation

package enum PGValue {
    case text(String), integer(Int64), double(Double), blob(Data), null

    package static func optionalText(_ value: String?) -> Self { value.map(Self.text) ?? .null }
    package static func optionalBlob(_ value: Data?) -> Self { value.map(Self.blob) ?? .null }

    fileprivate var parameter: (UInt32, String?) {
        switch self {
        case .text(let value): (25, value)
        case .integer(let value): (20, String(value))
        case .double(let value): (701, String(value))
        case .blob(let value): (17, "\\x" + value.hexString)
        case .null: (0, nil)
        }
    }
}

private extension Data {
    var hexString: String {
        let digits = Array("0123456789abcdef".utf8)
        var result = [UInt8]()
        result.reserveCapacity(2 * count)
        for byte in self {
            result.append(digits[Int(byte >> 4)])
            result.append(digits[Int(byte & 15)])
        }
        return String(decoding: result, as: UTF8.self)
    }
}

package struct PGRow {
    fileprivate let fields: [String?]

    package func text(_ index: Int32) -> String? { fields.indices.contains(Int(index)) ? fields[Int(index)] : nil }
    package func integer(_ index: Int32) -> Int64 {
        guard let raw = text(index) else { return 0 }
        return raw == "t" ? 1 : Int64(raw) ?? 0
    }
    package func double(_ index: Int32) -> Double { text(index).flatMap(Double.init) ?? 0 }
    package func blob(_ index: Int32) -> Data? {
        guard let value = text(index), value.hasPrefix("\\x") else { return nil }
        var result = Data()
        result.reserveCapacity(value.utf8.count / 2)
        var bytes = value.utf8.dropFirst(2).makeIterator()
        func nibble(_ byte: UInt8) -> UInt8 { byte >= 97 ? byte - 87 : byte - 48 }
        while let hi = bytes.next(), let lo = bytes.next() {
            result.append(nibble(hi) << 4 | nibble(lo))
        }
        return result
    }
}

package struct PGFailure: LocalizedError {
    package let message: String
    package var errorDescription: String? { message }
}

private typealias Handle = OpaquePointer
private typealias CString = UnsafePointer<CChar>

/// libpq is loaded exclusively from the packaged runtime. The helper holds a
/// process lease for as long as the parent's pipe stays open.
private final class PostgresRuntime: @unchecked Sendable {
    static let shared = Result { try PostgresRuntime() }
    let process = Process()
    let input = Pipe()
    let url: String
    let connect: @convention(c) (CString) -> Handle?
    let status: @convention(c) (Handle) -> Int32
    let finish: @convention(c) (Handle) -> Void
    let transactionStatus: @convention(c) (Handle) -> Int32
    let exec: @convention(c) (Handle, CString) -> Handle?
    let params: @convention(c) (Handle, CString, Int32, UnsafePointer<UInt32>?, UnsafePointer<CString?>?,
                                UnsafePointer<Int32>?, UnsafePointer<Int32>?, Int32) -> Handle?
    let resultStatus: @convention(c) (Handle) -> Int32
    let error: @convention(c) (Handle, Int32) -> CString?
    let count: @convention(c) (Handle) -> Int32
    let fields: @convention(c) (Handle) -> Int32
    let changes: @convention(c) (Handle) -> CString?
    let isNull: @convention(c) (Handle, Int32, Int32) -> Int32
    let get: @convention(c) (Handle, Int32, Int32) -> CString
    let clear: @convention(c) (Handle) -> Void

    private init() throws {
        let root = Bundle.main.bundleURL.appendingPathComponent("Contents")
        var home = root.appendingPathComponent("Resources/Tools/darwin-arm64/postgresql")
        var helper = root.appendingPathComponent("MacOS/chatos_desktop_postgres")
        #if DEBUG
        if !FileManager.default.isExecutableFile(atPath: helper.path) {
            let source = URL(fileURLWithPath: #filePath)
            let repo = (0..<5).reduce(source) { url, _ in url.deletingLastPathComponent() }
            helper = repo.appendingPathComponent("target-shared/debug/chatos_desktop_postgres")
            if let path = ProcessInfo.processInfo.environment["CHATOS_POSTGRES_HELPER"] {
                helper = URL(fileURLWithPath: path)
            }
            home = repo.appendingPathComponent(".build/desktop-postgres/18")
            if let path = ProcessInfo.processInfo.environment["CHATOS_POSTGRES_HOME"] {
                home = URL(fileURLWithPath: path)
            }
        }
        #endif
        guard let library = dlopen(home.appendingPathComponent("lib/libpq.5.dylib").path, RTLD_NOW | RTLD_LOCAL) else {
            throw PGFailure(message: "Missing PostgreSQL client library")
        }
        func symbol<T>(_ name: String) throws -> T {
            guard let pointer = dlsym(library, name) else { throw PGFailure(message: "Missing libpq function \(name)") }
            return unsafeBitCast(pointer, to: T.self)
        }
        connect = try symbol("PQconnectdb")
        status = try symbol("PQstatus")
        finish = try symbol("PQfinish")
        transactionStatus = try symbol("PQtransactionStatus")
        exec = try symbol("PQexec")
        params = try symbol("PQexecParams")
        resultStatus = try symbol("PQresultStatus")
        error = try symbol("PQresultErrorField")
        count = try symbol("PQntuples")
        fields = try symbol("PQnfields")
        changes = try symbol("PQcmdTuples")
        isNull = try symbol("PQgetisnull")
        get = try symbol("PQgetvalue")
        clear = try symbol("PQclear")

        let output = Pipe()
        process.executableURL = helper
        process.arguments = ["--lease-stdio"]
        process.standardInput = input
        process.standardOutput = output
        try process.run()
        var line = Data()
        while line.count < 4096 && line.last != 10 {
            let more = output.fileHandleForReading.availableData
            if more.isEmpty { break }
            line.append(more)
        }
        guard line.last == 10, let value = String(data: line.dropLast(), encoding: .utf8),
              value.hasPrefix("postgres://chatos@") || value.hasPrefix("postgres://chatos:") else {
            throw PGFailure(message: "Local PostgreSQL failed to start")
        }
        url = value
    }
}

/// Each actor owns a connection and may nest writes using savepoints.
package final class DesktopPostgres {
    private let runtime: PostgresRuntime
    private let db: Handle
    package private(set) var changes: Int32 = 0
    package private(set) var totalChanges: Int64 = 0
    package var inTransaction: Bool { runtime.transactionStatus(db) != 0 }

    package static func schemaResource(_ name: String) throws -> String {
        guard let url = ChatOSCoreResourceBundle.bundle.url(forResource: name, withExtension: "sql") else {
            throw PGFailure(message: "Missing schema \(name)")
        }
        return try String(contentsOf: url, encoding: .utf8)
    }

    /// Fresh stores use the latest schema. Each migration upgrades one older version
    /// under the same schema lock and transaction as the version update.
    package init(at location: URL, component: String, schema: String,
                 migrations: [(DesktopPostgres) throws -> Void] = []) throws {
        let parent = location.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        // Match Rust std::fs::canonicalize, including /private/var and /private/tmp.
        // URL.resolvingSymlinksInPath can strip the /private prefix on macOS.
        guard let resolved = realpath(parent.path, nil) else {
            throw PGFailure(message: "Could not resolve the local store directory")
        }
        defer { free(resolved) }
        let path = (String(cString: resolved) as NSString).appendingPathComponent(location.lastPathComponent)
        let name = "store_" + Data(SHA256.hash(data: Data(path.utf8))).hexString.prefix(48)
        runtime = try PostgresRuntime.shared.get()
        guard let connection = runtime.connect(runtime.url) else { throw PGFailure(message: "PostgreSQL unavailable") }
        db = connection
        guard runtime.status(db) == 0 else { throw PGFailure(message: "Failed to connect to local PostgreSQL") }
        try run("BEGIN")
        try run("SELECT pg_advisory_xact_lock(hashtextextended($1, 0))", [.text(String(name))])
        try run("SET client_min_messages TO warning; CREATE SCHEMA IF NOT EXISTS \(name); SET search_path TO \(name); SET lock_timeout TO '30s'; SET bytea_output TO hex")
        try run("CREATE TABLE IF NOT EXISTS desktop_components (component TEXT PRIMARY KEY, version BIGINT NOT NULL)")
        let rows = try run("SELECT version FROM desktop_components WHERE component = $1", [.text(component)])
        let latest = Int64(migrations.count + 1)
        if let version = rows.first?.integer(0) {
            guard (1...latest).contains(version) else { throw PGFailure(message: "Unsupported PostgreSQL schema version") }
            if version < latest {
                for migrate in migrations.dropFirst(Int(version - 1)) { try migrate(self) }
                try run("UPDATE desktop_components SET version = $2 WHERE component = $1",
                        [.text(component), .integer(latest)])
            }
        } else {
            try run(schema)
            try run("INSERT INTO desktop_components VALUES ($1, $2)", [.text(component), .integer(latest)])
        }
        try run("COMMIT")
        totalChanges = 0
    }

    deinit { runtime.finish(db) }

    // Statements are assembled from trusted fragments, including repeated
    // numbered parameters and variable-length lists. Values never enter SQL.
    private static func parameters(_ template: String) -> String {
        var result = ""
        var next = 1
        var i = template.startIndex
        var quoted = false
        while i < template.endIndex {
            let c = template[i]
            template.formIndex(after: &i)
            if c == "'" { quoted.toggle() }
            guard !quoted && c == "?" else { result.append(c); continue }
            let start = i
            while i < template.endIndex, template[i].isNumber { template.formIndex(after: &i) }
            let number = Int(template[start..<i]) ?? next
            result += "$" + String(number)
            next = max(number + 1, next)
        }
        return result
    }

    @discardableResult
    package func run(_ sql: String, _ values: [PGValue] = []) throws -> [PGRow] {
        let response: Handle?
        if values.isEmpty {
            response = runtime.exec(db, sql)
        } else {
            let parameters = values.map(\.parameter)
            guard !parameters.contains(where: { $0.1?.utf8.contains(0) == true }) else {
                throw PGFailure(message: "PostgreSQL text cannot contain NUL")
            }
            let strings = parameters.map { $0.1.flatMap { strdup($0) } }
            defer { strings.forEach { free($0) } }
            let pointers: [CString?] = strings.map { $0.map { CString($0) } }
            response = runtime.params(db, Self.parameters(sql), Int32(values.count), parameters.map(\.0), pointers, nil, nil, 0)
        }
        guard let response else { throw PGFailure(message: "PostgreSQL connection failed") }
        defer { runtime.clear(response) }
        let status = runtime.resultStatus(response)
        guard status == 1 || status == 2 else {
            // Primary message and constraint only. Omit detail, SQL and credentials.
            let message = runtime.error(response, 77).map { String(cString: $0) } ?? "PostgreSQL query failed"
            throw PGFailure(message: message)
        }
        changes = runtime.changes(response).flatMap { Int32(String(cString: $0)) } ?? 0
        if status == 1 || sql.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("DELETE") {
            totalChanges += Int64(changes)
        }
        let fields = runtime.fields(response)
        return (0..<runtime.count(response)).map { i in
            PGRow(fields: (0..<fields).map { j in
                runtime.isNull(response, i, j) == 1 ? nil : String(cString: runtime.get(response, i, j))
            })
        }
    }

    package func transaction<T>(_ body: () throws -> T) throws -> T {
        let nested = inTransaction
        try run(nested ? "SAVEPOINT store_operation" : "BEGIN")
        do {
            if !nested {
                try run("SELECT pg_advisory_xact_lock(hashtextextended(current_schema()::text,0))")
            }
            let result = try body()
            try run(nested ? "RELEASE store_operation" : "COMMIT")
            return result
        } catch {
            _ = try? run(nested ? "ROLLBACK TO store_operation; RELEASE store_operation" : "ROLLBACK")
            throw error
        }
    }
}
