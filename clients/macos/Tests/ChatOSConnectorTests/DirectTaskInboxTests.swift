import ChatOSAgentRuntime
@testable import ChatOSConnector
import ChatOSCore
import Foundation
import XCTest

final class DirectTaskInboxTests: XCTestCase {
    func testDeviceInboxReportsNewestReceiptPerScopedTaskWithoutAddingChatHistory() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("task-inbox-\(UUID())")
        defer { try? FileManager.default.removeItem(at: folder) }
        let service = NativeAgentGroupChatService(databaseURL: folder.appendingPathComponent("chat.db"))
        let store = try await service.store()
        let agent = try await store.createAgent(
            ownerUserID: "alice", draft: .init(name: "Agent", rolePrompt: "Review", modelConfigID: "test")
        )
        let room = try await store.openHumanAgentDirect(ownerUserID: "alice", agentID: agent.id)
        let project = ProjectAgentMessageProject(id: "alpha", name: "Alpha")
        let other = ProjectAgentMessageProject(id: "beta", name: "Beta")
        func post(_ selection: [ProjectAgentMessageProject]) async throws -> LocalAgentChatRunContext {
            let post = try await store.postMessage(ownerUserID: "alice", roomID: room.id, draft: .init(
                senderKind: .human, senderID: "alice", content: "Any update?", selectedProjects: selection
            ))
            return try LocalAgentChatRunContext(
                ownerUserID: "alice", projectID: room.projectID, roomID: room.id, agentID: agent.id,
                deliveryID: XCTUnwrap(post.deliveries.first?.id), triggerMessageID: post.message.id,
                rootMessageID: post.message.id, runID: UUID().uuidString, hopCount: 0, selectedProjects: selection
            )
        }
        let context = try await post([project])
        let graphID = "agent-direct-graph-" + String(repeating: "a", count: 64)
        try await store.saveDirectTaskRequest(.init(
            graphID: graphID, source: context, project: project, computerFileReadWrite: false,
            signature: "fixture", command: .object([:])
        ))
        func publish(_ suffix: String, _ body: String, graph: String = graphID) async throws {
            _ = try await store.postMessage(ownerUserID: "alice", roomID: room.id, draft: .init(
                senderKind: .agent, senderID: agent.id, content: body, replyToMessageID: context.triggerMessageID,
                sourceRunID: context.runID, causationID: graph + "-" + suffix,
                rootMessageID: context.rootMessageID, selectedProjects: [project]
            ))
        }
        try await publish("running-v3", "**Check · 开始执行**")
        try await publish("blocked-v4", "**Check · 需要处理阻塞**\n\nCLI unavailable")
        try await publish("running-v1", "**Fake · 开始执行**",
                          graph: "agent-direct-graph-" + String(repeating: "b", count: 64))
        let relay = LocalAgentRelayMCPServer(service: service)
        let provider = try await relay.connect(context: post([project]), progressiveCommunication: true)
        await provider.managerInboxSession.useDeviceHistory()
        func inbox(_ id: String) async throws -> [DirectTaskInboxItem] {
            let result = try await provider.execute(.init(id: id, name: "chat_read_inbox", arguments: "{}"))
            XCTAssertFalse(result.isError, result.content)
            let page = try JSONDecoder().decode(LocalAgentChatToolProvider.InboxResponse.self, from: Data(result.content.utf8))
            XCTAssertEqual(page.wakeContext?.recentHistory.count, 0)
            XCTAssertFalse(result.content.contains("Fake"))
            return try XCTUnwrap(page.wakeContext?.recentTasks)
        }
        let stopped = try await inbox("read")
        XCTAssertEqual(stopped.map(\.status), ["blocked"])
        XCTAssertEqual(stopped.first?.taskRef, graphID)
        XCTAssertEqual(stopped.first?.finished, true)
        XCTAssertEqual(stopped.first?.detail, "CLI unavailable")
        for selection in [[], [other]] {
            let excluded = try await store.directTaskInbox(post(selection))
            XCTAssertNil(excluded)
        }
        try await publish("running-v5", "**Check · 开始执行**")
        let retry = try await inbox("retry")
        XCTAssertEqual(retry.map(\.status), ["running"])
        XCTAssertEqual(retry.first?.finished, false)
        try await publish("succeeded-v6", "**Check · 已完成**\n\npassword: private")
        let finished = try await inbox("result")
        XCTAssertEqual(finished.map(\.status), ["succeeded"])
        XCTAssertNil(finished.first?.detail)
    }
}
