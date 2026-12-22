import ChatOSConnector
import ChatOSCore
import Foundation
import XCTest

final class PostgresProjectRegistryTests: XCTestCase {
    private let draft = LocalProjectDraft(name: "项目", workspaceID: "workspace-1", relativeRoot: "apps/example")

    private func databaseURL() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("project-registry-\(UUID().uuidString)/projects.db")
    }

    func testConcurrentRegistrationsAcrossConnectionsCreateOneBinding() async throws {
        let url = databaseURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let registries = try (0..<4).map { _ in try PostgresProjectRegistry(databaseURL: url) }
        let project = draft
        let successes = try await withThrowingTaskGroup(of: Int.self) { group in
            for registry in registries {
                group.addTask {
                    do {
                        _ = try await registry.create(ownerUserID: "alice", draft: project)
                        return 1
                    } catch ProjectRegistryError.duplicateDirectory {
                        return 0
                    }
                }
            }
            var count = 0
            for try await result in group { count += result }
            return count
        }
        XCTAssertEqual(successes, 1)
        let records = try await registries[0].list(ownerUserID: "alice")
        XCTAssertEqual(records.count, 1)
    }

    func testDirectoryUniquenessIncludesArchivedButAllowsRemovalAndOtherOwners() async throws {
        let url = databaseURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let registry = try PostgresProjectRegistry(databaseURL: url)
        let second = try PostgresProjectRegistry(databaseURL: url)
        let created = try await registry.create(ownerUserID: "alice", draft: draft)
        _ = try await second.create(ownerUserID: "bob", draft: draft)
        let archived = try await registry.update(ownerUserID: "alice", id: created.id,
                                                 expectedRevision: 1, draft: draft, status: .archived)
        do {
            _ = try await second.create(ownerUserID: "alice", draft: draft)
            XCTFail("duplicate")
        } catch { XCTAssertEqual(error as? ProjectRegistryError, .duplicateDirectory) }
        let other = try await second.create(ownerUserID: "alice", draft: .init(name: "other", workspaceID: "other"))
        do {
            _ = try await registry.update(ownerUserID: "alice", id: other.id, expectedRevision: 1, draft: draft, status: .active)
            XCTFail("duplicate rebind")
        } catch { XCTAssertEqual(error as? ProjectRegistryError, .duplicateDirectory) }
        _ = try await registry.update(ownerUserID: "alice", id: created.id,
                                      expectedRevision: archived.revision, draft: draft, status: .removed)
        _ = try await second.create(ownerUserID: "alice", draft: draft)
    }

    func testOldProjectTypeIsIgnoredAndNotReencoded() throws {
        let legacy = Data(#"{"name":"项目","workspaceID":"workspace-1","relativeRoot":"apps/example","projectTypeKey":"retired"}"#.utf8)
        let decoded = try JSONDecoder().decode(LocalProjectDraft.self, from: legacy)
        XCTAssertEqual(decoded, draft)
        try decoded.validate()
        let encoded = try JSONEncoder().encode(decoded)
        XCTAssertFalse(String(decoding: encoded, as: UTF8.self).contains("projectTypeKey"))
    }

    func testOfflineCreateSurvivesReopenAndIsAccountScoped() async throws {
        let url = databaseURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let registry = try PostgresProjectRegistry(databaseURL: url)
        let created = try await registry.create(ownerUserID: "alice", draft: draft)
        let reopened = try PostgresProjectRegistry(databaseURL: url)
        let records = try await reopened.list(ownerUserID: "alice")
        let other = try await reopened.list(ownerUserID: "bob")
        let missing = try await reopened.get(ownerUserID: "bob", id: created.id)
        XCTAssertEqual(records, [created])
        XCTAssertTrue(other.isEmpty)
        XCTAssertNil(missing)
    }

    func testRenameRebindAndRePairKeepIdentityAndFrozenSnapshot() async throws {
        let url = databaseURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let registry = try PostgresProjectRegistry(databaseURL: url)
        let created = try await registry.create(ownerUserID: "alice", draft: draft)
        let snapshot = try ProjectContextSnapshot(record: created, deviceID: "old-device")
        let changed = try await registry.update(
            ownerUserID: "alice", id: created.id, expectedRevision: 1,
            draft: .init(name: "renamed", workspaceID: "workspace-2", relativeRoot: "moved"), status: .active
        )
        let newSnapshot = try ProjectContextSnapshot(record: changed, deviceID: "new-device")
        XCTAssertEqual(created.id, changed.id)
        XCTAssertEqual(changed.revision, 2)
        XCTAssertEqual(snapshot.executionTarget.relativeRoot, "apps/example")
        XCTAssertEqual(snapshot.executionTarget.deviceId, "old-device")
        XCTAssertEqual(newSnapshot.executionTarget.deviceId, "new-device")
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(snapshot)) as? [String: Any])
        XCTAssertEqual(Set(json.keys), ["schemaVersion", "projectId", "projectName", "projectRevision", "executionTarget"])
        XCTAssertEqual(json["projectId"] as? String, created.id)
    }

    func testConcurrentWritersCannotOverwriteRevision() async throws {
        let url = databaseURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let registry = try PostgresProjectRegistry(databaseURL: url)
        let second = try PostgresProjectRegistry(databaseURL: url)
        let created = try await registry.create(ownerUserID: "alice", draft: draft)
        _ = try await registry.update(ownerUserID: "alice", id: created.id, expectedRevision: 1, draft: draft, status: .archived)
        do {
            _ = try await second.update(ownerUserID: "alice", id: created.id, expectedRevision: 1, draft: draft, status: .active)
            XCTFail("Stale write accepted")
        } catch { XCTAssertEqual(error as? ProjectRegistryError, .revisionConflict) }
        let active = try await registry.list(ownerUserID: "alice")
        XCTAssertTrue(active.isEmpty)
        let restored = try await registry.update(ownerUserID: "alice", id: created.id, expectedRevision: 2, draft: draft, status: .active)
        XCTAssertEqual(restored.revision, 3)
    }

    func testPortablePathValidationAndInactiveSnapshotRejection() throws {
        for path in ["/absolute", "../escape", "a/../b", "a/./b", "a//b", "a/", "C:/repo", "a\\b", "a\0b", " leading", "trailing "] {
            XCTAssertThrowsError(try LocalProjectDraft(name: "project", workspaceID: "ws", relativeRoot: path).validate(), path)
        }
        for path in ["", "子目录/repo", "space here", "a%20b"] {
            XCTAssertNoThrow(try LocalProjectDraft(name: "project", workspaceID: "ws", relativeRoot: path).validate())
        }
        let archived = LocalProjectRecord(id: "id", ownerUserID: "alice", draft: draft, status: .archived, createdAtUnixMs: 1, updatedAtUnixMs: 1)
        XCTAssertThrowsError(try ProjectContextSnapshot(record: archived, deviceID: "device"))
    }

    func testUnsupportedSchemaDoesNotBecomeAnEmptyRegistry() throws {
        let url = databaseURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        _ = try PostgresProjectRegistry(databaseURL: url)
        let db = try DesktopPostgres(at: url, component: "test", schema: "SELECT 1")
        try db.run("UPDATE desktop_components SET version=99 WHERE component='projects'")
        XCTAssertThrowsError(try PostgresProjectRegistry(databaseURL: url))
    }

}
