import ChatOSCore
import Foundation

/// Account-scoped, local-only authority. Opening a corrupt database fails closed; it never
/// becomes an empty registry. No API client, connector pairing or plugin installation is needed.
public actor PostgresProjectRegistry: ProjectRegistry {
    private let database: DesktopPostgres

    public init(databaseURL: URL) throws {
        do {
            database = try DesktopPostgres(at: databaseURL, component: "projects",
                schema: ProjectRegistryValidation.schema())
            // Mac-only evidence, including for v1 registries shared with older clients.
            let store = database
            _ = try store.transaction {
                try store.run("""
                    CREATE TABLE IF NOT EXISTS local_project_root_identities (
                        owner_user_id TEXT NOT NULL, project_id TEXT NOT NULL, digest TEXT NOT NULL,
                        PRIMARY KEY(owner_user_id, project_id),
                        FOREIGN KEY(owner_user_id, project_id) REFERENCES local_project_records(owner_user_id, id)
                            ON DELETE CASCADE
                    )
                    """)
            }
        } catch {
            throw ProjectRegistryError.storage(error.localizedDescription)
        }
    }

    public func list(ownerUserID: String, includeInactive: Bool = false) throws -> [LocalProjectRecord] {
        try ProjectRegistryValidation.identifier(ownerUserID, field: "ownerUserID")
        return try query(
            "SELECT \(Self.columns) FROM local_project_records WHERE owner_user_id = ?"
                + (includeInactive ? "" : " AND status = 'active'") + " ORDER BY name, id",
            [.text(ownerUserID)], row: readRecord
        )
    }

    public func get(ownerUserID: String, id: String) throws -> LocalProjectRecord? {
        try ProjectRegistryValidation.identifier(ownerUserID, field: "ownerUserID")
        try ProjectRegistryValidation.identifier(id, field: "id")
        return try query(
            "SELECT \(Self.columns) FROM local_project_records WHERE owner_user_id = ? AND id = ?",
            [.text(ownerUserID), .text(id)], row: readRecord
        ).first
    }

    /// Used only to fence cleanup of a just-created managed directory. The lookup deliberately
    /// spans owners so one account can never remove an empty directory already registered by
    /// another account sharing the same local workspace grant.
    public func containsRegisteredPath(
        workspaceID: String,
        relativeRoot: String
    ) throws -> Bool {
        try ProjectRegistryValidation.routeIdentifier(workspaceID, field: "workspaceID")
        try ProjectRegistryValidation.relativeRoot(relativeRoot)
        return try query(
            "SELECT 1 FROM local_project_records "
                + "WHERE workspace_id = ? AND relative_root = ? AND status != 'removed' LIMIT 1",
            [.text(workspaceID), .text(relativeRoot)],
            row: { _ in true }
        ).first == true
    }

    public func create(ownerUserID: String, draft: LocalProjectDraft) throws -> LocalProjectRecord {
        try create(ownerUserID: ownerUserID, draft: draft, aliases: [:])
    }

    func create(
        ownerUserID: String, draft: LocalProjectDraft, aliases: [String: String], rootIdentity: RootProjectIdentity? = nil
    ) throws -> LocalProjectRecord {
        let now = Self.now()
        let record = LocalProjectRecord(
            id: UUID().uuidString.lowercased(), ownerUserID: ownerUserID, draft: draft,
            createdAtUnixMs: now, updatedAtUnixMs: now
        )
        try record.validate()
        return try transaction {
            for (workspace, root) in aliases {
                let exists = try query("""
                    SELECT 1 FROM local_project_records WHERE owner_user_id = ? AND workspace_id = ?
                        AND relative_root = ? AND status <> 'removed' LIMIT 1
                    """, [.text(ownerUserID), .text(workspace), .text(root)]) { _ in true }
                guard exists.isEmpty else { throw ProjectRegistryError.duplicateDirectory }
            }
            try insert(record)
            if let rootIdentity { try insertIdentity(rootIdentity.digest, for: record) }
            return record
        }
    }

    public func update(
        ownerUserID: String, id: String, expectedRevision: Int64,
        draft: LocalProjectDraft, status: LocalProjectStatus
    ) throws -> LocalProjectRecord {
        try update(ownerUserID: ownerUserID, id: id, expectedRevision: expectedRevision, draft: draft,
                   status: status, verifiedRootIdentity: nil)
    }

    func rootIdentity(for record: LocalProjectRecord) throws -> String? {
        try query("""
            SELECT digest FROM local_project_root_identities WHERE owner_user_id = ? AND project_id = ?
            """, [.text(record.ownerUserID), .text(record.id)]) { $0.text(0) }.first ?? nil
    }

    private func insertIdentity(_ digest: String, for record: LocalProjectRecord) throws {
        try execute("""
            INSERT INTO local_project_root_identities (owner_user_id, project_id, digest)
            SELECT owner_user_id, id, ? FROM local_project_records
            WHERE owner_user_id = ? AND id = ? AND revision = ? AND status = 'active'
            ON CONFLICT DO NOTHING
            """, [.text(digest), .text(record.ownerUserID), .text(record.id), .integer(record.revision)])
    }

    func rememberRootIdentity(_ identity: RootProjectIdentity, for record: LocalProjectRecord) throws {
        guard try rootIdentity(for: record) == nil else { return }
        try transaction { try insertIdentity(identity.digest, for: record) }
    }

    func rebindRootProject(
        _ record: LocalProjectRecord, to workspaceID: String, expectedIdentity: String
    ) throws -> LocalProjectRecord {
        let draft = LocalProjectDraft(name: record.draft.name, description: record.draft.description,
                                      workspaceID: workspaceID, relativeRoot: record.draft.relativeRoot)
        return try update(ownerUserID: record.ownerUserID, id: record.id, expectedRevision: record.revision,
                          draft: draft, status: .active, verifiedRootIdentity: expectedIdentity)
    }

    private func update(
        ownerUserID: String, id: String, expectedRevision: Int64,
        draft: LocalProjectDraft, status: LocalProjectStatus, verifiedRootIdentity: String?
    ) throws -> LocalProjectRecord {
        try transaction {
            guard let old = try get(ownerUserID: ownerUserID, id: id) else { throw ProjectRegistryError.notFound }
            guard old.revision == expectedRevision else { throw ProjectRegistryError.revisionConflict }
            guard old.status != .removed else { throw ProjectRegistryError.removed }
            if let verifiedRootIdentity {
                guard old.status == .active, !draft.relativeRoot.isEmpty, old.draft.relativeRoot == draft.relativeRoot,
                      try rootIdentity(for: old) == verifiedRootIdentity else { throw ProjectRegistryError.revisionConflict }
            } else if status == .removed || old.draft.workspaceID != draft.workspaceID || old.draft.relativeRoot != draft.relativeRoot {
                try execute("DELETE FROM local_project_root_identities WHERE owner_user_id = ? AND project_id = ?",
                            [.text(ownerUserID), .text(id)])
            }
            let record = LocalProjectRecord(
                id: id, ownerUserID: ownerUserID, draft: draft, revision: old.revision + 1,
                status: status, createdAtUnixMs: old.createdAtUnixMs,
                updatedAtUnixMs: max(Self.now(), old.updatedAtUnixMs)
            )
            try record.validate()
            try execute("""
                UPDATE local_project_records SET name = ?, description = ?, workspace_id = ?,
                relative_root = ?, revision = ?, status = ?, updated_at_unix_ms = ?
                WHERE owner_user_id = ? AND id = ? AND revision = ?
                """, [
                    .text(draft.name), .text(draft.description), .text(draft.workspaceID), .text(draft.relativeRoot),
                    .integer(record.revision), .text(status.rawValue), .integer(record.updatedAtUnixMs),
                    .text(ownerUserID), .text(id), .integer(expectedRevision),
                ])
            guard database.changes == 1 else { throw ProjectRegistryError.revisionConflict }
            return record
        }
    }

    private func insert(_ record: LocalProjectRecord) throws {
        try execute("INSERT INTO local_project_records (\(Self.columns)) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)", [
            .text(record.ownerUserID), .text(record.id), .text(record.draft.name), .text(record.draft.description),
            .text(record.draft.workspaceID), .text(record.draft.relativeRoot), .integer(record.revision),
            .text(record.status.rawValue), .integer(record.createdAtUnixMs), .integer(record.updatedAtUnixMs),
        ])
    }

    private func readRecord(_ statement: PGRow) throws -> LocalProjectRecord {
        guard let status = LocalProjectStatus(rawValue: Self.string(statement, 7)) else {
            throw ProjectRegistryError.storage("invalid project status")
        }
        let record = LocalProjectRecord(
            id: Self.string(statement, 1), ownerUserID: Self.string(statement, 0),
            draft: LocalProjectDraft(name: Self.string(statement, 2), description: Self.string(statement, 3),
                                     workspaceID: Self.string(statement, 4), relativeRoot: Self.string(statement, 5)),
            revision: statement.integer(6), status: status,
            createdAtUnixMs: statement.integer(8), updatedAtUnixMs: statement.integer(9)
        )
        try record.validate()
        return record
    }

    private func query<T>(_ sql: String, _ values: [PGValue] = [], row: (PGRow) throws -> T) throws -> [T] {
        do { return try database.run(sql, values).map(row) }
        catch let error as PGFailure {
            if error.message.contains("local_project_live_binding") { throw ProjectRegistryError.duplicateDirectory }
            throw ProjectRegistryError.storage(error.message)
        }
    }

    private func execute(_ sql: String, _ values: [PGValue] = []) throws {
        let _: [Void] = try query(sql, values) { _ in }
    }

    private func transaction<T>(_ body: () throws -> T) throws -> T {
        try database.transaction(body)
    }

    private static func string(_ row: PGRow, _ index: Int32) -> String {
        row.text(index) ?? ""
    }

    private static func now() -> Int64 { Int64(Date().timeIntervalSince1970 * 1_000) }

    private static let columns = "owner_user_id, id, name, description, workspace_id, relative_root, revision, status, created_at_unix_ms, updated_at_unix_ms"
}
