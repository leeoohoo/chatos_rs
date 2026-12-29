import ChatOSAgentRuntime
@testable import ChatOSConnector
import ChatOSCore
import Foundation
import XCTest

struct StaticAgentToolProvider: AgentToolProvider, Sendable {
    let toolDefinitions: [AgentToolDefinition]

    func definitions() async throws -> [AgentToolDefinition] { toolDefinitions }

    func execute(_ call: AgentToolCall) async throws -> AgentToolOutcome {
        .failure("Static test provider does not execute \(call.name)")
    }
}

final class LocalAgentChatToolProviderTests: XCTestCase {
    func testAttachmentTextSliceDoesNotRequireMaterializingAllCharacters() {
        let text = String(repeating: "🙂", count: 50_000)

        let slice = LocalAgentChatToolProvider.attachmentTextSlice(
            text,
            offset: 49_990,
            limit: 5
        )

        XCTAssertEqual(slice.content, String(repeating: "🙂", count: 5))
        XCTAssertEqual(slice.offset, 49_990)
        XCTAssertEqual(slice.nextOffset, 49_995)
        XCTAssertTrue(slice.hasMore)
    }

    func databaseURL() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("local-chat-tools-\(UUID().uuidString)")
            .appendingPathComponent("chat.db")
    }

    func toolArguments(_ value: [String: Any]) throws -> String {
        let data = try JSONSerialization.data(withJSONObject: value, options: [.sortedKeys])
        return try XCTUnwrap(String(data: data, encoding: .utf8))
    }

    func activateProductSkill(
        _ skillName: String,
        on provider: LocalAgentChatToolProvider
    ) async throws {
        _ = try await provider.definitions()
        let result = try await provider.execute(.init(
            id: "activate-\(skillName)",
            name: LocalAgentChatToolProvider.agentSkillActivateToolName,
            arguments: try toolArguments([
                "skill_ref": ProductToolSkillSession.referencePrefix + skillName,
            ])
        ))
        XCTAssertFalse(result.isError, result.content)
    }

    func testAllChatToolsHaveCentralSkillCoverage() {
        let report = LocalAgentChatToolProvider.skillCoverageReport()

        XCTAssertEqual(report.totalTools, 36)
        XCTAssertEqual(report.coveredTools, 36)
        XCTAssertTrue(report.isComplete)
        XCTAssertTrue(report.issues.isEmpty)
    }

    func testProviderReadsScopedContextAndCompletesDeliveryBySendingMessage() async throws {
        let url = databaseURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let store = try PostgresAgentGroupChatStore(databaseURL: url)
        let first = try await store.createAgent(
            ownerUserID: "alice",
            draft: .init(
                name: "架构师",
                rolePrompt: "设计系统。",
                modelConfigID: "model",
                thinkingLevel: "medium",

                permissionIDs: LocalAgentPermission.normalized(
                    preserving: [],
                    canManageStaff: true
                )
            )
        )
        let second = try await store.createAgent(
            ownerUserID: "alice",
            draft: .init(name: "客户端", rolePrompt: "实现客户端。", modelConfigID: "model")
        )
        let third = try await store.createAgent(
            ownerUserID: "alice",
            draft: .init(name: "测试员", rolePrompt: "验证结果。", modelConfigID: "model")
        )
        let room = try await store.createRoom(
            ownerUserID: "alice",
            projectID: "project-1",
            draft: .init(name: "项目群聊")
        )
        for (agent, role) in [(first, "架构师"), (second, "客户端")] {
            _ = try await store.addMember(
                ownerUserID: "alice",
                roomID: room.id,
                agentID: agent.id,
                draft: .init(role: role)
            )
        }
        _ = try await store.setProjectManager(
            ownerUserID: "alice",
            roomID: room.id,
            agentID: first.id
        )
        let incoming = try await store.postMessage(
            ownerUserID: "alice",
            roomID: room.id,
            draft: .init(
                senderKind: .human,
                senderID: "alice",
                content: "@架构师 请设计一下",
                mentionedAgentIDs: [first.id]
            ),
            limits: .init()
        )
        let firstClaim = try await store.claimNextDelivery(
            ownerUserID: "alice",
            agentID: first.id,
            nowUnixMs: incoming.message.createdAtUnixMs + 1
        )
        let claimed = try XCTUnwrap(firstClaim)
        let context = try LocalAgentChatRunContext(
            ownerUserID: "alice",
            projectID: "project-1",
            roomID: room.id,
            agentID: first.id,
            deliveryID: claimed.id,
            triggerMessageID: incoming.message.id,
            rootMessageID: incoming.message.rootMessageID,
            runID: "run-1",
            hopCount: claimed.hopCount
        )
        let service = NativeAgentGroupChatService(databaseURL: url)
        let relayMCP = LocalAgentRelayMCPServer(
            service: service,
            now: { incoming.message.createdAtUnixMs + 2 }
        )
        let provider = try await relayMCP.connect(context: context, productSkillSession: .init(promptLanguage: .simplifiedChinese))

        let definitions = try await provider.definitions()
        XCTAssertEqual(
            Set(definitions.map(\.name)),
            [
                "agent_skill_activate", "agent_skill_read_resource",
                "agent_workspace_snapshot", "chat_read_attachment", "chat_document_create", "chat_media_create",
                "agent_propose_member",
                "agent_propose_existing_member", "agent_propose_member_removal",
                "agent_delete",
                "chat_send_message", "chat_read_all_unread",
                "todo_list", "todo_execution_options", "todo_add", "todo_update",
                "todo_reorder", "todo_read_progress", "todo_dependency_options",
                "todo_schedule_state", "todo_start_next", "agent_cycle_complete",
                "team_asset_list", "team_asset_get", "team_asset_create",
                "team_asset_update", "team_asset_archive",
                "team_asset_review_list", "team_asset_review_resolve",
                "project_dashboard_get", "project_dashboard_update",
            ]
        )
        try await activateProductSkill("chatos-agent-staffing", on: provider)
        try await activateProductSkill("chatos-todo-planning", on: provider)
        try await activateProductSkill("chatos-team-knowledge", on: provider)
        try await activateProductSkill("chatos-project-dashboard", on: provider)
        let descriptions = Dictionary(uniqueKeysWithValues: definitions.map {
            ($0.name, $0.description)
        })
        XCTAssertTrue(descriptions[LocalAgentChatToolProvider.workspaceSnapshotToolName]?.contains(
            "agent_ref 填入 chat_send_message 的 target_agent_ref"
        ) == true)
        XCTAssertTrue(descriptions[LocalAgentChatToolProvider.sendMessageToolName]?.contains(
            "均不提供 conversation_ref"
        ) == true)
        for removedToolName in [
            "chat_inbox_send", "chat_team_send", "chat_direct_open", "chat_direct_send",
        ] {
            XCTAssertNil(descriptions[removedToolName])
        }
        for toolName in [
            "requirement_survey_create",
            "requirement_survey_list",
            "requirement_survey_get",
            "requirement_survey_resolve",
        ] {
            XCTAssertFalse(definitions.contains { $0.name == toolName })
        }
        XCTAssertTrue(descriptions[
            LocalAgentChatToolProvider.teamAssetCreateToolName
        ]?.contains("绝对不要提供 asset_ref") == true)
        XCTAssertTrue(descriptions[
            LocalAgentChatToolProvider.teamAssetUpdateToolName
        ]?.contains("不能用于空目录首次创建") == true)
        for toolName in [LocalAgentChatToolProvider.sendMessageToolName] {
            let definition = try XCTUnwrap(definitions.first(where: { $0.name == toolName }))
            let schema = try XCTUnwrap(
                JSONSerialization.jsonObject(with: definition.schema) as? [String: Any]
            )
            let properties = try XCTUnwrap(schema["properties"] as? [String: Any])
            let content = try XCTUnwrap(properties["content"] as? [String: Any])
            let documentReferences = try XCTUnwrap(
                properties["document_refs"] as? [String: Any]
            )
            XCTAssertEqual(content["maxLength"] as? Int, 2_000, toolName)
            XCTAssertEqual(documentReferences["maxItems"] as? Int, 5, toolName)
            XCTAssertEqual(documentReferences["uniqueItems"] as? Bool, true, toolName)
        }
        let bootstrap = try await provider.execute(
            .init(id: "call-bootstrap", name: "relay_bootstrap", arguments: "{}")
        )
        XCTAssertFalse(bootstrap.content.contains("project-1"))
        XCTAssertFalse(bootstrap.content.contains(first.id))
        XCTAssertFalse(bootstrap.content.contains(second.id))
        XCTAssertFalse(bootstrap.content.contains(incoming.message.id))
        XCTAssertTrue(bootstrap.content.contains("unread"))
        let bootstrapJSON = try XCTUnwrap(
            try JSONSerialization.jsonObject(with: Data(bootstrap.content.utf8))
                as? [String: Any]
        )
        let bootstrapMembers = try XCTUnwrap(bootstrapJSON["members"] as? [[String: Any]])
        let secondReference = try XCTUnwrap(
            bootstrapMembers.first(where: { $0["name"] as? String == "客户端" })?["agent_ref"]
                as? String
        )
        let unreadJSON = try XCTUnwrap(bootstrapJSON["unread"] as? [String: Any])
        let unreadMessages = try XCTUnwrap(unreadJSON["messages"] as? [[String: Any]])
        let incomingReference = try XCTUnwrap(unreadMessages.first?["message_ref"] as? String)
        let workspace = try await provider.execute(
            .init(
                id: "call-workspace",
                name: LocalAgentChatToolProvider.workspaceSnapshotToolName,
                arguments: "{}"
            )
        )
        XCTAssertTrue(workspace.content.contains("项目群聊"))
        XCTAssertTrue(workspace.content.contains("架构师"))
        XCTAssertTrue(workspace.content.contains("客户端"))
        XCTAssertTrue(workspace.content.contains(#""has_project_manager":true"#))
        XCTAssertFalse(workspace.content.contains(room.id))
        XCTAssertFalse(workspace.content.contains(first.id))
        XCTAssertFalse(workspace.content.contains(second.id))
        XCTAssertFalse(workspace.content.contains(third.id))
        XCTAssertFalse(workspace.content.contains(room.projectID))
        let workspaceJSON = try XCTUnwrap(
            try JSONSerialization.jsonObject(with: Data(workspace.content.utf8))
                as? [String: Any]
        )
        let workspaceAgents = try XCTUnwrap(workspaceJSON["agents"] as? [[String: Any]])
        let workspaceTeams = try XCTUnwrap(workspaceJSON["teams"] as? [[String: Any]])
        let teamReference = try XCTUnwrap(workspaceTeams.first?["team_ref"] as? String)
        let createdSurvey = try await provider.execute(.init(
            id: "create-project-survey",
            name: "requirement_survey_create",
            arguments: "{}"
        ))
        XCTAssertTrue(createdSurvey.isError)
        let createdAsset = try await provider.execute(.init(
            id: "create-empty-directory-asset",
            name: LocalAgentChatToolProvider.teamAssetCreateToolName,
            arguments: try toolArguments([
                "team_ref": teamReference,
                "category": "overview",
                "title": "项目概览",
                "markdown": "# 项目概览\n\n来自已核验事实。\n",
            ])
        ))
        XCTAssertFalse(createdAsset.isError)
        XCTAssertFalse(createdAsset.content.contains(room.id))
        let createdAssetJSON = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(createdAsset.content.utf8)) as? [String: Any]
        )
        let assetReference = try XCTUnwrap(createdAssetJSON["asset_ref"] as? String)
        XCTAssertEqual(createdAssetJSON["revision"] as? Int, 1)
        XCTAssertEqual(
            createdAssetJSON["markdown"] as? String,
            "# 项目概览\n\n来自已核验事实。\n"
        )

        let updatedAsset = try await provider.execute(.init(
            id: "update-existing-asset",
            name: LocalAgentChatToolProvider.teamAssetUpdateToolName,
            arguments: try toolArguments([
                "asset_ref": assetReference,
                "category": "overview",
                "title": "项目概览",
                "markdown": "# 项目概览\n\n已合并当前进度。\n",
            ])
        ))
        XCTAssertFalse(updatedAsset.isError)
        let updatedAssetJSON = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(updatedAsset.content.utf8)) as? [String: Any]
        )
        XCTAssertEqual(updatedAssetJSON["revision"] as? Int, 2)
        XCTAssertEqual(
            updatedAssetJSON["markdown"] as? String,
            "# 项目概览\n\n已合并当前进度。\n"
        )

        let updatedDashboard = try await provider.execute(.init(
            id: "create-project-dashboard",
            name: LocalAgentChatToolProvider.projectDashboardUpdateToolName,
            arguments: try toolArguments([
                "team_ref": teamReference,
                "phase": "实现阶段",
                "health": "on_track",
                "summary": "核心工作正在按计划推进。",
                "next_steps": ["完成第一轮联调"],
                "milestones": [],
                "issues": [],
            ])
        ))
        XCTAssertFalse(updatedDashboard.isError)
        XCTAssertFalse(updatedDashboard.content.contains(room.id))
        XCTAssertEqual(
            (try JSONSerialization.jsonObject(
                with: Data(updatedDashboard.content.utf8)
            ) as? [String: Any])?["revision"] as? Int,
            1
        )
        let dashboard = try await provider.execute(.init(
            id: "read-project-dashboard",
            name: LocalAgentChatToolProvider.projectDashboardGetToolName,
            arguments: try toolArguments(["team_ref": teamReference])
        ))
        XCTAssertFalse(dashboard.isError)
        XCTAssertTrue(dashboard.content.contains("实现阶段"))
        XCTAssertFalse(dashboard.content.contains(room.id))
        XCTAssertFalse(dashboard.content.contains(first.id))
        XCTAssertFalse(dashboard.content.contains(second.id))
        let staleDashboardUpdate = try await provider.execute(.init(
            id: "stale-project-dashboard",
            name: LocalAgentChatToolProvider.projectDashboardUpdateToolName,
            arguments: try toolArguments([
                "team_ref": teamReference,
                "expected_revision": 0,
                "phase": "错误覆盖",
                "health": "blocked",
                "summary": "这个写入应被版本检查拒绝。",
                "milestones": [],
                "issues": [],
            ])
        ))
        XCTAssertTrue(staleDashboardUpdate.isError)
        XCTAssertTrue(staleDashboardUpdate.content.contains("dashboard_revision_changed"))
        var thirdReference = try XCTUnwrap(
            workspaceAgents.first(where: {
                ($0["is_current_agent"] as? Bool) == false
                    && (($0["teams"] as? [String])?.isEmpty == true)
            })?["agent_ref"]
                as? String
        )
        let trigger = try await provider.execute(
            .init(id: "call-trigger", name: "chat_get_trigger", arguments: "{}")
        )
        XCTAssertFalse(trigger.content.contains(incoming.message.id))
        XCTAssertTrue(trigger.content.contains("message_ref"))
        XCTAssertTrue(trigger.content.contains("请设计一下"))
        let members = try await provider.execute(
            .init(id: "call-members", name: "chat_list_members", arguments: "{}")
        )
        XCTAssertTrue(members.content.contains("架构师"))
        XCTAssertTrue(members.content.contains("客户端"))
        let unread = try await provider.execute(
            .init(
                id: "call-unread",
                name: "chat_read_unread",
                arguments: try toolArguments(["limit": 20])
            )
        )
        XCTAssertFalse(unread.content.contains(incoming.message.id))
        XCTAssertTrue(unread.content.contains(incomingReference))
        let history = try await provider.execute(
            .init(
                id: "call-history",
                name: "chat_read_messages",
                arguments: try toolArguments(["limit": 20])
            )
        )
        XCTAssertTrue(history.content.contains(incomingReference))
        XCTAssertFalse(history.content.contains(incoming.message.id))
        let marked = try await provider.execute(
            .init(
                id: "call-mark-read",
                name: "chat_mark_read",
                arguments: try toolArguments(["through_message_ref": incomingReference])
            )
        )
        XCTAssertTrue(marked.content.contains(#""has_unread":false"#))
        let proposalArguments = try toolArguments([
            "name": "测试 Agent",
            "role": "测试工程师",
            "responsibility": "验证实现",
            "role_prompt": "只验证当前项目的实现。",
            "model_config_id": "inherit-current",
            "rationale": "团队缺少测试角色",
        ])
        let proposed = try await provider.execute(
            .init(
                id: "call-propose-member",
                name: "agent_propose_member",
                arguments: proposalArguments
            )
        )
        XCTAssertTrue(proposed.content.contains("测试 Agent"))
        XCTAssertTrue(proposed.content.contains(#""status":"approved""#))
        let approvedProposals = try await store.listAgentProposals(
            ownerUserID: "alice",
            roomID: room.id,
            status: .approved
        )
        XCTAssertEqual(approvedProposals.count, 1)
        XCTAssertEqual(approvedProposals.first?.proposerAgentID, first.id)
        XCTAssertEqual(approvedProposals.first?.draft.modelConfigID, first.draft.modelConfigID)
        XCTAssertEqual(approvedProposals.first?.draft.thinkingLevel, "medium")
        let createdAgentID = try XCTUnwrap(approvedProposals.first?.createdAgentID)
        let membersAfterCreation = try await store.listMembers(
            ownerUserID: "alice",
            roomID: room.id
        )
        XCTAssertTrue(membersAfterCreation.contains {
            $0.agentID == createdAgentID && $0.status == .active
        })
        let pendingCreationProposals = try await store.listAgentProposals(
            ownerUserID: "alice",
            roomID: room.id,
            status: .pending
        )
        XCTAssertTrue(pendingCreationProposals.isEmpty)
        let refreshedWorkspace = try await provider.execute(.init(
            id: "workspace-after-agent-creation",
            name: LocalAgentChatToolProvider.workspaceSnapshotToolName,
            arguments: "{}"
        ))
        let refreshedWorkspaceJSON = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(refreshedWorkspace.content.utf8))
                as? [String: Any]
        )
        let refreshedAgents = try XCTUnwrap(
            refreshedWorkspaceJSON["agents"] as? [[String: Any]]
        )
        let createdAgentReference = try XCTUnwrap(
            refreshedAgents.first(where: { $0["name"] as? String == "测试 Agent" })?["agent_ref"]
                as? String
        )
        thirdReference = try XCTUnwrap(
            refreshedAgents.first(where: { $0["name"] as? String == third.draft.name })?["agent_ref"]
                as? String
        )
        let removalOutcome = try await provider.execute(.init(
            id: "remove-created-agent-from-team",
            name: LocalAgentChatToolProvider.proposeMemberRemovalToolName,
            arguments: try toolArguments([
                "target_agent_ref": createdAgentReference,
                "reason": "测试职责已经结束",
                "handoff_plan": "没有未完成工作",
            ])
        ))
        XCTAssertFalse(removalOutcome.isError, removalOutcome.content)
        XCTAssertTrue(removalOutcome.content.contains(#""status":"approved""#))
        let membersAfterRemoval = try await store.listMembers(
            ownerUserID: "alice",
            roomID: room.id
        )
        XCTAssertFalse(membersAfterRemoval.contains { $0.agentID == createdAgentID })
        let pendingRemovalProposals = try await store.listAgentRemovalProposals(
            ownerUserID: "alice",
            roomID: room.id,
            status: .pending
        )
        XCTAssertTrue(pendingRemovalProposals.isEmpty)
        let membershipArguments = try toolArguments([
            "team_ref": teamReference,
            "target_agent_ref": thirdReference,
            "role": "测试工程师",
            "responsibility": "负责质量验证",
        ])
        let membershipOutcome = try await provider.execute(.init(
            id: "call-propose-existing-member",
            name: LocalAgentChatToolProvider.proposeExistingMemberToolName,
            arguments: membershipArguments
        ))
        XCTAssertTrue(membershipOutcome.content.contains(#""status":"approved""#))
        XCTAssertFalse(membershipOutcome.content.contains(room.id))
        XCTAssertFalse(membershipOutcome.content.contains(third.id))
        let membershipProposals = try await store.listMembershipProposals(
            ownerUserID: "alice",
            sourceRoomID: room.id,
            status: .approved
        )
        XCTAssertEqual(membershipProposals.count, 1)
        XCTAssertEqual(membershipProposals.first?.draft.targetTeamRoomID, room.id)
        XCTAssertEqual(membershipProposals.first?.draft.targetAgentID, third.id)
        let membersAfterInvitation = try await store.listMembers(
            ownerUserID: "alice",
            roomID: room.id
        )
        XCTAssertTrue(membersAfterInvitation.contains {
            $0.agentID == third.id && $0.status == .active
        })
        let pendingMembershipProposals = try await store.listMembershipProposals(
            ownerUserID: "alice",
            sourceRoomID: room.id,
            status: .pending
        )
        XCTAssertTrue(pendingMembershipProposals.isEmpty)
        let proposalDefinitions = try await provider.definitions()
        let proposalDefinition = try XCTUnwrap(proposalDefinitions.first(where: {
            $0.name == LocalAgentChatToolProvider.proposeMemberToolName
        }))
        let proposalSchema = String(decoding: proposalDefinition.schema, as: UTF8.self)
        XCTAssertFalse(proposalSchema.contains("model_config_id"))

        let markdown = "# 技术方案\n\n第一段内容。\n\n第二段内容。"
        let createdDocument = try await provider.execute(.init(
            id: "call-create-document",
            name: LocalAgentChatToolProvider.createDocumentToolName,
            arguments: try toolArguments([
                "name": "docs/../技术方案",
                "title": "技术方案",
                "markdown": markdown,
            ])
        ))
        XCTAssertFalse(createdDocument.isError)
        XCTAssertFalse(createdDocument.content.contains("AgentGroupChatAttachments"))
        XCTAssertFalse(createdDocument.content.contains("/Volumes/"))
        let createdDocumentJSON = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(createdDocument.content.utf8)) as? [String: Any]
        )
        let documentReference = try XCTUnwrap(createdDocumentJSON["document_ref"] as? String)
        let sanitizedName = try XCTUnwrap(createdDocumentJSON["name"] as? String)
        XCTAssertTrue(documentReference.hasPrefix("document_"))
        XCTAssertTrue(sanitizedName.hasSuffix(".md"))
        XCTAssertFalse(sanitizedName.contains("/"))
        XCTAssertEqual(createdDocumentJSON["size"] as? Int, Data(markdown.utf8).count)
        XCTAssertEqual((createdDocumentJSON["sha256"] as? String)?.count, 64)
        let oversizedDocument = try await provider.execute(.init(
            id: "call-create-oversized-document",
            name: LocalAgentChatToolProvider.createDocumentToolName,
            arguments: try toolArguments([
                "name": "too-large.md",
                "title": "Too large",
                "markdown": String(
                    repeating: "a",
                    count: AgentCommunicationPolicy.standard.maximumDocumentBytes + 1
                ),
            ])
        ))
        XCTAssertTrue(oversizedDocument.isError)
        XCTAssertTrue(oversizedDocument.content.contains("document_too_large"))

        let sendArguments = try toolArguments([
            "content": "方案完成，@客户端 请开始实现。",
            "mention_agent_refs": [secondReference],
            "document_refs": [documentReference],
        ])
        let sent = try await provider.execute(
            .init(
                id: "call-send",
                name: "chat_send_message",
                arguments: sendArguments
            )
        )
        XCTAssertTrue(sent.content.contains(#""spawned_delivery_count":1"#))
        XCTAssertFalse(sent.content.contains(claimed.id))
        let replayedSend = try await provider.execute(.init(
            id: "call-send",
            name: "chat_send_message",
            arguments: sendArguments
        ))
        XCTAssertEqual(replayedSend, sent)
        let reusedCallID = try await provider.execute(.init(
            id: "call-send",
            name: "chat_send_message",
            arguments: try toolArguments(["content": "不同参数"])
        ))
        XCTAssertTrue(reusedCallID.isError)
        XCTAssertTrue(reusedCallID.content.contains("tool_call_id_reused"))
        let historyWithDocument = try await provider.execute(.init(
            id: "call-history-with-document",
            name: LocalAgentChatToolProvider.readMessagesToolName,
            arguments: try toolArguments(["limit": 20])
        ))
        let historyWithDocumentJSON = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(historyWithDocument.content.utf8))
                as? [String: Any]
        )
        let historyMessages = try XCTUnwrap(
            historyWithDocumentJSON["messages"] as? [[String: Any]]
        )
        let sentMessage = try XCTUnwrap(historyMessages.last)
        let sentMessageReference = try XCTUnwrap(sentMessage["message_ref"] as? String)
        let sentAttachments = try XCTUnwrap(sentMessage["attachments"] as? [[String: Any]])
        XCTAssertEqual(sentAttachments.count, 1)
        let attachmentReference = try XCTUnwrap(sentAttachments.first?["attachment_ref"] as? String)
        let firstDocumentChunk = try await provider.execute(.init(
            id: "call-read-document-1",
            name: LocalAgentChatToolProvider.readAttachmentToolName,
            arguments: try toolArguments([
                "message_ref": sentMessageReference,
                "attachment_ref": attachmentReference,
                "offset": 0,
                "limit": 8,
            ])
        ))
        XCTAssertTrue(firstDocumentChunk.content.contains(#""has_more":true"#))
        XCTAssertTrue(firstDocumentChunk.content.contains(#""next_offset":8"#))

        let reusedDocument = try await provider.execute(.init(
            id: "call-reuse-document",
            name: LocalAgentChatToolProvider.sendMessageToolName,
            arguments: try toolArguments([
                "team_ref": teamReference,
                "content": "尝试重复使用附件。",
                "document_refs": [documentReference],
            ])
        ))
        XCTAssertTrue(reusedDocument.isError)
        XCTAssertTrue(reusedDocument.content.contains("invalid_document_ref"))

        let tooLong = try await provider.execute(.init(
            id: "call-too-long",
            name: LocalAgentChatToolProvider.sendMessageToolName,
            arguments: try toolArguments([
                "team_ref": teamReference,
                "content": String(repeating: "长", count: 2_001),
            ])
        ))
        XCTAssertTrue(tooLong.isError)
        XCTAssertTrue(tooLong.content.contains("message_too_long"))
        XCTAssertTrue(tooLong.content.contains("chat_document_create"))
        let stillRunning = try await store.delivery(ownerUserID: "alice", deliveryID: claimed.id)
        XCTAssertEqual(stillRunning?.status, .running)
        let next = try await store.claimNextDelivery(
            ownerUserID: "alice",
            agentID: second.id,
            nowUnixMs: incoming.message.createdAtUnixMs + 3
        )
        XCTAssertEqual(next?.triggerKind, .agentMention)
        XCTAssertEqual(next?.rootMessageID, incoming.message.rootMessageID)

        let transcript = try await store.listMessages(
            ownerUserID: "alice",
            roomID: room.id,
            afterUnixMs: nil,
            limit: 20
        )
        XCTAssertEqual(transcript.count, 2)
        XCTAssertEqual(transcript.last?.senderID, first.id)
        XCTAssertEqual(transcript.last?.sourceRunID, "run-1")
        XCTAssertEqual(transcript.last?.attachmentItems.count, 1)
        XCTAssertEqual(transcript.last?.attachmentItems.first?.name, sanitizedName)
        let teamDocument = try await provider.execute(.init(
            id: "call-create-team-document",
            name: LocalAgentChatToolProvider.createDocumentToolName,
            arguments: try toolArguments([
                "name": "team-plan.md",
                "title": "团队计划",
                "markdown": "# 团队计划\n\n按里程碑推进。",
            ])
        ))
        let teamDocumentJSON = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(teamDocument.content.utf8)) as? [String: Any]
        )
        let teamDocumentReference = try XCTUnwrap(teamDocumentJSON["document_ref"] as? String)
        let teamDocumentName = try XCTUnwrap(teamDocumentJSON["name"] as? String)
        let teamAnnouncement = try await provider.execute(.init(
            id: "call-team-send",
            name: LocalAgentChatToolProvider.sendMessageToolName,
            arguments: try toolArguments([
                "team_ref": teamReference,
                "content": "@客户端 请在项目群同步实现计划",
                "mention_agent_refs": [secondReference],
                "document_refs": [teamDocumentReference],
            ])
        ))
        XCTAssertTrue(teamAnnouncement.content.contains(#""spawned_delivery_count":1"#))
        let teamMessages = try await store.pageRecentMessages(
            ownerUserID: "alice",
            roomID: room.id,
            beforeMessageID: nil,
            limit: 20
        ).messages
        XCTAssertEqual(teamMessages.last?.content, "@客户端 请在项目群同步实现计划")
        XCTAssertEqual(teamMessages.last?.mentionedAgentIDs, [second.id])
        XCTAssertEqual(teamMessages.last?.attachmentItems.map(\.name), [teamDocumentName])

        let directDocument = try await provider.execute(.init(
            id: "call-create-direct-document",
            name: LocalAgentChatToolProvider.createDocumentToolName,
            arguments: try toolArguments([
                "name": "direct-note.md",
                "title": "私聊说明",
                "markdown": "# 私聊说明\n\n请单独验证。",
            ])
        ))
        let directDocumentJSON = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(directDocument.content.utf8)) as? [String: Any]
        )
        let directDocumentReference = try XCTUnwrap(
            directDocumentJSON["document_ref"] as? String
        )
        let directDocumentName = try XCTUnwrap(directDocumentJSON["name"] as? String)
        let directSend = try await provider.execute(.init(
            id: "call-direct-send",
            name: LocalAgentChatToolProvider.sendMessageToolName,
            arguments: try toolArguments([
                "target_agent_ref": thirdReference,
                "content": "请查看私聊附件。",
                "document_refs": [directDocumentReference],
            ])
        ))
        XCTAssertFalse(directSend.isError)
        let roomsAfterDirectSend = try await store.listDirectConversations(
            ownerUserID: "alice",
            includeArchived: false
        )
        let directRoom = try XCTUnwrap(roomsAfterDirectSend.first(where: {
            $0.conversationKind == .agentAgentDirect
        }))
        let directMessages = try await store.pageRecentMessages(
            ownerUserID: "alice",
            roomID: directRoom.id,
            beforeMessageID: nil,
            limit: 20
        ).messages
        XCTAssertEqual(directMessages.last?.content, "请查看私聊附件。")
        XCTAssertEqual(directMessages.last?.attachmentItems.map(\.name), [directDocumentName])

        _ = try await provider.execute(.init(
            id: "schedule-state",
            name: LocalAgentChatToolProvider.todoScheduleStateToolName,
            arguments: "{}"
        ))
        let rejectedUnreadCycle = try await provider.execute(.init(
            id: "complete-before-read-all",
            name: LocalAgentChatToolProvider.completeManagerCycleToolName,
            arguments: "{}"
        ))
        XCTAssertTrue(rejectedUnreadCycle.isError)
        XCTAssertTrue(rejectedUnreadCycle.content.contains("manager_inbox_not_read"))
        _ = try await provider.execute(.init(
            id: "read-all-before-complete",
            name: LocalAgentChatToolProvider.readAllUnreadToolName,
            arguments: "{}"
        ))
        _ = try await provider.execute(.init(
            id: "complete-cycle",
            name: LocalAgentChatToolProvider.completeManagerCycleToolName,
            arguments: "{}"
        ))
        let completed = try await store.delivery(ownerUserID: "alice", deliveryID: claimed.id)
        XCTAssertEqual(completed?.status, .completed)
        let rejectedAfterCompletion = try await provider.execute(
            .init(id: "call-send-again", name: "chat_send_message", arguments: sendArguments)
        )
        XCTAssertTrue(rejectedAfterCompletion.isError)
        XCTAssertTrue(rejectedAfterCompletion.content.contains("agent_cycle_not_running"))
    }
}
