@testable import ChatOSConnector
import ChatOSCore
import Foundation
import XCTest

final class ProjectReauthorizationTests: XCTestCase {
    private struct Offline: LocalConnectorPairingTicketProviding {
        func issueLocalConnectorPairingTicket() async throws -> String { throw URLError(.notConnectedToInternet) }
    }

    private let root = FileManager.default.temporaryDirectory.appendingPathComponent("reauthorize-\(UUID())")
    private var project: URL { root.appendingPathComponent("sample") }

    override func setUpWithError() throws {
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: root)
    }

    private func paired(_ id: String, at path: String, owner: String = "alice") throws
        -> (NativeLocalConnectorService, NativeLocalProjectsService) {
        let stateURL = root.appendingPathComponent("state.json")
        var state = NativeConnectorPersistentState.empty
        state.user = .init(id: owner, username: owner, displayName: nil, role: "user")
        state.deviceID = "device"
        state.workspaces = [.init(id: id, alias: id, absoluteRoot: path, fingerprint: "fp-\(id)")]
        try NativeConnectorStateStore(stateURL: stateURL).save(state)
        let connector = try NativeLocalConnectorService(
            configuration: .init(gatewayBaseURL: URL(string: "http://127.0.0.1:1")!, stateURL: stateURL),
            ticketProvider: Offline()
        )
        return (connector, NativeLocalProjectsService(
            connector: connector, databaseURL: root.appendingPathComponent("Projects.pgstore")
        ))
    }

    private func assertUnavailable<T>(_ body: () async throws -> T) async {
        do {
            _ = try await body()
            XCTFail("An unverified project location was accepted")
        } catch { XCTAssertEqual(error as? NativeConnectorError, .workspaceUnavailable) }
    }

    private func assertNotRebound(_ id: String, relative: String) async throws {
        let (connector, service) = try paired("new", at: "/")
        try await service.repairRootWorkspaceBindings(ownerUserID: "alice")
        await assertUnavailable { try await service.projectContext(ownerUserID: "alice", projectID: id) }
        await assertUnavailable { try await service.pluginContext(ownerUserID: "alice", projectID: id) }
        await assertUnavailable { try await connector.resolveProjectPath("local://connector/device/old/\(relative)") }
        let record = try await service.projectRecord(ownerUserID: "alice", projectID: id)
        XCTAssertEqual(record?.draft.workspaceID, "old")
        XCTAssertEqual(record?.revision, 1)
    }

    func testWorkspaceItselfNeverTurnsIntoFilesystemRoot() async throws {
        let (_, service) = try paired("old", at: project.path)
        let created = try await service.create(ownerUserID: "alice", draft: .init(name: "sample", workspaceID: "old"))
        try await assertNotRebound(created.id, relative: "")
    }

    func testSameRelativePathUnderDifferentGrantDoesNotProveIdentity() async throws {
        let relative = String(project.resolvingSymlinksInPath().path.dropFirst())
        let other = root.appendingPathComponent("other")
        try FileManager.default.createDirectory(at: other.appendingPathComponent(relative), withIntermediateDirectories: true)
        let (_, service) = try paired("old", at: other.path)
        let created = try await service.create(ownerUserID: "alice", draft: .init(
            name: "nested", workspaceID: "old", relativeRoot: relative
        ))
        try await assertNotRebound(created.id, relative: relative)
    }

    func testReplacementDirectoryAtOriginalPathCannotInheritProject() async throws {
        let relative = String(project.resolvingSymlinksInPath().path.dropFirst())
        let (_, service) = try paired("old", at: "/")
        let created = try await service.create(ownerUserID: "alice", draft: .init(
            name: "original", workspaceID: "old", relativeRoot: relative
        ))
        try FileManager.default.moveItem(at: project, to: root.appendingPathComponent("saved"))
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: false)
        try await assertNotRebound(created.id, relative: relative)
    }

    func testReissuedRootGrantRetainsVerifiedProjectAcrossReopenAndRename() async throws {
        let relative = String(project.resolvingSymlinksInPath().path.dropFirst())
        let (_, original) = try paired("old", at: "/")
        let created = try await original.create(ownerUserID: "alice", draft: .init(
            name: "original", workspaceID: "old", relativeRoot: relative
        ))
        try await original.rename(ownerUserID: "alice", id: created.id, name: "renamed", expectedRevision: 1)
        let (connector, service) = try paired("new", at: "/")
        try await service.repairRootWorkspaceBindings(ownerUserID: "alice")
        let snapshot = try await service.projectContext(ownerUserID: "alice", projectID: created.id)
        XCTAssertEqual(snapshot.executionTarget.workspaceId, "new")
        XCTAssertEqual(snapshot.executionTarget.relativeRoot, relative)
        XCTAssertEqual(snapshot.projectRevision, 3)
        let plugin = try await service.pluginContext(ownerUserID: "alice", projectID: created.id)
        let uri = try XCTUnwrap(plugin.projectRoot)
        let path = try await connector.resolveProjectPath(uri)
        XCTAssertEqual(path.absoluteURL.path, project.resolvingSymlinksInPath().path)
        XCTAssertEqual(plugin.projectName, "renamed")
    }

    func testLiveLegacyGrantCanBeVerifiedWithoutChangingRevision() async throws {
        let relative = String(project.resolvingSymlinksInPath().path.dropFirst())
        let (_, original) = try paired("old", at: "/")
        let registry = try await original.registry()
        _ = try await registry.create(ownerUserID: "alice", draft: .init(
            name: "A missing project", workspaceID: "old", relativeRoot: relative + "/offline"
        ))
        let live = try await registry.create(ownerUserID: "alice", draft: .init(
            name: "B existing project", workspaceID: "old", relativeRoot: relative
        ))
        try await original.repairRootWorkspaceBindings(ownerUserID: "alice")
        let originalRecord = try await registry.get(ownerUserID: "alice", id: live.id)
        XCTAssertEqual(originalRecord, live)

        let (_, service) = try paired("new", at: "/")
        let snapshot = try await service.projectContext(ownerUserID: "alice", projectID: live.id)
        XCTAssertEqual(snapshot.executionTarget.workspaceId, "new")
        XCTAssertEqual(snapshot.projectRevision, 2)
    }

    func testOfflineVolumeCanReturnWithoutLosingOriginalEvidence() async throws {
        let relative = String(project.resolvingSymlinksInPath().path.dropFirst())
        let (_, service) = try paired("old", at: "/")
        let created = try await service.create(ownerUserID: "alice", draft: .init(
            name: "original", workspaceID: "old", relativeRoot: relative
        ))
        let saved = root.appendingPathComponent("detached")
        try FileManager.default.moveItem(at: project, to: saved)
        try await assertNotRebound(created.id, relative: relative)
        try FileManager.default.moveItem(at: saved, to: project)
        let (_, resumed) = try paired("new", at: "/")
        let snapshot = try await resumed.projectContext(ownerUserID: "alice", projectID: created.id)
        XCTAssertEqual(snapshot.executionTarget.workspaceId, "new")
        XCTAssertEqual(snapshot.projectRevision, 2)
    }

    func testDifferentOwnerCannotUseRecordedDirectoryIdentity() async throws {
        let relative = String(project.resolvingSymlinksInPath().path.dropFirst())
        let (_, service) = try paired("old", at: "/")
        let created = try await service.create(ownerUserID: "alice", draft: .init(
            name: "original", workspaceID: "old", relativeRoot: relative
        ))
        let (_, bob) = try paired("new", at: "/", owner: "bob")
        try await bob.repairRootWorkspaceBindings(ownerUserID: "bob")
        do {
            _ = try await bob.projectContext(ownerUserID: "alice", projectID: created.id)
            XCTFail("Project should not be accessible under a different account")
        } catch let error as ProjectRegistryError {
            guard case .storage = error else { return XCTFail("Unexpected error: \(error)") }
        }
        let record = try await service.projectRecord(ownerUserID: "alice", projectID: created.id)
        XCTAssertEqual(record?.draft.workspaceID, "old")
        XCTAssertEqual(record?.revision, 1)
    }
}
