import ChatOSAgentRuntime
@testable import ChatOSConnector
import ChatOSCore
import Foundation
import XCTest

extension LocalAgentChatToolProviderTests {
    func testOnlyExplicitProjectManagerCanBuildCrossAgentTeamTodoGraph() async throws {
        let url = databaseURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let service = NativeAgentGroupChatService(databaseURL: url)
        let store = try await service.store()
        let manager = try await store.createAgent(
            ownerUserID: "alice",
            draft: .init(
                name: "项目经理",
                rolePrompt: "维护团队任务板。",
                modelConfigID: "model"
            )
        )
        let engineer = try await store.createAgent(
            ownerUserID: "alice",
            draft: .init(
                name: "工程师",
                rolePrompt: "完成分配的任务。",
                modelConfigID: "model"
            )
        )
        let room = try await store.createRoom(
            ownerUserID: "alice",
            projectID: "team-board-project",
            draft: .init(name: "团队任务板")
        )
        for agent in [manager, engineer] {
            _ = try await store.addMember(
                ownerUserID: "alice",
                roomID: room.id,
                agentID: agent.id,
                draft: .init(role: agent.draft.name)
            )
        }
        _ = try await store.setProjectManager(
            ownerUserID: "alice",
            roomID: room.id,
            agentID: manager.id
        )
        let incoming = try await store.postMessage(
            ownerUserID: "alice",
            roomID: room.id,
            draft: .init(
                senderKind: .human,
                senderID: "alice",
                content: "先做接口，再做客户端",
                mentionedAgentIDs: [manager.id]
            ),
            limits: .init()
        )
        let claimedValue = try await store.claimNextDelivery(
            ownerUserID: "alice",
            agentID: manager.id,
            nowUnixMs: incoming.message.createdAtUnixMs + 1
        )
        let claimed = try XCTUnwrap(claimedValue)
        let provider = try await LocalAgentRelayMCPServer(
            service: service,
            now: { incoming.message.createdAtUnixMs + 2 }
        ).connect(context: try .init(
            ownerUserID: "alice",
            projectID: room.projectID,
            roomID: room.id,
            agentID: manager.id,
            deliveryID: claimed.id,
            triggerMessageID: claimed.messageID,
            rootMessageID: claimed.rootMessageID,
            runID: "manager-team-board-run",
            hopCount: 0
        ))
        try await activateProductSkill("chatos-todo-planning", on: provider)
        let inbox = try await provider.execute(.init(
            id: "team-board-inbox",
            name: LocalAgentChatToolProvider.readAllUnreadToolName,
            arguments: "{}"
        ))
        let inboxJSON = try XCTUnwrap(
            try JSONSerialization.jsonObject(with: Data(inbox.content.utf8)) as? [String: Any]
        )
        let sourceRef = try XCTUnwrap(
            ((inboxJSON["conversations"] as? [[String: Any]])?.first?["messages"]
                as? [[String: Any]])?.first?["message_ref"] as? String
        )
        let options = try await provider.execute(.init(
            id: "team-board-options",
            name: LocalAgentChatToolProvider.todoExecutionOptionsToolName,
            arguments: "{}"
        ))
        let optionsJSON = try XCTUnwrap(
            try JSONSerialization.jsonObject(with: Data(options.content.utf8)) as? [String: Any]
        )
        let team = try XCTUnwrap((optionsJSON["teams"] as? [[String: Any]])?.first)
        let teamRef = try XCTUnwrap(team["team_ref"] as? String)
        let assignees = try XCTUnwrap(team["assignees"] as? [[String: Any]])
        let managerRef = try XCTUnwrap(
            assignees.first(where: { ($0["is_project_manager"] as? Bool) == true })?["assignee_ref"]
                as? String
        )
        let engineerRef = try XCTUnwrap(
            assignees.first(where: { ($0["is_project_manager"] as? Bool) == false })?["assignee_ref"]
                as? String
        )
        let prerequisite = try await provider.execute(.init(
            id: "create-prerequisite",
            name: LocalAgentChatToolProvider.todoAddToolName,
            arguments: try toolArguments([
                "title": "实现接口",
                "detail": "完成接口代码和验证",
                "team_ref": teamRef,
                "assignee_ref": engineerRef,
                // An already-read same-team trigger needs no second reference.
                "requires_execution": false,
                "builtin_capabilities": ["project_read", "project_write", "project_write"],
            ])
        ))
        let persistedAfterCreate = try await store.listTeamTodos(
            ownerUserID: "alice",
            teamRoomID: room.id,
            includeTerminal: true
        )
        XCTAssertFalse(
            prerequisite.isError,
            "\(prerequisite.content); persisted=\(persistedAfterCreate.map(\.title))"
        )
        let created = try XCTUnwrap(persistedAfterCreate.first)
        XCTAssertEqual(created.sourceMessageID, incoming.message.id)
        XCTAssertEqual(created.executionContract.objective, created.title)
        XCTAssertEqual(created.executionContract.scope, created.detail)
        XCTAssertEqual(created.executionContract.expectedOutputs, [created.title])
        XCTAssertTrue(created.executionPlan.requiresExecution)
        XCTAssertEqual(created.executionPlan.effectiveBuiltinCapabilities, [.projectRead, .projectWrite, .terminal])
        XCTAssertFalse(prerequisite.content.contains(engineer.id))
        XCTAssertFalse(prerequisite.content.contains(manager.id))

        let dependencyOptions = try await provider.execute(.init(
            id: "dependency-options",
            name: LocalAgentChatToolProvider.todoDependencyOptionsToolName,
            arguments: try toolArguments(["team_ref": teamRef])
        ))
        let dependencyJSON = try XCTUnwrap(
            try JSONSerialization.jsonObject(with: Data(dependencyOptions.content.utf8))
                as? [[String: Any]]
        )
        let prerequisiteRef = try XCTUnwrap(dependencyJSON.first?["todo_ref"] as? String)
        let invalidDependency = try await provider.execute(.init(
            id: "create-invalid-dependent",
            name: LocalAgentChatToolProvider.todoAddToolName,
            arguments: try toolArguments([
                "title": "伪造依赖",
                "team_ref": teamRef,
                "assignee_ref": managerRef,
                "depends_on_todo_refs": ["todo_forged"],
                "source_message_refs": [sourceRef],
                "requires_execution": true,
                "builtin_capabilities": [],
            ])
        ))
        XCTAssertTrue(invalidDependency.isError)
        XCTAssertTrue(invalidDependency.content.contains(#""code":"invalid_dependency_todo_ref""#))
        XCTAssertFalse(invalidDependency.content.contains(engineer.id))
        let dependent = try await provider.execute(.init(
            id: "create-dependent",
            name: LocalAgentChatToolProvider.todoAddToolName,
            arguments: try toolArguments([
                "title": "实现客户端",
                "objective": "基于接口完成客户端功能",
                "scope": "完成客户端实现和验证",
                "expected_outputs": ["客户端实现"],
                "team_ref": teamRef,
                "assignee_ref": managerRef,
                "depends_on_todo_refs": [prerequisiteRef, prerequisiteRef],
                "source_message_refs": [sourceRef, sourceRef],
                "requires_execution": true,
                "builtin_capabilities": ["project_read", "project_write"],
            ])
        ))
        XCTAssertFalse(dependent.isError)
        let todos = try await store.listTeamTodos(
            ownerUserID: "alice",
            teamRoomID: room.id,
            includeTerminal: false
        )
        XCTAssertEqual(todos.count, 2)
        XCTAssertEqual(todos.first(where: { $0.title == "实现接口" })?.agentID, engineer.id)
        let dependentTodo = try XCTUnwrap(todos.first(where: { $0.title == "实现客户端" }))
        XCTAssertEqual(dependentTodo.agentID, manager.id)
        let dependencies = try await store.listAgentTodoDependencies(
            ownerUserID: "alice",
            agentID: manager.id,
            todoID: dependentTodo.id
        )
        XCTAssertEqual(dependencies.first?.prerequisiteAgentID, engineer.id)

        let workerMessage = try await store.postMessage(
            ownerUserID: "alice",
            roomID: room.id,
            draft: .init(
                senderKind: .human,
                senderID: "alice",
                content: "检查任务板",
                mentionedAgentIDs: [engineer.id]
            ),
            limits: .init()
        )
        let workerClaimValue = try await store.claimNextDelivery(
            ownerUserID: "alice",
            agentID: engineer.id,
            lane: .manager,
            nowUnixMs: workerMessage.message.createdAtUnixMs + 1
        )
        let workerClaim = try XCTUnwrap(workerClaimValue)
        let workerWakeRoomValue = try await store.room(
            ownerUserID: "alice",
            roomID: workerClaim.roomID
        )
        let workerWakeRoom = try XCTUnwrap(workerWakeRoomValue)
        let workerProvider = try await LocalAgentRelayMCPServer(service: service).connect(
            context: try .init(
                ownerUserID: "alice",
                projectID: workerWakeRoom.projectID,
                roomID: workerWakeRoom.id,
                agentID: engineer.id,
                deliveryID: workerClaim.id,
                triggerMessageID: workerClaim.messageID,
                rootMessageID: workerClaim.rootMessageID,
                runID: "worker-team-board-run",
                hopCount: 0
            )
        )
        let workerTools = Set(try await workerProvider.definitions().map(\.name))
        try await activateProductSkill("chatos-todo-planning", on: workerProvider)
        try await activateProductSkill("chatos-project-dashboard", on: workerProvider)
        XCTAssertTrue(workerTools.contains(LocalAgentChatToolProvider.todoListToolName))
        XCTAssertTrue(workerTools.contains(LocalAgentChatToolProvider.projectDashboardGetToolName))
        XCTAssertFalse(workerTools.contains(LocalAgentChatToolProvider.projectDashboardUpdateToolName))
        XCTAssertFalse(workerTools.contains(LocalAgentChatToolProvider.todoAddToolName))
        XCTAssertFalse(workerTools.contains(LocalAgentChatToolProvider.todoUpdateToolName))
        XCTAssertFalse(workerTools.contains(LocalAgentChatToolProvider.todoReorderToolName))
        XCTAssertFalse(workerTools.contains(
            LocalAgentChatToolProvider.proposeExistingMemberToolName
        ))
        let workerInbox = try await workerProvider.execute(.init(
            id: "worker-read-inbox",
            name: LocalAgentChatToolProvider.readAllUnreadToolName,
            arguments: "{}"
        ))
        let workerInboxJSON = try XCTUnwrap(
            try JSONSerialization.jsonObject(with: Data(workerInbox.content.utf8))
                as? [String: Any]
        )
        let workerConversation = try XCTUnwrap(
            (workerInboxJSON["conversations"] as? [[String: Any]])?.first
        )
        XCTAssertNil(workerConversation["conversation_ref"])
        let workerWorkspace = try await workerProvider.execute(.init(
            id: "worker-workspace",
            name: LocalAgentChatToolProvider.workspaceSnapshotToolName,
            arguments: "{}"
        ))
        let workerWorkspaceJSON = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(workerWorkspace.content.utf8))
                as? [String: Any]
        )
        let workerTeam = try XCTUnwrap(
            (workerWorkspaceJSON["teams"] as? [[String: Any]])?.first(where: {
                ($0["name"] as? String) == room.draft.name
            })
        )
        let workerTeamRef = try XCTUnwrap(workerTeam["team_ref"] as? String)
        let workerManagerRef = try XCTUnwrap(
            (workerTeam["members"] as? [[String: Any]])?.first(where: {
                ($0["is_project_manager"] as? Bool) == true
            })?["agent_ref"] as? String
        )
        let activeWorkerDelivery = try await store.delivery(
            ownerUserID: "alice",
            deliveryID: workerClaim.id
        )
        XCTAssertEqual(activeWorkerDelivery?.status, .running)
        XCTAssertEqual(activeWorkerDelivery?.roomID, workerWakeRoom.id)
        XCTAssertEqual(activeWorkerDelivery?.targetAgentID, engineer.id)
        XCTAssertEqual(activeWorkerDelivery?.messageID, workerClaim.messageID)
        XCTAssertEqual(activeWorkerDelivery?.rootMessageID, workerClaim.rootMessageID)
        let requestedManagement = try await workerProvider.execute(.init(
            id: "worker-request-management",
            name: LocalAgentChatToolProvider.sendMessageToolName,
            arguments: try toolArguments([
                "team_ref": workerTeamRef,
                "content": "发现新增工作，请项目经理任务化。",
                "mention_agent_refs": [workerManagerRef],
            ])
        ))
        XCTAssertFalse(requestedManagement.isError, requestedManagement.content)
        XCTAssertFalse(requestedManagement.content.contains(manager.id))
    }
}
