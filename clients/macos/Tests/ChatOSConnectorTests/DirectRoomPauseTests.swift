import ChatOSAgentRuntime
@testable import ChatOSConnector
import ChatOSCore
import Foundation
import XCTest

final class DirectRoomPauseTests: XCTestCase {
    func testDirectPauseSurvivesHostAndChatRestartAndLeavesOtherRoomsRunnable() async throws {
        guard let executable = ProcessInfo.processInfo.environment["CHATOS_LOCAL_AGENT_HOST_PATH"] else {
            throw XCTSkip("Requires the Local Agent Host")
        }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("pause-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("chat.db")
        let service = NativeAgentGroupChatService(databaseURL: url)
        let store = try await service.store()
        let host = NativeLocalAgentHostLifecycle(configuration: .init(
            executableURL: URL(fileURLWithPath: executable), databaseURL: root.appendingPathComponent("host.db"),
            memorySourceID: "direct-pause-test"
        ))
        let connector = try NativeLocalConnectorService(
            configuration: .init(gatewayBaseURL: URL(string: "http://127.0.0.1:1")!,
                                 stateURL: root.appendingPathComponent("connector.json")),
            ticketProvider: DirectTaskTicketProvider()
        )
        func controller(_ chat: NativeAgentGroupChatService) -> NativeLocalAgentDirectProjectTasks {
            .init(host: host, conversations: .init(host: host, workspace: .init(host: host)),
                  projects: .init(connector: connector, databaseURL: root.appendingPathComponent("projects.db")),
                  groupChat: chat, wakeWorker: {})
        }
        let first = try await store.createAgent(ownerUserID: "alice", draft: .init(
            name: "First", rolePrompt: "Read", modelConfigID: "test"
        ))
        let second = try await store.createAgent(ownerUserID: "alice", draft: .init(
            name: "Second", rolePrompt: "Read", modelConfigID: "test"
        ))
        let room = try await store.openHumanAgentDirect(ownerUserID: "alice", agentID: first.id)
        let other = try await store.openHumanAgentDirect(ownerUserID: "alice", agentID: second.id)
        do {
            try await host.startForBootstrap(ownerUserID: "alice")
            let tasks = controller(service)
            let idle = try await store.directRoomWork(ownerUserID: "alice", roomID: room.id)
            XCTAssertFalse(idle.hasWork)
            try await tasks.setPaused(true, ownerUserID: "alice", roomID: room.id)
            let unchanged = try await tasks.executionState(ownerUserID: "alice", roomID: room.id)
            XCTAssertEqual(unchanged, .active)
            // A room paused by an older client may now have only a scheduled
            // heartbeat left. Reading the room does not wake it. A new send can.
            let expired = try await store.postMessage(ownerUserID: "alice", roomID: room.id, draft: .init(
                senderKind: .human, senderID: "alice", content: "Finishing"
            ))
            let finalDelivery = try await store.claimNextDelivery(ownerUserID: "alice", agentID: first.id, nowUnixMs: 30)
            let expiredID = try XCTUnwrap(finalDelivery?.id)
            XCTAssertEqual(expiredID, expired.deliveries.first?.id)
            try await tasks.setPaused(true, ownerUserID: "alice", roomID: room.id)
            _ = try await store.failDelivery(ownerUserID: "alice", deliveryID: expiredID, error: "done", nowUnixMs: 35)
            let held = try await store.directRoomWork(ownerUserID: "alice", roomID: room.id)
            XCTAssertTrue(held.isPaused)
            XCTAssertFalse(held.hasWork)
            try await tasks.resumeIdleRoomForSend(ownerUserID: "alice", roomID: room.id)
            let ready = try await tasks.executionState(ownerUserID: "alice", roomID: room.id)
            XCTAssertEqual(ready, .active)
            let pendingChange = try await store.postMessage(ownerUserID: "alice", roomID: room.id, draft: .init(
                senderKind: .human, senderID: "alice", content: "Write files", selectedProjects: []
            ))
            try await tasks.setPaused(true, ownerUserID: "alice", roomID: room.id)
            try await tasks.changePausedWork(ownerUserID: "alice", roomID: room.id, graphID: nil, text: "Preview only")
            let old = try await store.delivery(ownerUserID: "alice", deliveryID: XCTUnwrap(pendingChange.deliveries.first?.id))
            XCTAssertEqual(old?.status, .cancelled)
            let transcript = try await store.listMessages(ownerUserID: "alice", roomID: room.id)
            XCTAssertEqual(transcript.filter { $0.content == "Preview only" }.count, 1)
            try await tasks.setPaused(true, ownerUserID: "alice", roomID: room.id)
            try await tasks.changePausedWork(ownerUserID: "alice", roomID: room.id, graphID: nil, text: nil)
            let initial = try await store.postMessage(ownerUserID: "alice", roomID: room.id, draft: .init(
                senderKind: .human, senderID: "alice", content: "First"
            ))
            let waiting = try await store.directRoomWork(ownerUserID: "alice", roomID: room.id)
            XCTAssertTrue(waiting.hasDelivery)
            let otherWork = try await store.directRoomWork(ownerUserID: "alice", roomID: other.id)
            XCTAssertFalse(otherWork.hasWork)
            let started = try await store.claimForScheduling(ownerUserID: "alice", roomID: room.id,
                                                             agentID: first.id, lane: .manager, nowUnixMs: 90)
            let claimID = try XCTUnwrap(started?.id)
            XCTAssertEqual(claimID, initial.deliveries.first?.id)
            let saved = try await store.postMessage(ownerUserID: "alice", roomID: room.id, draft: .init(
                senderKind: .human, senderID: "alice", content: "Queued", selectedProjects: []
            ))
            try await tasks.setPaused(true, ownerUserID: "alice", roomID: room.id)
            let registering = try await tasks.executionState(ownerUserID: "alice", roomID: room.id)
            XCTAssertEqual(registering, .pausing)
            let acquired = await service.activeDeliveryRegistry.acquire(
                deliveryID: claimID, ownerUserID: "alice", agentID: first.id, lane: .manager, roomID: room.id
            )
            XCTAssertEqual(acquired, .acquired)
            await store.finishClaimRegistration(claimID)
            _ = try await store.failDelivery(ownerUserID: "alice", deliveryID: claimID, error: "test", nowUnixMs: 95)
            let draining = try await tasks.executionState(ownerUserID: "alice", roomID: room.id)
            XCTAssertEqual(draining, .pausing)
            await service.activeDeliveryRegistry.unregister(deliveryID: claimID)
            do {
                _ = try await store.postMessage(ownerUserID: "alice", roomID: room.id, draft: .init(
                    senderKind: .human, senderID: "alice", content: "Must remain a draft", selectedProjects: []
                ))
                XCTFail("Paused chats must not enqueue another user message")
            } catch is DirectRoomPausedError {}
            let messages = try await store.listMessages(ownerUserID: "alice", roomID: room.id)
            XCTAssertFalse(messages.contains { $0.content == "Must remain a draft" })
            let pending = try await store.hasPendingDeliveries(ownerUserID: "alice")
            XCTAssertFalse(pending)
            _ = try await store.postMessage(ownerUserID: "alice", roomID: other.id, draft: .init(
                senderKind: .human, senderID: "alice", content: "Go", selectedProjects: []
            ))
            let unaffected = try await store.claimNextDelivery(ownerUserID: "alice", agentID: second.id, nowUnixMs: 100)
            XCTAssertEqual(unaffected?.roomID, other.id)
            await host.stop()
            try await host.startForBootstrap(ownerUserID: "alice")
            let next = NativeAgentGroupChatService(databaseURL: url)
            let reopened = try await next.store()
            let resumed = controller(next)
            let paused = try await resumed.executionState(ownerUserID: "alice", roomID: room.id)
            XCTAssertEqual(paused, .paused)
            let denied = try await reopened.claimNextDelivery(ownerUserID: "alice", agentID: first.id, nowUnixMs: 200)
            XCTAssertNil(denied)
            try await resumed.setPaused(false, ownerUserID: "alice", roomID: room.id)
            let active = try await resumed.executionState(ownerUserID: "alice", roomID: room.id)
            XCTAssertEqual(active, .active)
            let claim = try await reopened.claimNextDelivery(ownerUserID: "alice", agentID: first.id, nowUnixMs: 300)
            XCTAssertEqual(claim?.id, try XCTUnwrap(saved.deliveries.first?.id))
            let duplicate = try await reopened.claimNextDelivery(ownerUserID: "alice", agentID: first.id, nowUnixMs: 301)
            XCTAssertNil(duplicate)
        } catch {
            await host.stop()
            throw error
        }
        await host.stop()
    }

    func testWorkerPausesBetweenWritesAndResumesFromSavedReceipt() async throws {
        guard let path = ProcessInfo.processInfo.environment["CHATOS_TEST_AGENT_WORKER_PATH"] else {
            throw XCTSkip("Requires a built Agent Worker")
        }
        let url = URL(fileURLWithPath: path)
        let log = WriteLog()
        let tools = ["write", "finish"].map { name in
            AgentToolDefinition(name: name, description: name, schema: Data(#"{"type":"object"}"#.utf8),
                                effect: name == "write" ? .write : .terminal)
        }
        let execute: AgentRuntime.Executor = { call in
            await log.add(call.id)
            return .init("saved")
        }
        let start = AgentRunCheckpoint(scope: "test", messages: [.init(role: .user, content: "Start")])
        let checkpoint = try await AgentWorkerProcessClient(executableURL: url).executeRun(
            checkpoint: start, scope: start.scope, policy: .init(), model: WriteModel(), tools: tools,
            execute: execute, completionCheck: { nil }, contextProvider: nil,
            shouldPause: { await log.ids.count == 1 }, record: { _, _ in }
        )
        XCTAssertEqual(checkpoint.status, .paused)
        XCTAssertEqual(checkpoint.pausedByUser, true)
        XCTAssertTrue(LocalAgentGroupChatScheduler.isAutomaticTriggerRecoveryEligible(checkpoint))
        XCTAssertNil(checkpoint.inFlightCallID)
        XCTAssertEqual(checkpoint.pendingCalls.map(\.id), ["second"])
        XCTAssertNotNil(checkpoint.receipts["first"])
        let saved = try JSONDecoder().decode(AgentRunCheckpoint.self, from: JSONEncoder().encode(checkpoint))
        let done = try await AgentWorkerProcessClient(executableURL: url).executeRun(
            checkpoint: saved, scope: saved.scope, policy: .init(), model: WriteModel(), tools: tools,
            execute: execute, completionCheck: { nil }, contextProvider: nil, record: { _, _ in }
        )
        XCTAssertEqual(done.status, .completed)
        XCTAssertNil(done.pausedByUser)
        let ids = await log.ids
        XCTAssertEqual(ids, ["first", "second", "finish"])
    }
}

private actor WriteLog {
    var ids: [String] = []
    func add(_ id: String) { ids.append(id) }
}

private struct WriteModel: AgentModelClient {
    func complete(messages: [AgentMessage], tools: [AgentToolDefinition], timeout: TimeInterval) async throws -> AgentMessage {
        let calls: [AgentToolCall] = messages.contains { $0.role == .tool }
            ? [.init(id: "finish", name: "finish", arguments: "{}")]
            : ["first", "second"].map { .init(id: $0, name: "write", arguments: #"{"value":"\#($0)"}"#) }
        return .init(role: .assistant, content: "", toolCalls: calls)
    }
}
