import ChatOSAgentRuntime
@testable import ChatOSConnector
import ChatOSCore
import Foundation
import XCTest

extension LocalAgentChatToolProviderTests {
    func testHeartbeatCanCompleteQuietlyWithoutWritingTranscriptMessage() async throws {
        let url = databaseURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let service = NativeAgentGroupChatService(databaseURL: url)
        let store = try await service.store()
        let agent = try await store.createAgent(
            ownerUserID: "alice",
            draft: .init(
                name: "巡检员",
                rolePrompt: "检查进展。",
                modelConfigID: "model",
                heartbeatEnabled: true,
                heartbeatIntervalSeconds: 60
            )
        )
        let room = try await store.createRoom(
            ownerUserID: "alice",
            projectID: "heartbeat-project",
            draft: .init(name: "巡检群")
        )
        _ = try await store.addMember(
            ownerUserID: "alice",
            roomID: room.id,
            agentID: agent.id,
            draft: .init(role: "巡检员")
        )
        let dueAt = try XCTUnwrap(agent.nextHeartbeatAtUnixMs)
        let queued = try await store.enqueueDueAgentHeartbeats(
            ownerUserID: "alice",
            nowUnixMs: dueAt
        )
        let pending = try XCTUnwrap(queued.first)
        let claimedValue = try await store.claimNextDelivery(
            ownerUserID: "alice",
            agentID: agent.id,
            nowUnixMs: dueAt + 1
        )
        let claimed = try XCTUnwrap(claimedValue)
        let loadedHeartbeatRoom = try await store.room(
            ownerUserID: "alice",
            roomID: claimed.roomID
        )
        let heartbeatRoom = try XCTUnwrap(loadedHeartbeatRoom)
        let context = try LocalAgentChatRunContext(
            ownerUserID: "alice",
            projectID: heartbeatRoom.projectID,
            roomID: heartbeatRoom.id,
            agentID: agent.id,
            deliveryID: claimed.id,
            triggerMessageID: claimed.messageID,
            rootMessageID: claimed.rootMessageID,
            runID: "heartbeat-run",
            hopCount: 0
        )
        let provider = try await LocalAgentRelayMCPServer(
            service: service,
            now: { dueAt + 2 }
        ).connect(context: context)

        let definitions = try await provider.definitions()
        XCTAssertTrue(definitions.contains {
            $0.name == LocalAgentChatToolProvider.completeHeartbeatToolName
        })
        _ = try await provider.execute(
            .init(
                id: "quiet-complete",
                name: LocalAgentChatToolProvider.completeHeartbeatToolName,
                arguments: "{}"
            )
        )
        let completed = try await store.delivery(ownerUserID: "alice", deliveryID: pending.id)
        XCTAssertEqual(completed?.status, .completed)
        XCTAssertNil(completed?.responseMessageID)
        let transcript = try await store.listMessages(
            ownerUserID: "alice",
            roomID: heartbeatRoom.id,
            limit: 20
        )
        XCTAssertTrue(transcript.isEmpty)
    }

    func testGlobalUnreadMarksReadAndOnlyActionableMessagesBecomeTodos() async throws {
        let url = databaseURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let service = NativeAgentGroupChatService(databaseURL: url)
        let store = try await service.store()
        let agent = try await store.createAgent(
            ownerUserID: "alice",
            draft: .init(
                name: "项目经理",
                rolePrompt: "管理任务。",
                modelConfigID: "model",
                professionKey: "project_manager"
            )
        )
        let first = try await store.createRoom(
            ownerUserID: "alice",
            projectID: "one",
            draft: .init(name: "项目一")
        )
        let second = try await store.createRoom(
            ownerUserID: "alice",
            projectID: "two",
            draft: .init(name: "项目二")
        )
        for room in [first, second] {
            _ = try await store.addMember(
                ownerUserID: "alice",
                roomID: room.id,
                agentID: agent.id,
                draft: .init(role: "成员")
            )
            _ = try await store.setProjectManager(
                ownerUserID: "alice",
                roomID: room.id,
                agentID: agent.id
            )
        }
        let informational = try await store.postMessage(
            ownerUserID: "alice",
            roomID: first.id,
            draft: .init(senderKind: .human, senderID: "alice", content: "今天放假通知"),
            limits: .init()
        )
        let actionable = try await store.postMessage(
            ownerUserID: "alice",
            roomID: second.id,
            draft: .init(senderKind: .human, senderID: "alice", content: "请修复登录错误"),
            limits: .init()
        )
        let direct = try await store.openHumanAgentDirect(ownerUserID: "alice", agentID: agent.id)
        let anchor = try await store.postMessage(
            ownerUserID: "alice",
            roomID: direct.id,
            draft: .init(senderKind: .human, senderID: "alice", content: "检查收件箱"),
            limits: .init()
        )
        let claimedValue = try await store.claimNextDelivery(
            ownerUserID: "alice",
            roomID: direct.id,
            agentID: agent.id,
            nowUnixMs: anchor.message.createdAtUnixMs + 1
        )
        let claimed = try XCTUnwrap(claimedValue)
        let relayMCP = LocalAgentRelayMCPServer(
            service: service,
            now: { anchor.message.createdAtUnixMs + 2 }
        )
        let context = try LocalAgentChatRunContext(
            ownerUserID: "alice",
            projectID: direct.projectID,
            roomID: direct.id,
            agentID: agent.id,
            deliveryID: claimed.id,
            triggerMessageID: claimed.messageID,
            rootMessageID: claimed.rootMessageID,
            runID: "inbox-run",
            hopCount: 0
        )
        let pluginOptions: [LocalAgentTodoPluginOption] = [
            .init(
                pluginID: "internal-plugin-secret",
                componentKey: "test-mcp",
                displayName: "本地测试插件",
                description: "只暴露安全目录信息"
            ),
        ]
        let provider = try await relayMCP.connect(
            context: context,
            todoPluginOptions: pluginOptions
        )
        try await activateProductSkill("chatos-todo-planning", on: provider)

        let inbox = try await provider.execute(.init(
            id: "read-all",
            name: LocalAgentChatToolProvider.readAllUnreadToolName,
            arguments: try toolArguments(["limit": 20])
        ))
        XCTAssertTrue(inbox.content.contains("今天放假通知"))
        XCTAssertTrue(inbox.content.contains("请修复登录错误"))
        XCTAssertTrue(inbox.content.contains(#""marked_read":false"#))
        XCTAssertFalse(inbox.content.contains(first.id))
        XCTAssertFalse(inbox.content.contains(second.id))
        XCTAssertFalse(inbox.content.contains(informational.message.id))
        XCTAssertFalse(inbox.content.contains(actionable.message.id))
        let firstUnread = try await store.listUnreadMessages(
            ownerUserID: "alice", roomID: first.id, agentID: agent.id, limit: 20
        )
        let secondUnread = try await store.listUnreadMessages(
            ownerUserID: "alice", roomID: second.id, agentID: agent.id, limit: 20
        )
        XCTAssertFalse(firstUnread.messages.isEmpty)
        XCTAssertFalse(secondUnread.messages.isEmpty)

        let json = try XCTUnwrap(
            try JSONSerialization.jsonObject(with: Data(inbox.content.utf8)) as? [String: Any]
        )
        let conversations = try XCTUnwrap(json["conversations"] as? [[String: Any]])
        let actionableConversation = try XCTUnwrap(conversations.first(where: { conversation in
            (conversation["messages"] as? [[String: Any]])?.contains(where: {
                ($0["content"] as? String) == "请修复登录错误"
            }) == true
        }))
        let actionableMessage = try XCTUnwrap(
            (actionableConversation["messages"] as? [[String: Any]])?.first(where: {
                ($0["content"] as? String) == "请修复登录错误"
            })
        )
        let actionableMessageRef = try XCTUnwrap(actionableMessage["message_ref"] as? String)
        XCTAssertNil(actionableConversation["conversation_ref"])
        let informationalConversation = try XCTUnwrap(conversations.first(where: { conversation in
            (conversation["messages"] as? [[String: Any]])?.contains(where: {
                ($0["content"] as? String) == "今天放假通知"
            }) == true
        }))
        let informationalMessage = try XCTUnwrap(
            (informationalConversation["messages"] as? [[String: Any]])?.first(where: {
                ($0["content"] as? String) == "今天放假通知"
            })
        )
        let informationalMessageRef = try XCTUnwrap(
            informationalMessage["message_ref"] as? String
        )
        let inboxDocument = try await provider.execute(.init(
            id: "create-inbox-document",
            name: LocalAgentChatToolProvider.createDocumentToolName,
            arguments: try toolArguments([
                "name": "inbox-response.md",
                "title": "收件箱回复",
                "markdown": "# 收件箱回复\n\n问题处理步骤。",
            ])
        ))
        let inboxDocumentJSON = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(inboxDocument.content.utf8)) as? [String: Any]
        )
        let inboxDocumentReference = try XCTUnwrap(
            inboxDocumentJSON["document_ref"] as? String
        )
        let inboxDocumentName = try XCTUnwrap(inboxDocumentJSON["name"] as? String)
        let replyArguments = try toolArguments([
            "reply_to_message_ref": actionableMessageRef,
            "content": "收到，我会处理。",
            "document_refs": [inboxDocumentReference],
        ])
        let reply = try await provider.execute(.init(
            id: "reply-from-inbox",
            name: LocalAgentChatToolProvider.sendMessageToolName,
            arguments: replyArguments
        ))
        XCTAssertFalse(reply.isError, reply.content)
        XCTAssertFalse(reply.content.contains(second.id))
        let repliedMessages = try await store.pageRecentMessages(
            ownerUserID: "alice",
            roomID: second.id,
            beforeMessageID: nil,
            limit: 20
        ).messages
        XCTAssertEqual(repliedMessages.last?.content, "收到，我会处理。")
        XCTAssertEqual(repliedMessages.last?.attachmentItems.map(\.name), [inboxDocumentName])
        let options = try await provider.execute(.init(
            id: "todo-options",
            name: LocalAgentChatToolProvider.todoExecutionOptionsToolName,
            arguments: "{}"
        ))
        let optionsJSON = try XCTUnwrap(
            try JSONSerialization.jsonObject(with: Data(options.content.utf8)) as? [String: Any]
        )
        XCTAssertFalse(options.content.contains("internal-plugin-secret"))
        XCTAssertEqual(
            Set(try XCTUnwrap(optionsJSON["builtin_capabilities"] as? [String])),
            Set(LocalAgentTodoBuiltinCapability.allCases.map(\.rawValue))
        )
        XCTAssertTrue(options.content.contains("requirement_survey_read"))
        XCTAssertTrue(options.content.contains("requirement_survey_write"))
        let teamRef = try XCTUnwrap(
            (optionsJSON["teams"] as? [[String: Any]])?.first(where: {
                ($0["name"] as? String) == second.draft.name
            })?["team_ref"] as? String
        )
        let pluginRef = try XCTUnwrap(
            (optionsJSON["plugins"] as? [[String: Any]])?.first?["plugin_ref"] as? String
        )
        let assigneeRef = try XCTUnwrap(
            ((optionsJSON["teams"] as? [[String: Any]])?.first(where: {
                ($0["name"] as? String) == second.draft.name
            })?["assignees"] as? [[String: Any]])?.first?["assignee_ref"] as? String
        )
        // A restored runtime creates a fresh tool provider before cycle completion. Unread
        // messages remain replayable, and every opaque authority from the same Run still resolves.
        let resumedProvider = try await relayMCP.connect(
            context: context,
            todoPluginOptions: pluginOptions
        )
        try await activateProductSkill("chatos-todo-planning", on: resumedProvider)
        let emptyAfterResume = try await resumedProvider.execute(.init(
            id: "read-all-after-resume",
            name: LocalAgentChatToolProvider.readAllUnreadToolName,
            arguments: "{}"
        ))
        XCTAssertTrue(emptyAfterResume.content.contains("今天放假通知"))
        XCTAssertFalse(
            emptyAfterResume.content.contains("请修复登录错误"),
            "回复该消息时已经由通讯动作确认；未处理消息仍须安全重读"
        )

        let foreignRunProvider = try await relayMCP.connect(
            context: try .init(
                ownerUserID: context.ownerUserID,
                projectID: context.projectID,
                roomID: context.roomID,
                agentID: context.agentID,
                deliveryID: context.deliveryID,
                triggerMessageID: context.triggerMessageID,
                rootMessageID: context.rootMessageID,
                runID: "different-inbox-run",
                hopCount: context.hopCount
            ),
            todoPluginOptions: pluginOptions
        )
        try await activateProductSkill("chatos-todo-planning", on: foreignRunProvider)
        let crossRunReference = try await foreignRunProvider.execute(.init(
            id: "todo-cross-run-reference",
            name: LocalAgentChatToolProvider.todoAddToolName,
            arguments: try toolArguments([
                "title": "跨 Run 引用",
                "team_ref": teamRef,
                "source_message_refs": [actionableMessageRef],
                "requires_execution": true,
                "builtin_capabilities": [],
            ])
        ))
        XCTAssertTrue(crossRunReference.isError)
        XCTAssertTrue(crossRunReference.content.contains(#""code":"invalid_team_ref""#))

        for removedToolName in [
            "chat_inbox_send", "chat_team_send", "chat_direct_open", "chat_direct_send",
        ] {
            let removedTool = try await resumedProvider.execute(.init(
                id: "removed-\(removedToolName)",
                name: removedToolName,
                arguments: "{}"
            ))
            XCTAssertTrue(removedTool.isError)
            XCTAssertTrue(removedTool.content.contains("群聊工具不可用"))
        }

        let invalidTeam = try await resumedProvider.execute(.init(
            id: "todo-invalid-team",
            name: LocalAgentChatToolProvider.todoAddToolName,
            arguments: try toolArguments([
                "title": "无效任务",
                "team_ref": "team_forged",
                "source_message_refs": [actionableMessageRef],
                "requires_execution": true,
                "builtin_capabilities": [],
            ])
        ))
        XCTAssertTrue(invalidTeam.isError)
        XCTAssertTrue(invalidTeam.content.contains(#""code":"invalid_team_ref""#))
        XCTAssertTrue(invalidTeam.content.contains(#""next_tool":"todo_execution_options""#))
        XCTAssertFalse(invalidTeam.content.contains(second.id))
        let invalidMessage = try await resumedProvider.execute(.init(
            id: "todo-invalid-message",
            name: LocalAgentChatToolProvider.todoAddToolName,
            arguments: try toolArguments([
                "title": "无效任务",
                "team_ref": teamRef,
                "source_message_refs": ["message_forged"],
                "requires_execution": true,
                "builtin_capabilities": [],
            ])
        ))
        XCTAssertTrue(invalidMessage.isError)
        XCTAssertTrue(invalidMessage.content.contains(#""code":"invalid_source_message_ref""#))
        XCTAssertTrue(invalidMessage.content.contains(#""next_tool":"chat_get_trigger""#))
        let todoArguments = try toolArguments([
            "title": "修复登录错误",
            "objective": "修复客户端登录流程中的错误并验证恢复连接。",
            "scope": "仅修改当前项目中的登录与网关连接实现。",
            "expected_outputs": ["代码修复", "自动化测试结果"],
            "acceptance_criteria": ["重新登录后网关保持已连接"],
            "constraints": ["不得泄露内部 ID"],
            "priority": 90,
            "team_ref": teamRef,
            "assignee_ref": assigneeRef,
            "source_message_refs": [actionableMessageRef, informationalMessageRef],
            "requires_execution": true,
            "builtin_capabilities": ["project_read", "project_write", "terminal"],
            "plugin_hints": [[
                "plugin_ref": pluginRef,
                "reason": "验证 Todo 创建时可信选择 Plugin",
            ]],
        ])
        let created = try await resumedProvider.execute(.init(
            id: "todo-actionable",
            name: LocalAgentChatToolProvider.todoAddToolName,
            arguments: todoArguments
        ))
        XCTAssertFalse(created.isError)
        XCTAssertFalse(created.content.contains(second.id))
        XCTAssertFalse(created.content.contains(actionable.message.id))
        XCTAssertFalse(created.content.contains(informational.message.id))
        XCTAssertFalse(created.content.contains("internal-plugin-secret"))
        let todos = try await store.listAgentTodos(
            ownerUserID: "alice",
            agentID: agent.id,
            includeTerminal: false
        )
        XCTAssertEqual(todos.count, 1)
        XCTAssertEqual(todos.first?.title, "修复登录错误")
        XCTAssertEqual(todos.first?.sourceMessageID, actionable.message.id)
        XCTAssertEqual(todos.first?.teamRoomID, second.id)
        XCTAssertEqual(
            todos.first?.executionContract.objective,
            "修复客户端登录流程中的错误并验证恢复连接。"
        )
        XCTAssertEqual(todos.first?.executionContract.expectedOutputs, ["代码修复", "自动化测试结果"])
        XCTAssertEqual(todos.first?.executionContract.acceptanceCriteria, ["重新登录后网关保持已连接"])
        XCTAssertEqual(
            todos.first?.executionPlan.builtinCapabilities,
            [.projectRead, .projectWrite, .terminal]
        )
        XCTAssertEqual(todos.first?.executionPlan.plugins.map(\.pluginID), ["internal-plugin-secret"])
        let sources = try await store.listAgentTodoSources(
            ownerUserID: "alice",
            agentID: agent.id,
            todoID: try XCTUnwrap(todos.first?.id)
        )
        XCTAssertEqual(Set(sources.map(\.messageID)), Set([
            actionable.message.id,
            informational.message.id,
        ]))
    }
}
