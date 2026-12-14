import ChatOSAgentRuntime
@testable import ChatOSConnector
import ChatOSCore
import Foundation
import XCTest

extension LocalAgentGroupChatSchedulerTests {
    func testNewRoleKeepsEarlierRestrictionsInInboxHistory() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("wake-history-\(UUID())")
        defer { try? FileManager.default.removeItem(at: folder) }
        let service = NativeAgentGroupChatService(databaseURL: folder.appendingPathComponent("chat.db"))
        let store = try await service.store()
        let owner = "alice"
        let oldRole = "不得发布到旧环境"
        let oldReply = "我现在禁止部署。"
        let newRole = "按用户本轮委托处理。"
        let agent = try await store.createAgent(
            ownerUserID: owner, draft: .init(name: "林序", rolePrompt: oldRole, modelConfigID: "local-model")
        )
        let room = try await store.openHumanAgentDirect(ownerUserID: owner, agentID: agent.id)
        let project = ProjectAgentMessageProject(id: "selected", name: "Selected")
        let otherProject = ProjectAgentMessageProject(id: "other", name: "Other")
        let earlier = try await store.postMessage(ownerUserID: owner, roomID: room.id, draft: .init(
            senderKind: .agent, senderID: agent.id, content: oldReply, selectedProjects: [project]
        ))
        _ = try await store.postMessage(ownerUserID: owner, roomID: room.id, draft: .init(
            senderKind: .agent, senderID: agent.id, content: "另一项目的记录", selectedProjects: [otherProject]
        ))
        let updatedAgent = try await store.updateAgentProfile(
            ownerUserID: owner, agentID: agent.id,
            draft: .init(name: agent.draft.name, rolePrompt: newRole, modelConfigID: agent.draft.modelConfigID)
        )
        let post = try await store.postMessage(ownerUserID: owner, roomID: room.id, draft: .init(
            senderKind: .human, senderID: owner, content: "我调整好了", replyToMessageID: earlier.message.id,
            selectedProjects: [project]
        ))
        let suite = "wake-history-\(UUID())"
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
        let scheduler = LocalAgentGroupChatScheduler(
            service: service, services: WakeHistoryTestServices(), settings: .init(suiteName: suite),
            progressiveCommunication: true
        )

        let deliveries = try await scheduler.drainConversation(ownerUserID: owner, roomID: room.id, maximumRuns: 1)
        XCTAssertEqual(deliveries.first?.outcome, .completed, deliveries.first?.detail ?? "")
        let delivery = try XCTUnwrap(post.deliveries.first)
        let savedRun = try await store.run(ownerUserID: owner, deliveryID: delivery.id)
        let run = try XCTUnwrap(savedRun)
        XCTAssertEqual(run.profileUpdatedAtUnixMs, updatedAgent.updatedAtUnixMs)
        let systemMessages = run.checkpoint.messages.filter { $0.role == .system }.map(\.content)
        XCTAssertTrue(systemMessages.contains { $0.contains(newRole) })
        XCTAssertFalse(systemMessages.contains { $0.contains(oldRole) || $0.contains(oldReply) })

        let first = try XCTUnwrap(run.checkpoint.receipts["first-inbox"])
        let replay = try XCTUnwrap(run.checkpoint.receipts["second-inbox"])
        XCTAssertTrue(run.checkpoint.messages.contains { $0.role == .tool && $0.content.contains(oldReply) })
        let decoder = JSONDecoder()
        let firstInbox = try decoder.decode(LocalAgentChatToolProvider.InboxResponse.self, from: Data(first.content.utf8))
        let secondInbox = try decoder.decode(LocalAgentChatToolProvider.InboxResponse.self, from: Data(replay.content.utf8))
        XCTAssertEqual(firstInbox.conversations.flatMap(\.messages).map(\.content), ["我调整好了"])
        XCTAssertTrue(secondInbox.conversations.isEmpty)
        XCTAssertEqual(firstInbox.wakeContext?.trigger.content, "我调整好了")
        XCTAssertEqual(secondInbox.wakeContext?.trigger.messageReference, firstInbox.wakeContext?.trigger.messageReference)
        let quote = try XCTUnwrap(secondInbox.wakeContext?.quotedMessage)
        XCTAssertEqual(quote.content, oldReply)
        XCTAssertEqual(quote.sender, agent.draft.name)
        XCTAssertEqual(quote.createdAtUnixMs, earlier.message.createdAtUnixMs)
        XCTAssertEqual(quote.historyProjectNames, [project.name])
        XCTAssertEqual(secondInbox.wakeContext?.recentHistory.count, 0)
        XCTAssertFalse(replay.content.contains("另一项目的记录"))
    }

    func testResumePreservesSyncedRouterWhenCurrentCatalogHasChanged() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("frozen-router-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let service = NativeAgentGroupChatService(databaseURL: folder.appendingPathComponent("chat.db"))
        let store = try await service.store()
        let agent = try await store.createAgent(
            ownerUserID: "alice", draft: .init(name: "router-test", rolePrompt: "Keep history", modelConfigID: "local-model")
        )
        let room = try await store.openHumanAgentDirect(ownerUserID: "alice", agentID: agent.id)
        let post = try await store.postMessage(
            ownerUserID: "alice", roomID: room.id,
            draft: .init(senderKind: .human, senderID: "alice", content: "continue"), limits: .init()
        )
        let claimed = try await store.claimNextDelivery(ownerUserID: "alice", agentID: agent.id, nowUnixMs: post.message.createdAtUnixMs + 1)
        let delivery = try XCTUnwrap(claimed)
        let runID = UUID()
        let context = try LocalAgentChatRunContext(
            ownerUserID: "alice", projectID: room.projectID, roomID: room.id, agentID: agent.id,
            deliveryID: delivery.id, triggerMessageID: post.message.id, rootMessageID: post.message.rootMessageID,
            runID: runID.uuidString.lowercased(), hopCount: delivery.hopCount
        )
        var checkpoint = AgentRunCheckpoint(scope: LocalAgentGroupChatRun.runtimeScope(for: context), messages: [
            .init(role: .system, content: "system"), .init(role: .user, content: "读取全部未读并完成通讯周期"),
        ])
        checkpoint.id = runID
        let scope = try AgentMemoryScope(
            tenantID: "alice", agentID: agent.id, projectID: nil, runID: runID, runtimeScope: checkpoint.scope
        )
        let services = SchedulerTestServices()
        let memory = try await services.makeAgentMemory(scope: scope)
        let provider = AgentMemoryContextProvider(scope: scope, service: memory)
        checkpoint = try provider.bind(checkpoint)
        checkpoint.messages.append(.init(
            role: .system, content: "<!-- chatos-product-skill-router -->\nFrozen earlier catalog"
        ))
        checkpoint = try await provider.prepare(
            checkpoint: checkpoint, tools: [],
            modelCapability: XCTUnwrap(SchedulerTestModel().memoryCapabilitySnapshot),
            deadline: Date().addingTimeInterval(30), synchronizeOnly: true, record: { _, _ in }
        ).checkpoint
        checkpoint.status = .paused
        let frozenMessages = checkpoint.messages
        let run = try LocalAgentGroupChatRun(
            id: runID, context: context, modelConfigID: "local-model", policy: .init(), checkpoint: checkpoint,
            createdAtUnixMs: post.message.createdAtUnixMs + 1, updatedAtUnixMs: post.message.createdAtUnixMs + 1
        )
        try await store.saveRun(run)
        let suite = "frozen-router-\(UUID().uuidString)"
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
        let scheduler = LocalAgentGroupChatScheduler(service: service, services: services, settings: .init(suiteName: suite))

        let result = try await scheduler.resumeDelivery(ownerUserID: "alice", projectID: room.projectID, deliveryID: delivery.id)

        XCTAssertEqual(result.outcome, .completed)
        let loaded = try await store.run(ownerUserID: "alice", deliveryID: delivery.id)
        let completed = try XCTUnwrap(loaded)
        XCTAssertEqual(Array(completed.checkpoint.messages.prefix(frozenMessages.count)), frozenMessages)
        XCTAssertEqual(completed.checkpoint.memory?.syncedMessageCount, completed.checkpoint.messages.count)
        XCTAssertFalse(completed.events.contains { $0.kind == "context_paused" })
    }
}

private struct WakeHistoryTestServices: AgentServiceProviding {
    func makeAgentModel(configID: String, policy: AgentRunPolicy) async throws -> any AgentModelClient {
        WakeHistoryTestModel()
    }

    func makeAgentMemory(scope: AgentMemoryScope) async throws -> any AgentMemoryServicing {
        SchedulerTestMemory()
    }
}

private actor WakeHistoryTestModel: MemoryCapableTestModel {
    private var remainingReads = ["first-inbox", "second-inbox"]

    func complete(messages: [AgentMessage], tools: [AgentToolDefinition], timeout: TimeInterval) async throws -> AgentMessage {
        if !remainingReads.isEmpty {
            return .init(role: .assistant, toolCalls: [
                .init(id: remainingReads.removeFirst(), name: LocalAgentChatToolProvider.inboxToolName, arguments: "{}"),
            ])
        }
        return .init(role: .assistant, toolCalls: [
            .init(id: "finish", name: LocalAgentChatToolProvider.completeManagerCycleToolName, arguments: "{}"),
        ])
    }
}
