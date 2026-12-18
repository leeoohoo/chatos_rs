import ChatOSAgentRuntime
@testable import ChatOSConnector
import ChatOSCore
import Foundation
import XCTest

extension LocalAgentChatToolProviderTests {
    func testOrdinaryAssigneeCanPersistProgressAndCompleteItsOwnTodo() async throws {
        let url = databaseURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let service = NativeAgentGroupChatService(databaseURL: url)
        let store = try await service.store()
        let agent = try await store.createAgent(
            ownerUserID: "alice",
            draft: .init(name: "执行者", rolePrompt: "执行 Todo。", modelConfigID: "model")
        )
        XCTAssertNotEqual(agent.draft.professionKey, "project_manager")
        let room = try await store.createRoom(
            ownerUserID: "alice",
            projectID: "todo-status-project",
            draft: .init(name: "状态项目")
        )
        _ = try await store.addMember(
            ownerUserID: "alice",
            roomID: room.id,
            agentID: agent.id,
            draft: .init(role: "执行者")
        )
        let source = try await store.postMessage(
            ownerUserID: "alice",
            roomID: room.id,
            draft: .init(senderKind: .human, senderID: "alice", content: "完成这项工作"),
            limits: .init()
        ).message
        let todo = try await store.createAgentTodo(
            ownerUserID: "alice",
            agentID: agent.id,
            requestKey: "todo-status-test",
            draft: .init(
                title: "执行测试任务",
                teamRoomID: room.id,
                sourceRoomID: room.id,
                sourceMessageID: source.id,
                executionPlan: .init(
                    builtinCapabilities: [.projectWrite]
                )
            ),
            nowUnixMs: source.createdAtUnixMs + 1
        )
        let direct = try await store.openHumanAgentDirect(
            ownerUserID: "alice",
            agentID: agent.id
        )
        _ = try await store.postMessage(
            ownerUserID: "alice",
            roomID: direct.id,
            draft: .init(senderKind: .human, senderID: "alice", content: "并行处理通讯消息"),
            limits: .init()
        )
        _ = try await store.enqueuePendingAgentTodos(
            ownerUserID: "alice",
            nowUnixMs: source.createdAtUnixMs + 2
        )
        let firstClaimValue = try await store.claimNextDelivery(
            ownerUserID: "alice",
            agentID: agent.id,
            nowUnixMs: source.createdAtUnixMs + 3
        )
        let firstClaim = try XCTUnwrap(firstClaimValue)
        let secondClaimValue = try await store.claimNextDelivery(
            ownerUserID: "alice",
            agentID: agent.id,
            nowUnixMs: source.createdAtUnixMs + 3
        )
        let secondClaim = try XCTUnwrap(secondClaimValue)
        XCTAssertEqual(Set([firstClaim.lane, secondClaim.lane]), Set([.manager, .executor]))
        let executorDelivery = try XCTUnwrap(
            [firstClaim, secondClaim].first(where: { $0.lane == .executor })
        )
        let concurrentManagerDelivery = try XCTUnwrap(
            [firstClaim, secondClaim].first(where: { $0.lane == .manager })
        )
        XCTAssertEqual(executorDelivery.lane, .executor)
        let executor = try await LocalAgentRelayMCPServer(
            service: service,
            now: { source.createdAtUnixMs + 4 }
        ).connect(context: try .init(
            ownerUserID: "alice",
            projectID: room.projectID,
            roomID: room.id,
            agentID: agent.id,
            deliveryID: executorDelivery.id,
            triggerMessageID: executorDelivery.messageID,
            rootMessageID: executorDelivery.rootMessageID,
            runID: "executor-run",
            hopCount: 0,
            lane: .executor
        ))
        let executorDefinitions = try await executor.definitions()
        XCTAssertEqual(Set(executorDefinitions.map(\.name)), Set([
            "todo_get_context", "todo_progress_append", "todo_acceptance_update",
            "todo_complete", "todo_block",
            "team_asset_list", "team_asset_get",
            "agent_skill_activate", "agent_skill_read_resource",
        ]))
        let capabilityProvider = StaticAgentToolProvider(
            toolDefinitions: NativeAgentCapabilityBrokerToolCatalog.definitions(
                skillToolNames: .agentGroupChat
            )
        )
        let productionRegistry = try await AgentToolProviderRegistry(
            providers: [executor, capabilityProvider]
        )
        XCTAssertEqual(
            productionRegistry.definitions.count,
            executorDefinitions.count + 5
        )
        XCTAssertTrue(productionRegistry.definitions.contains {
            $0.name == "capability_skill_activate"
        })
        XCTAssertTrue(productionRegistry.definitions.contains {
            $0.name == "agent_skill_activate"
        })
        _ = try await store.appendAgentTodoProgress(
            ownerUserID: "alice",
            agentID: agent.id,
            todoID: todo.id,
            kind: .progress,
            runID: nil,
            stage: "human_resolution",
            detail: "Human 处理阻塞：已补充测试账号。",
            assetUpdateSuggestions: [],
            nowUnixMs: source.createdAtUnixMs + 4
        )
        let executionContext = try await executor.execute(.init(
            id: "context-with-human-resolution",
            name: LocalAgentChatToolProvider.todoGetContextToolName,
            arguments: "{}"
        ))
        let executionContextJSON = try XCTUnwrap(
            try JSONSerialization.jsonObject(with: Data(executionContext.content.utf8))
                as? [String: Any]
        )
        let contextProgress = try XCTUnwrap(
            executionContextJSON["progress"] as? [[String: Any]]
        )
        XCTAssertEqual(contextProgress.last?["stage"] as? String, "human_resolution")
        XCTAssertEqual(
            contextProgress.last?["detail"] as? String,
            "Human 处理阻塞：已补充测试账号。"
        )
        _ = try await executor.execute(.init(
            id: "progress",
            name: LocalAgentChatToolProvider.todoProgressAppendToolName,
            arguments: try toolArguments([
                "stage": "verification",
                "detail": "已完成验证。",
            ])
        ))
        let rejectedBeforeAcceptance = try await executor.execute(.init(
            id: "complete-before-acceptance",
            name: LocalAgentChatToolProvider.todoCompleteToolName,
            arguments: try toolArguments(["summary": "不能用总结代替验收。"])
        ))
        XCTAssertTrue(rejectedBeforeAcceptance.isError)
        XCTAssertTrue(rejectedBeforeAcceptance.content.contains("acceptance_checks_incomplete"))
        let accepted = try await executor.execute(.init(
            id: "accept-default-criterion",
            name: LocalAgentChatToolProvider.todoAcceptanceUpdateToolName,
            arguments: try toolArguments([
                "criterion_index": 1,
                "status": "passed",
                "evidence": "已执行验证并读取结果。",
                "requires_human": false,
            ])
        ))
        XCTAssertFalse(accepted.isError, accepted.content)
        let missingCommit = try await executor.execute(.init(
            id: "complete-without-write-evidence",
            name: LocalAgentChatToolProvider.todoCompleteToolName,
            arguments: try toolArguments(["summary": "任务已经完成并通过验证。"])
        ))
        XCTAssertTrue(missingCommit.isError)
        XCTAssertTrue(
            missingCommit.content.contains("project_write_commit_evidence_missing"),
            missingCommit.content
        )
        _ = try await store.appendAgentTodoProgress(
            ownerUserID: "alice",
            agentID: agent.id,
            todoID: todo.id,
            kind: .progress,
            runID: "executor-run",
            stage: "builtin.edit_committed",
            detail: "已提交事务编辑：Sources/Feature.swift",
            assetUpdateSuggestions: [],
            nowUnixMs: source.createdAtUnixMs + 5
        )
        let missingReadback = try await executor.execute(.init(
            id: "complete-without-readback-evidence",
            name: LocalAgentChatToolProvider.todoCompleteToolName,
            arguments: try toolArguments(["summary": "任务已经完成并通过验证。"])
        ))
        XCTAssertTrue(missingReadback.isError)
        XCTAssertTrue(
            missingReadback.content.contains("project_write_readback_evidence_missing"),
            missingReadback.content
        )
        _ = try await store.appendAgentTodoProgress(
            ownerUserID: "alice",
            agentID: agent.id,
            todoID: todo.id,
            kind: .progress,
            runID: "executor-run",
            stage: "builtin.file_read",
            detail: "已读取 Sources/Feature.swift 并核验哈希。",
            assetUpdateSuggestions: [],
            nowUnixMs: source.createdAtUnixMs + 6
        )
        let completed = try await executor.execute(.init(
            id: "complete-with-write-evidence",
            name: LocalAgentChatToolProvider.todoCompleteToolName,
            arguments: try toolArguments(["summary": "任务已经完成并通过验证。"])
        ))
        XCTAssertFalse(completed.isError, completed.content)
        _ = try await store.failDelivery(
            ownerUserID: "alice",
            deliveryID: concurrentManagerDelivery.id,
            error: "测试释放通讯 lane",
            nowUnixMs: source.createdAtUnixMs + 5
        )
        let completedTodo = try await store.agentTodo(
            ownerUserID: "alice",
            agentID: agent.id,
            todoID: todo.id
        )
        XCTAssertEqual(completedTodo?.status, .completed)
        let managerDeliveryValue = try await store.claimNextDelivery(
            ownerUserID: "alice",
            agentID: agent.id,
            nowUnixMs: source.createdAtUnixMs + 6
        )
        let managerDelivery = try XCTUnwrap(managerDeliveryValue)
        XCTAssertEqual(managerDelivery.triggerKind, .todoStatus)
        XCTAssertEqual(managerDelivery.lane, .manager)
        let managerRoomValue = try await store.room(
            ownerUserID: "alice",
            roomID: managerDelivery.roomID
        )
        let managerRoom = try XCTUnwrap(managerRoomValue)
        let manager = try await LocalAgentRelayMCPServer(
            service: service,
            now: { source.createdAtUnixMs + 7 }
        ).connect(context: try .init(
            ownerUserID: "alice",
            projectID: managerRoom.projectID,
            roomID: managerRoom.id,
            agentID: agent.id,
            deliveryID: managerDelivery.id,
            triggerMessageID: managerDelivery.messageID,
            rootMessageID: managerDelivery.rootMessageID,
            runID: "manager-run",
            hopCount: 0,
            lane: .manager
        ))
        let managerDefinitions = Set(try await manager.definitions().map(\.name))
        try await activateProductSkill("chatos-todo-planning", on: manager)
        XCTAssertTrue(managerDefinitions.contains("agent_cycle_complete"))
        XCTAssertTrue(managerDefinitions.contains("todo_read_progress"))
        XCTAssertFalse(managerDefinitions.contains("todo_progress_append"))
        let listed = try await manager.execute(.init(
            id: "list-terminal",
            name: LocalAgentChatToolProvider.todoListToolName,
            arguments: try toolArguments(["include_terminal": true])
        ))
        let listedJSON = try XCTUnwrap(
            try JSONSerialization.jsonObject(with: Data(listed.content.utf8)) as? [[String: Any]]
        )
        let todoReference = try XCTUnwrap(listedJSON.first?["todo_ref"] as? String)
        let progress = try await manager.execute(.init(
            id: "read-progress",
            name: LocalAgentChatToolProvider.todoReadProgressToolName,
            arguments: try toolArguments(["todo_ref": todoReference])
        ))
        XCTAssertTrue(progress.content.contains("已完成验证"))
        XCTAssertTrue(progress.content.contains("任务已经完成"))
        _ = try await manager.execute(.init(
            id: "manager-read-all-before-complete",
            name: LocalAgentChatToolProvider.readAllUnreadToolName,
            arguments: "{}"
        ))
        let cycleCompletion = try await manager.execute(.init(
            id: "cycle-complete",
            name: LocalAgentChatToolProvider.completeManagerCycleToolName,
            arguments: "{}"
        ))
        XCTAssertFalse(cycleCompletion.isError, cycleCompletion.content)
        let completedManagerDelivery = try await store.delivery(
            ownerUserID: "alice",
            deliveryID: managerDelivery.id
        )
        XCTAssertEqual(completedManagerDelivery?.status, .completed)
        let directTranscript = try await store.listMessages(
            ownerUserID: "alice",
            roomID: managerRoom.id,
            limit: 20
        )
        XCTAssertEqual(directTranscript.map(\.content), ["并行处理通讯消息"])
    }
}
