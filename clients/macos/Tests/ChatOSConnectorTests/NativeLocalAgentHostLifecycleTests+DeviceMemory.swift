@testable import ChatOSConnector
import ChatOSCore
import ChatOSAgentRuntime
import Foundation
import XCTest

extension NativeLocalAgentHostLifecycleTests {
    func testNativeDeviceMemoryPersistsOnlyTextAndNeverUsesACloudCheckpoint() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let host = NativeLocalAgentHostLifecycle(configuration: .init(
            executableURL: try nativeHostExecutable(), databaseURL: root.appendingPathComponent("device.pgstore"),
            memorySourceID: "chatos"
        ))
        let scope = try AgentMemoryScope(tenantID: "user-1", profile: "story", projectID: "p",
                                         runID: UUID(), runtimeScope: "story")
        let memory = NativeDeviceAgentMemory(host: host, scope: scope)
        var checkpoint = AgentRunCheckpoint(scope: "story", messages: [.init(role: .user, content: "goal")])
        checkpoint.id = scope.runID
        let provider = AgentMemoryContextProvider(scope: scope, service: memory)
        let bound = try provider.bind(checkpoint)
        XCTAssertEqual(bound.memory?.deviceMemory, true)
        checkpoint.memory = AgentMemoryCheckpoint(scope: scope, pinnedMessageCount: 1)
        XCTAssertThrowsError(try provider.bind(checkpoint))
        let capability = try AgentModelCapabilitySnapshot(revision: "device", contextWindowTokens: 32768,
            outputReserveTokens: 4096, protocolOverheadEstimatorID: "responses-json-v1", tokenizerID: nil)
        let request = try AgentMemoryComposeRequest(modelCapability: capability, queryText: "test",
            currentTurnID: "next", availableMemoryTokens: 2048)
        do {
            try await host.start(ownerUserID: scope.tenantID)
            try await memory.ensureThread()
            let entries = [
                AgentMemoryEntry(id: scope.recordID(at: 0), index: 0, message: .init(role: .user, content: "goal"),
                                 createdAt: Date(), conversationTurnID: "first"),
                AgentMemoryEntry(id: scope.recordID(at: 1), index: 1, message: .init(role: .assistant, content: "answer"),
                                 createdAt: Date().addingTimeInterval(1), conversationTurnID: "first"),
                AgentMemoryEntry(id: scope.recordID(at: 2), index: 2, message: .init(role: .tool, content: "tool-output"),
                                 createdAt: Date().addingTimeInterval(2), conversationTurnID: "first"),
            ]
            try await memory.sync(entries, reconciling: false)
            try await memory.sync(entries, reconciling: true)
            try await memory.flushSummary()
            await host.stop()
            try await host.start(ownerUserID: scope.tenantID)
            let context = try await memory.compose(request)
            XCTAssertEqual(context.recentRecords.map(\.message.content), ["goal", "answer"])
            await host.stop()
        } catch {
            await host.stop()
            throw error
        }
    }

    func testDirectHistoryIsRecalledOnceAfterReplayAndRestart() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let host = NativeLocalAgentHostLifecycle(configuration: .init(
            executableURL: try nativeHostExecutable(), databaseURL: root.appendingPathComponent("device.pgstore"),
            memorySourceID: "chatos"
        ))
        let store = try PostgresAgentGroupChatStore(databaseURL: root.appendingPathComponent("history.pgstore"))
        let agent = try await store.createAgent(ownerUserID: "alice",
            draft: .init(name: "Reviewer", rolePrompt: "Review", modelConfigID: "test"))
        let room = try await store.openHumanAgentDirect(ownerUserID: "alice", agentID: agent.id)
        let selection = [ProjectAgentMessageProject(id: "p", name: "Alpha")]
        let user = try await store.postMessage(ownerUserID: "alice", roomID: room.id, draft: .init(
            senderKind: .human, senderID: "alice", content: "Check formatting", selectedProjects: selection))
        _ = try await store.postMessage(ownerUserID: "alice", roomID: room.id, draft: .init(
            senderKind: .agent, senderID: agent.id, content: "Formatting checked", replyToMessageID: user.message.id,
            rootMessageID: user.message.id, selectedProjects: selection))
        let scope = try AgentMemoryScope(tenantID: "alice", agentID: agent.id, projectID: "p",
                                         runID: UUID(), runtimeScope: "memory-review")
        let memory = NativeDeviceAgentMemory(host: host, scope: scope)
        let capability = try AgentModelCapabilitySnapshot(revision: "device", contextWindowTokens: 32768,
            outputReserveTokens: 4096, protocolOverheadEstimatorID: "responses-json-v1", tokenizerID: nil)
        let request = try AgentMemoryComposeRequest(modelCapability: capability, queryText: "test",
            currentTurnID: "next", availableMemoryTokens: 2048)
        do {
            try await host.start(ownerUserID: scope.tenantID)
            try await memory.restoreDirectHistory(store: store, room: room.id, agent: agent.id, projects: selection)
            let chat = DirectChatMemory(store: store, service: memory, scope: scope, room: room.id,
                                        agent: agent.id, projects: selection)
            try await chat.flush()
            try await memory.restoreDirectHistory(store: store, room: room.id, agent: agent.id, projects: selection)
            try await memory.flushSummary()
            await host.stop()
            try await host.start(ownerUserID: scope.tenantID)
            let context = try await memory.compose(request)
            XCTAssertEqual(context.recentRecords.map(\.message.content), ["Check formatting", "Formatting checked"])
            let op: [String: Any] = [
                "type": "device_agent_memory", "tenant_id": scope.tenantID, "source_id": scope.sourceID,
                "thread_id": scope.threadID, "subject_id": scope.subjectID,
                "project_subject_id": "project:p", "operation": ["kind": "overview"]
            ]
            let data = try await host.request(command: JSONSerialization.data(withJSONObject: op))
            let response = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
            let stats = try XCTUnwrap(response["context"] as? [String: Any])
            XCTAssertEqual(stats["pending_turns"] as? Int, 1)
            XCTAssertEqual(stats["enabled"] as? Bool, false)
            XCTAssertEqual(stats["queued"] as? Bool, true)
            await host.stop()
        } catch {
            await host.stop()
            throw error
        }
    }
}
