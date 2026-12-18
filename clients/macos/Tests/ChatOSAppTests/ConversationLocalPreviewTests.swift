import ChatOSCore
import Combine
import Foundation
import XCTest
@testable import ChatOSApp

extension ConversationSessionViewModelTests {
    func testOfflinePreviewRequiresExplicitActionAndCloudRecoveryClearsPending() async throws {
        let service = PreviewHistoryService()
        let session = ConversationSessionViewModel(
            sessionID: "session-1", initialTurns: [], historyStore: ConversationHistoryStore(),
            remoteService: service
        )
        session.activate()
        defer { session.deactivate() }
        try await waitUntil { session.historyError != nil && !session.isRefreshing }
        XCTAssertEqual(session.historySource, .initial)
        let first = await service.reads
        XCTAssertEqual(first, [nil])
        session.showLocalPreview()
        session.showLocalPreview()
        try await waitUntil { session.historySource == .localPreview }
        XCTAssertEqual(session.turns.map(\.id), ["turn-1"])
        XCTAssertFalse(session.hasOlder)
        XCTAssertEqual(session.pendingTurnCount, 1)
        await service.reconnect()
        session.refreshLatest()
        try await waitUntil { session.historySource == .transcript }
        XCTAssertNil(session.historyError)
        XCTAssertEqual(session.turns.map(\.id), ["turn-1"])
        XCTAssertEqual(session.turns.first?.finalAssistantMessage?.text, "任务已完成")
        XCTAssertTrue(session.hasOlder)
        XCTAssertEqual(session.pendingTurnCount, 0)
        let reads = await service.reads
        XCTAssertEqual(reads, [nil, [], nil])
    }
}

private actor PreviewHistoryService: ConversationRemoteServicing {
    private(set) var reads: [[String]?] = []
    private var online = false
    func reconnect() { online = true }
    func issueWebSocketTicket() async throws -> String { "unused" }

    func fetchHistory(_ query: ConversationHistoryQuery) async throws -> HistoryPage {
        reads.append(query.localTurnIDs)
        if !online && query.localTurnIDs == nil { throw URLError(.notConnectedToInternet) }
        let revision: Int64 = online ? 2 : 1
        return HistoryPage(
            turns: [ConversationRemoteServiceStub.turn(revision: revision)],
            olderCursor: online ? "remote" : "local", hasOlder: true, snapshotRevision: revision,
            requestGeneration: query.requestGeneration, pendingTurnIDs: online ? [] : ["turn-1"]
        )
    }
}

@MainActor
final class WorkspaceDirectoryStoreTests: XCTestCase {
    func testRequestSequenceSurvivesSessionEviction() {
        let store = ConversationHistoryStore()
        func session() -> ConversationSessionViewModel {
            ConversationSessionViewModel(sessionID: "session-1", initialTurns: [], historyStore: store)
        }
        let first = session()
        _ = first.nextHistoryRequestGeneration()
        let prior = first.nextHistoryRequestGeneration()
        XCTAssertGreaterThan(session().nextHistoryRequestGeneration(), prior)
    }

    func testLateHistoryFromPreviousAccountCannotReachReusedSessionID() async {
        let coordinator = ConversationCoordinator()
        let old = coordinator.historyStore
        coordinator.projectConversation = coordinator.session("session-1", protecting: []) {
            ConversationSessionViewModel(sessionID: "session-1", initialTurns: [], historyStore: old)
        }
        coordinator.deactivateAll()
        XCTAssertNil(coordinator.projectConversation)
        XCTAssertTrue(coordinator.sessions.isEmpty)
        XCTAssertFalse(coordinator.historyStore === old)
        await old.mergePage(HistoryPage(
            turns: [ConversationRemoteServiceStub.turn(revision: 1)], olderCursor: nil, hasOlder: false,
            snapshotRevision: 1, requestGeneration: 1, pendingTurnIDs: ["turn-1"]
        ), sessionID: "session-1", origin: .localPreview)
        let current = await coordinator.historyStore.snapshot(sessionID: "session-1")
        XCTAssertTrue(current.turns.isEmpty)
        XCTAssertEqual(current.source, .initial)
        XCTAssertNil(current.pendingTurnCount)
    }

    func testProjectChangesReachCompanionsAndResetOnlyAcrossOwners() {
        let resources = WorkspaceResourceStore(remotes: { _ in [] }, applications: { _ in [] }, capabilities: { _ in [] })
        let directory = resources.directory
        var latest: [ResourceItem] = []
        let subscription = directory.projectsPublisher.sink { latest = $0 }
        defer { subscription.cancel() }
        resources.bindOwner("a")
        directory.register(.init(id: "project", name: "One", rootPath: nil, latestConversationID: nil), contactName: nil)
        directory.attach("thread", projectID: "project", contactName: "Agent")
        XCTAssertEqual(latest.first?.conversationID, "thread")
        resources.bindOwner("a")
        XCTAssertEqual(directory.workspaceProjects.first?.latestConversationID, "thread")
        XCTAssertEqual(resources.generation, 2)
        resources.bindOwner("b")
        XCTAssertTrue(directory.workspaceProjects.isEmpty)
        XCTAssertTrue(latest.isEmpty)
        resources.bindOwner(nil)
        XCTAssertEqual(resources.generation, 4)
    }
}
