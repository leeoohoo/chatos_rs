import ChatOSCore
import Combine
import Foundation
import XCTest
@testable import ChatOSApp

@MainActor
final class WorkspaceResourceStoreTests: XCTestCase {
    func testPreviousAccountCannotPublishListsOrClearTheNewSpinner() async throws {
        let delayed = DelayedList<RemoteConnection>()
        let store = WorkspaceResourceStore(
            remotes: { _ in try await delayed.read() },
            applications: { owner in
                [.init(pluginID: owner, componentKey: "app", displayName: owner,
                       description: "", requiresLocalRuntime: false)]
            },
            capabilities: { _ in [] }
        )
        store.bind(.init(ownerUserID: "first", generation: 1))
        await store.refreshPlugins(onLoaded: {})?.value
        XCTAssertEqual(store.pluginApplications.first?.pluginID, "first")
        let old = store.refreshRemotes()
        try await delayed.waitForRead()
        store.bind(.init(ownerUserID: "second", generation: 2))
        XCTAssertTrue(store.pluginApplications.isEmpty)
        let current = store.refreshRemotes()
        try await delayed.waitForRead()
        await delayed.finish([connection("old")])
        await old?.value
        XCTAssertTrue(store.remoteConnections.isEmpty)
        XCTAssertTrue(store.isRemoteConnectionsLoading)
        await delayed.finish([connection("new")])
        await current?.value
        XCTAssertEqual(store.remoteConnections.map(\.id), ["new"])
        XCTAssertFalse(store.isRemoteConnectionsLoading)
        store.bind(nil)
        XCTAssertTrue(store.remoteConnections.isEmpty)
        XCTAssertNil(store.refreshRemotes())
    }

    func testStaleListingCannotUndoSaveOrDelete() async throws {
        let delayed = DelayedList<RemoteConnection>()
        let store = WorkspaceResourceStore(
            remotes: { _ in try await delayed.read() },
            applications: { _ in [] },
            capabilities: { _ in [] }
        )
        store.bind(.init(ownerUserID: "owner", generation: 1))
        store.saveRemote(connection("server10"))
        let old = store.refreshRemotes()
        try await delayed.waitForRead()
        let afterSave = store.saveRemote(connection("server2"))
        try await delayed.waitForRead()
        await delayed.finish([connection("server10")])
        await old?.value
        XCTAssertEqual(store.remoteConnections.map(\.id), ["server2", "server10"])
        let afterDelete = store.removeRemote(id: "server10")
        try await delayed.waitForRead()
        await delayed.finish([connection("server10"), connection("server2")])
        await delayed.finish([connection("server2")])
        await afterSave?.value
        await afterDelete?.value
        XCTAssertFalse(store.isRemoteConnectionsLoading)
        XCTAssertEqual(store.remoteConnections.map(\.id), ["server2"])
    }

    func testToolOnlyPluginsRefreshIndependentlyOfAppIDsAndIgnoreOldResponses() async throws {
        let delayed = DelayedList<ComposerCapabilityCandidate>()
        let store = WorkspaceResourceStore(
            remotes: { _ in [] },
            applications: { _ in [] },
            capabilities: { _ in try await delayed.read() }
        )
        store.bind(.init(ownerUserID: "first", generation: 1))
        let initial = store.loadCapabilitiesIfNeeded()
        try await delayed.waitForRead()
        XCTAssertNil(store.loadCapabilitiesIfNeeded())
        let candidate = ComposerCapabilityCandidate(
            selection: .plugin(key: "reader", componentKey: "tools", displayName: "Reader"),
            subtitle: ""
        )
        await delayed.finish([candidate])
        await initial?.value
        XCTAssertEqual(store.pluginCandidates, [candidate])
        XCTAssertNil(store.loadCapabilitiesIfNeeded())
        await store.refreshPlugins(onLoaded: {})?.value
        try await delayed.waitForRead()
        store.bind(.init(ownerUserID: "second", generation: 2))
        XCTAssertTrue(store.pluginCandidates.isEmpty)
        await delayed.finish([candidate])
        let next = store.loadCapabilitiesIfNeeded()
        try await delayed.waitForRead()
        await delayed.finish([])
        await next?.value
        XCTAssertTrue(store.pluginCandidates.isEmpty)
    }

    func testPluginRefreshRetriesFailedCapabilitiesWithoutReopeningComposer() async throws {
        let delayed = DelayedList<ComposerCapabilityCandidate>()
        let store = WorkspaceResourceStore(
            remotes: { _ in [] },
            applications: { _ in [] },
            capabilities: { _ in try await delayed.read() }
        )
        store.bind(.init(ownerUserID: "owner", generation: 1))
        let first = store.loadCapabilitiesIfNeeded()
        try await delayed.waitForRead()
        await delayed.fail()
        await first?.value
        XCTAssertNotNil(store.capabilityError)

        await store.refreshPlugins(onLoaded: {})?.value
        try await delayed.waitForRead()
        let candidate = ComposerCapabilityCandidate(
            selection: .plugin(key: "reader", componentKey: "tools", displayName: "Reader"),
            subtitle: ""
        )
        await delayed.finish([candidate])
        let deadline = ContinuousClock.now + .seconds(2)
        while store.pluginCandidates.isEmpty && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertTrue(store.pluginApplications.isEmpty)
        XCTAssertEqual(store.pluginCandidates, [candidate])
        XCTAssertNil(store.capabilityError)
        XCTAssertNil(store.loadCapabilitiesIfNeeded())
    }

    func testSendingOnlyInvalidatesComposerAndHistoryOnlyInvalidatesConversation() {
        let session = ConversationSessionViewModel(
            sessionID: "session", initialTurns: [], historyStore: ConversationHistoryStore()
        )
        var sessionChanges = 0
        var draftChanges = 0
        let all = session.objectWillChange.sink { sessionChanges += 1 }
        let composer = session.composerState.objectWillChange.sink { draftChanges += 1 }
        defer { all.cancel(); composer.cancel() }

        session.isSending = true
        XCTAssertEqual(sessionChanges, 0)
        XCTAssertEqual(draftChanges, 1)
        session.historyError = "failed"
        XCTAssertEqual(sessionChanges, 1)
        XCTAssertEqual(draftChanges, 1)
    }

    private func connection(_ id: String) -> RemoteConnection {
        RemoteConnection(
            id: id, name: id, host: "example.invalid", port: 22, username: "user",
            authenticationType: .privateKey, hasPassword: false, hasPrivateKeyPath: false,
            hasCertificatePath: false, defaultRemotePath: nil, hostKeyPolicy: .strict,
            localConnectorDeviceID: "device", localConnectorWorkspaceID: "workspace",
            jumpEnabled: false, jumpConnectionID: nil, jumpHost: nil, jumpPort: nil,
            jumpUsername: nil, hasJumpPrivateKeyPath: false, hasJumpCertificatePath: false,
            hasJumpPassword: false, lastActiveAt: nil
        )
    }
}

private actor DelayedList<Element: Sendable> {
    private var pending: [CheckedContinuation<[Element], Error>] = []
    private var unobservedReads = 0

    func read() async throws -> [Element] {
        try await withCheckedThrowingContinuation { continuation in
            pending.append(continuation)
            unobservedReads += 1
        }
    }

    func waitForRead() async throws {
        let deadline = ContinuousClock.now + .seconds(2)
        while unobservedReads == 0 {
            guard ContinuousClock.now < deadline else { throw URLError(.timedOut) }
            try await Task.sleep(for: .milliseconds(5))
        }
        unobservedReads -= 1
    }

    func fail() {
        pending.removeFirst().resume(throwing: URLError(.notConnectedToInternet))
    }

    func finish(_ values: [Element]) {
        pending.removeFirst().resume(returning: values)
    }
}
