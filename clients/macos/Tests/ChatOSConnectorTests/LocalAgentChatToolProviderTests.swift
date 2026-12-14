import ChatOSAgentRuntime
@testable import ChatOSConnector
import ChatOSCore
import Foundation
import XCTest

private struct StaticAgentToolProvider: AgentToolProvider, Sendable {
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

    private func databaseURL() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("local-chat-tools-\(UUID().uuidString)")
            .appendingPathComponent("chat.db")
    }

    private func toolArguments(_ value: [String: Any]) throws -> String {
        let data = try JSONSerialization.data(withJSONObject: value, options: [.sortedKeys])
        return try XCTUnwrap(String(data: data, encoding: .utf8))
    }

    private func activateProductSkill(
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

    func testStaffManagerCanDeleteAnotherAgentWithoutConfirmationButCannotDeleteSelf() async throws {
        let url = databaseURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let service = NativeAgentGroupChatService(databaseURL: url)
        let store = try await service.store()
        let manager = try await store.createAgent(
            ownerUserID: "alice",
            draft: .init(
                name: "管理员",
                rolePrompt: "管理团队。",
                modelConfigID: "model",
                defaultSkillIDs: LocalAgentPermission.normalized(
                    preserving: [],
                    canManageStaff: true
                )
            )
        )
        let target = try await store.createAgent(
            ownerUserID: "alice",
            draft: .init(name: "待删除成员", rolePrompt: "执行任务。", modelConfigID: "model")
        )
        let ordinary = try await store.createAgent(
            ownerUserID: "alice",
            draft: .init(name: "普通成员", rolePrompt: "执行任务。", modelConfigID: "model")
        )
        let room = try await store.createRoom(
            ownerUserID: "alice",
            projectID: "staff-delete-project",
            draft: .init(name: "管理团队")
        )
        _ = try await store.addMember(
            ownerUserID: "alice",
            roomID: room.id,
            agentID: manager.id,
            draft: .init(role: "管理员")
        )
        _ = try await store.addMember(
            ownerUserID: "alice",
            roomID: room.id,
            agentID: ordinary.id,
            draft: .init(role: "普通成员")
        )
        let post = try await store.postMessage(
            ownerUserID: "alice",
            roomID: room.id,
            draft: .init(
                senderKind: .human,
                senderID: "alice",
                content: "删除不再需要的 Agent",
                mentionedAgentIDs: [manager.id]
            ),
            limits: .init()
        )
        let claimedDelivery = try await store.claimNextDelivery(
            ownerUserID: "alice",
            agentID: manager.id,
            nowUnixMs: post.message.createdAtUnixMs + 1
        )
        let delivery = try XCTUnwrap(claimedDelivery)
        let context = try LocalAgentChatRunContext(
            ownerUserID: "alice",
            projectID: room.projectID,
            roomID: room.id,
            agentID: manager.id,
            deliveryID: delivery.id,
            triggerMessageID: post.message.id,
            rootMessageID: post.message.rootMessageID,
            runID: "staff-delete-run",
            hopCount: delivery.hopCount
        )
        let provider = try await LocalAgentRelayMCPServer(service: service).connect(context: context)
        let definitions = try await provider.definitions()
        XCTAssertTrue(definitions.contains { $0.name == LocalAgentChatToolProvider.deleteAgentToolName })
        try await activateProductSkill("chatos-agent-staffing", on: provider)
        let snapshot = try await provider.execute(.init(
            id: "staff-delete-snapshot",
            name: LocalAgentChatToolProvider.workspaceSnapshotToolName,
            arguments: "{}"
        ))
        let snapshotJSON = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(snapshot.content.utf8)) as? [String: Any]
        )
        let agents = try XCTUnwrap(snapshotJSON["agents"] as? [[String: Any]])
        let targetReference = try XCTUnwrap(
            agents.first(where: { $0["name"] as? String == target.draft.name })?["agent_ref"]
                as? String
        )
        let managerReference = try XCTUnwrap(
            agents.first(where: { ($0["is_current_agent"] as? Bool) == true })?["agent_ref"]
                as? String
        )

        let deleted = try await provider.execute(.init(
            id: "delete-target-agent",
            name: LocalAgentChatToolProvider.deleteAgentToolName,
            arguments: try toolArguments(["target_agent_ref": targetReference])
        ))
        XCTAssertFalse(deleted.isError, deleted.content)
        XCTAssertTrue(deleted.content.contains(#""status":"archived""#))
        XCTAssertTrue(deleted.content.contains(#""already_archived":false"#))
        let allAgents = try await store.listAgents(ownerUserID: "alice", includeArchived: true)
        XCTAssertEqual(allAgents.first(where: { $0.id == target.id })?.status, .archived)

        let replayed = try await provider.execute(.init(
            id: "delete-target-agent-retry",
            name: LocalAgentChatToolProvider.deleteAgentToolName,
            arguments: try toolArguments(["target_agent_ref": targetReference])
        ))
        XCTAssertFalse(replayed.isError, replayed.content)
        XCTAssertTrue(replayed.content.contains(#""already_archived":true"#))

        let selfDeletion = try await provider.execute(.init(
            id: "delete-manager-self",
            name: LocalAgentChatToolProvider.deleteAgentToolName,
            arguments: try toolArguments(["target_agent_ref": managerReference])
        ))
        XCTAssertTrue(selfDeletion.isError)
        XCTAssertTrue(selfDeletion.content.contains("self_deletion_not_allowed"))

        let ordinaryPost = try await store.postMessage(
            ownerUserID: "alice",
            roomID: room.id,
            draft: .init(
                senderKind: .human,
                senderID: "alice",
                content: "检查普通成员权限",
                mentionedAgentIDs: [ordinary.id]
            ),
            limits: .init()
        )
        let ordinaryClaim = try await store.claimNextDelivery(
            ownerUserID: "alice",
            agentID: ordinary.id,
            nowUnixMs: ordinaryPost.message.createdAtUnixMs + 1
        )
        let ordinaryDelivery = try XCTUnwrap(ordinaryClaim)
        let ordinaryContext = try LocalAgentChatRunContext(
            ownerUserID: "alice",
            projectID: room.projectID,
            roomID: room.id,
            agentID: ordinary.id,
            deliveryID: ordinaryDelivery.id,
            triggerMessageID: ordinaryPost.message.id,
            rootMessageID: ordinaryPost.message.rootMessageID,
            runID: "ordinary-staff-permission-run",
            hopCount: ordinaryDelivery.hopCount
        )
        let ordinaryProvider = try await LocalAgentRelayMCPServer(service: service).connect(
            context: ordinaryContext
        )
        let ordinaryToolNames = Set(try await ordinaryProvider.definitions().map(\.name))
        for staffToolName in [
            LocalAgentChatToolProvider.proposeMemberToolName,
            LocalAgentChatToolProvider.proposeExistingMemberToolName,
            LocalAgentChatToolProvider.proposeMemberRemovalToolName,
            LocalAgentChatToolProvider.deleteAgentToolName,
        ] {
            XCTAssertFalse(ordinaryToolNames.contains(staffToolName), staffToolName)
        }
    }

    func testBoundProgressiveSkillsRequireActivationAndRejectIdentitySwitching() async throws {
        let url = databaseURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let service = NativeAgentGroupChatService(databaseURL: url)
        let store = try await service.store()
        let agent = try await store.createAgent(
            ownerUserID: "alice",
            draft: .init(
                name: "后端工程师",
                rolePrompt: "实现服务。",
                modelConfigID: "model",
                professionKey: "backend_engineer"
            )
        )
        let room = try await store.createRoom(
            ownerUserID: "alice",
            projectID: "progressive-skill-project",
            draft: .init(name: "Skill 测试团队")
        )
        _ = try await store.addMember(
            ownerUserID: "alice",
            roomID: room.id,
            agentID: agent.id,
            draft: .init(role: "后端工程师")
        )
        let posted = try await store.postMessage(
            ownerUserID: "alice",
            roomID: room.id,
            draft: .init(
                senderKind: .human,
                senderID: "alice",
                content: "请设计接口",
                mentionedAgentIDs: [agent.id]
            ),
            limits: .init()
        ).message
        let claimedDelivery = try await store.claimNextDelivery(
            ownerUserID: "alice",
            agentID: agent.id,
            nowUnixMs: posted.createdAtUnixMs + 1
        )
        let delivery = try XCTUnwrap(claimedDelivery)
        let profession = try XCTUnwrap(
            LocalAgentSkillCatalog.profession(key: "backend_engineer")
        )
        let project = try XCTUnwrap(
            LocalAgentSkillCatalog.projectType(key: "backend_service")
        )
        let snapshot = LocalAgentProgressiveSkillCatalog.boundSnapshot(
            profession: profession,
            projectType: project,
            language: .simplifiedChinese
        )
        let productSkillSession = ProductToolSkillSession()
        try await productSkillSession.register(
            providerID: ProductToolProviderID.localProjectTeam,
            skillBindingID: ProductToolSkillBindingID.projectTeamProposal
        )
        let provider = try await LocalAgentRelayMCPServer(service: service).connect(
            context: try .init(
                ownerUserID: "alice",
                projectID: room.projectID,
                roomID: room.id,
                agentID: agent.id,
                deliveryID: delivery.id,
                triggerMessageID: delivery.messageID,
                rootMessageID: delivery.rootMessageID,
                runID: "progressive-skill-run",
                hopCount: 0
            ),
            progressiveSkillSnapshot: snapshot,
            productSkillSession: productSkillSession
        )
        let definitions = Set(try await provider.definitions().map(\.name))
        XCTAssertTrue(definitions.contains("agent_skill_activate"))
        XCTAssertFalse(definitions.contains("agent_skill_list_resources"))
        XCTAssertTrue(definitions.contains("agent_skill_read_resource"))
        let gatedTodoList = try await provider.execute(.init(
            id: "todo-list-before-product-skill",
            name: LocalAgentChatToolProvider.todoListToolName,
            arguments: "{}"
        ))
        XCTAssertTrue(gatedTodoList.isError)
        XCTAssertTrue(gatedTodoList.content.contains(
            "product-skill:chatos-todo-planning"
        ))
        try await activateProductSkill("chatos-todo-planning", on: provider)
        let activatedTodoList = try await provider.execute(.init(
            id: "todo-list-after-product-skill",
            name: LocalAgentChatToolProvider.todoListToolName,
            arguments: "{}"
        ))
        XCTAssertFalse(activatedTodoList.isError)
        let liveDefinitions = try await provider.definitions()
        let coverage = ToolSkillCoverageCatalog.product.audit(liveDefinitions.map {
            .init(
                providerID: $0.providerID,
                toolName: $0.name,
                skillBindingID: $0.skillBindingID
            )
        })
        XCTAssertTrue(coverage.isComplete)
        XCTAssertEqual(coverage.coveredTools, liveDefinitions.count)

        let professionRef = snapshot.skills[0].skillRef
        let activation = try await provider.execute(.init(
            id: "activate",
            name: "agent_skill_activate",
            arguments: try toolArguments(["skill_ref": professionRef])
        ))
        XCTAssertTrue(activation.content.contains("工具与插件"))
        XCTAssertTrue(activation.content.contains("references/workflow.md"))

        let page = try await provider.execute(.init(
            id: "read-page",
            name: "agent_skill_read_resource",
            arguments: try toolArguments([
                "skill_ref": professionRef,
                "relative_path": "references/workflow.md",
                "max_chars": 100,
            ])
        ))
        XCTAssertTrue(page.content.contains(#""truncated":true"#))
        XCTAssertTrue(page.content.contains(#""next_offset":100"#))

        let unbound = LocalAgentProgressiveSkillCatalog.boundProfessionSkill(
            try XCTUnwrap(LocalAgentSkillCatalog.profession(key: "security_engineer")),
            language: .simplifiedChinese
        )
        let identitySwitch = try await provider.execute(.init(
            id: "identity-switch",
            name: "agent_skill_activate",
            arguments: try toolArguments(["skill_ref": unbound.skillRef])
        ))
        XCTAssertTrue(identitySwitch.isError)
        XCTAssertTrue(identitySwitch.content.contains("skill_ref"))

        let productRef = "product-skill:chatos-project-team-setup"
        let productActivation = try await provider.execute(.init(
            id: "activate-product-skill",
            name: "agent_skill_activate",
            arguments: try toolArguments(["skill_ref": productRef])
        ))
        XCTAssertTrue(productActivation.content.contains("team_propose_import_directory"))
        XCTAssertTrue(productActivation.content.contains("references/modes-and-failures.md"))

        let productPage = try await provider.execute(.init(
            id: "read-product-skill-page",
            name: "agent_skill_read_resource",
            arguments: try toolArguments([
                "skill_ref": productRef,
                "relative_path": "references/modes-and-failures.md",
                "max_chars": 100,
            ])
        ))
        XCTAssertTrue(productPage.content.contains(#""truncated":true"#))
        XCTAssertTrue(productPage.content.contains("Project team setup modes"))
    }

    func testProviderReadsScopedContextAndCompletesDeliveryBySendingMessage() async throws {
        let url = databaseURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let store = try SQLiteAgentGroupChatStore(databaseURL: url)
        let first = try await store.createAgent(
            ownerUserID: "alice",
            draft: .init(
                name: "架构师",
                rolePrompt: "设计系统。",
                modelConfigID: "model",
                thinkingLevel: "medium",
                professionKey: "project_manager",
                defaultSkillIDs: LocalAgentPermission.normalized(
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
        let provider = try await relayMCP.connect(context: context)

        let definitions = try await provider.definitions()
        XCTAssertEqual(
            Set(definitions.map(\.name)),
            [
                "agent_skill_activate", "agent_skill_read_resource",
                "agent_workspace_snapshot", "chat_read_attachment", "chat_document_create",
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
            "agent_ref 直接传给 chat_send_message"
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
            "profession_key": "qa_engineer",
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
                modelConfigID: "model",
                professionKey: "project_manager"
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
                "objective": "实现客户端依赖的稳定接口",
                "scope": "完成接口代码和验证",
                "expected_outputs": ["接口实现"],
                "acceptance_criteria": ["接口测试通过"],
                "team_ref": teamRef,
                "assignee_ref": engineerRef,
                "source_message_refs": [sourceRef],
                "requires_execution": true,
                "builtin_capabilities": ["project_read", "project_write"],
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
                "acceptance_criteria": ["客户端测试通过"],
                "team_ref": teamRef,
                "assignee_ref": managerRef,
                "depends_on_todo_refs": [prerequisiteRef],
                "source_message_refs": [sourceRef],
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

    func testManagerCycleRequiresPendingAssetReviewsToBeResolved() async throws {
        let url = databaseURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let service = NativeAgentGroupChatService(databaseURL: url)
        let store = try await service.store()
        let manager = try await store.createAgent(
            ownerUserID: "alice",
            draft: .init(
                name: "项目经理",
                rolePrompt: "维护任务与共享资产。",
                modelConfigID: "model",
                professionKey: "project_manager"
            )
        )
        let worker = try await store.createAgent(
            ownerUserID: "alice",
            draft: .init(name: "执行者", rolePrompt: "执行任务。", modelConfigID: "model")
        )
        let room = try await store.createManagedRoom(
            ownerUserID: "alice",
            projectID: "asset-review-cycle-project",
            draft: .init(name: "资产闭环团队"),
            projectManagerAgentID: manager.id
        )
        _ = try await store.addMember(
            ownerUserID: "alice",
            roomID: room.id,
            agentID: worker.id,
            draft: .init(role: "执行者")
        )
        let todo = try await store.createAgentTodo(
            ownerUserID: "alice",
            agentID: worker.id,
            requestKey: "asset-review-cycle-todo",
            draft: .init(
                title: "验证事件架构",
                teamRoomID: room.id,
                creatorAgentID: manager.id
            ),
            nowUnixMs: 100
        )
        _ = try await store.updateAgentTodo(
            ownerUserID: "alice",
            agentID: worker.id,
            todoID: todo.id,
            update: .init(status: .inProgress),
            nowUnixMs: 101
        )
        _ = try await store.appendAgentTodoProgress(
            ownerUserID: "alice",
            agentID: worker.id,
            todoID: todo.id,
            kind: .completed,
            runID: "asset-review-executor-run",
            stage: "completed",
            detail: "已完成验证。",
            assetUpdateSuggestions: [
                .init(
                    category: .architecture,
                    title: "事件驱动架构",
                    markdown: "采用事件驱动并保持幂等。\n",
                    rationale: "集成测试已经验证。"
                ),
            ],
            nowUnixMs: 102
        )
        _ = try await store.updateAgentTodo(
            ownerUserID: "alice",
            agentID: worker.id,
            todoID: todo.id,
            update: .init(status: .completed, result: "验证通过"),
            nowUnixMs: 103
        )
        let incoming = try await store.postMessage(
            ownerUserID: "alice",
            roomID: room.id,
            draft: .init(
                senderKind: .human,
                senderID: "alice",
                content: "请检查任务结果",
                mentionedAgentIDs: [manager.id]
            ),
            limits: .init()
        ).message
        let claimedDelivery = try await store.claimNextDelivery(
            ownerUserID: "alice",
            agentID: manager.id,
            nowUnixMs: incoming.createdAtUnixMs + 1
        )
        let delivery = try XCTUnwrap(claimedDelivery)
        let provider = try await LocalAgentRelayMCPServer(
            service: service,
            now: { incoming.createdAtUnixMs + 2 }
        ).connect(context: try .init(
            ownerUserID: "alice",
            projectID: room.projectID,
            roomID: room.id,
            agentID: manager.id,
            deliveryID: delivery.id,
            triggerMessageID: delivery.messageID,
            rootMessageID: delivery.rootMessageID,
            runID: "asset-review-manager-run",
            hopCount: 0,
            lane: .manager
        ))
        try await activateProductSkill("chatos-team-knowledge", on: provider)
        _ = try await provider.execute(.init(
            id: "read-before-review-completion",
            name: LocalAgentChatToolProvider.readAllUnreadToolName,
            arguments: "{}"
        ))
        let blockedCompletion = try await provider.execute(.init(
            id: "complete-with-pending-review",
            name: LocalAgentChatToolProvider.completeManagerCycleToolName,
            arguments: "{}"
        ))
        XCTAssertTrue(blockedCompletion.isError)
        XCTAssertTrue(blockedCompletion.content.contains("team_asset_reviews_pending"))
        XCTAssertTrue(blockedCompletion.content.contains("team_asset_review_list"))

        let workspace = try await provider.execute(.init(
            id: "review-workspace",
            name: LocalAgentChatToolProvider.workspaceSnapshotToolName,
            arguments: "{}"
        ))
        let workspaceJSON = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(workspace.content.utf8)) as? [String: Any]
        )
        let teamReference = try XCTUnwrap(
            (workspaceJSON["teams"] as? [[String: Any]])?.first?["team_ref"] as? String
        )
        let listed = try await provider.execute(.init(
            id: "list-pending-asset-reviews",
            name: LocalAgentChatToolProvider.teamAssetReviewListToolName,
            arguments: try toolArguments(["team_ref": teamReference])
        ))
        let listedJSON = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(listed.content.utf8)) as? [[String: Any]]
        )
        XCTAssertEqual(listedJSON.count, 1)
        XCTAssertEqual(listedJSON.first?["source_todo_title"] as? String, todo.title)
        XCTAssertEqual(listedJSON.first?["markdown"] as? String, "采用事件驱动并保持幂等。\n")
        let reviewReference = try XCTUnwrap(listedJSON.first?["review_ref"] as? String)

        let createdAsset = try await provider.execute(.init(
            id: "apply-reviewed-asset",
            name: LocalAgentChatToolProvider.teamAssetCreateToolName,
            arguments: try toolArguments([
                "team_ref": teamReference,
                "category": "architecture",
                "title": "事件驱动架构",
                "markdown": "采用事件驱动并保持幂等。\n",
            ])
        ))
        let createdAssetJSON = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(createdAsset.content.utf8)) as? [String: Any]
        )
        let assetReference = try XCTUnwrap(createdAssetJSON["asset_ref"] as? String)
        let readBack = try await provider.execute(.init(
            id: "read-applied-asset",
            name: LocalAgentChatToolProvider.teamAssetGetToolName,
            arguments: try toolArguments(["asset_ref": assetReference])
        ))
        XCTAssertEqual(
            (try JSONSerialization.jsonObject(
                with: Data(readBack.content.utf8)
            ) as? [String: Any])?["markdown"] as? String,
            "采用事件驱动并保持幂等。\n"
        )
        let resolved = try await provider.execute(.init(
            id: "resolve-applied-asset-review",
            name: LocalAgentChatToolProvider.teamAssetReviewResolveToolName,
            arguments: try toolArguments([
                "review_ref": reviewReference,
                "outcome": "applied",
                "asset_ref": assetReference,
            ])
        ))
        XCTAssertFalse(resolved.isError, resolved.content)
        XCTAssertTrue(resolved.content.contains(#""status":"applied""#))

        let completed = try await provider.execute(.init(
            id: "complete-after-asset-review",
            name: LocalAgentChatToolProvider.completeManagerCycleToolName,
            arguments: "{}"
        ))
        XCTAssertFalse(completed.isError, completed.content)
        let completedDelivery = try await store.delivery(
            ownerUserID: "alice",
            deliveryID: delivery.id
        )
        XCTAssertEqual(completedDelivery?.status, .completed)
    }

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

    func testHumanBlockedAcceptanceDoesNotSkipIndependentChecks() async throws {
        let url = databaseURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let service = NativeAgentGroupChatService(databaseURL: url)
        let store = try await service.store()
        let agent = try await store.createAgent(
            ownerUserID: "alice",
            draft: .init(name: "验收执行者", rolePrompt: "逐项验收。", modelConfigID: "model")
        )
        let room = try await store.createRoom(
            ownerUserID: "alice",
            projectID: "acceptance-block-project",
            draft: .init(name: "验收项目")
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
            draft: .init(senderKind: .human, senderID: "alice", content: "执行两项验收"),
            limits: .init()
        ).message
        let todo = try await store.createAgentTodo(
            ownerUserID: "alice",
            agentID: agent.id,
            requestKey: "acceptance-block-todo",
            draft: .init(
                title: "逐项验收",
                teamRoomID: room.id,
                sourceRoomID: room.id,
                sourceMessageID: source.id,
                executionContract: .init(
                    objective: "完成两项独立验收",
                    scope: "测试",
                    expectedOutputs: ["验收记录"],
                    acceptanceCriteria: ["自动检查通过", "Human 提供测试账号"]
                )
            ),
            nowUnixMs: source.createdAtUnixMs + 1
        )
        _ = try await store.startNextReadyAgentTodo(
            ownerUserID: "alice",
            agentID: agent.id,
            nowUnixMs: source.createdAtUnixMs + 2
        )
        let claimedDelivery = try await store.claimNextDelivery(
            ownerUserID: "alice",
            agentID: agent.id,
            lane: .executor,
            nowUnixMs: source.createdAtUnixMs + 3
        )
        let delivery = try XCTUnwrap(claimedDelivery)
        let provider = try await LocalAgentRelayMCPServer(
            service: service,
            now: { source.createdAtUnixMs + 4 }
        ).connect(context: try .init(
            ownerUserID: "alice",
            projectID: room.projectID,
            roomID: room.id,
            agentID: agent.id,
            deliveryID: delivery.id,
            triggerMessageID: delivery.messageID,
            rootMessageID: delivery.rootMessageID,
            runID: "acceptance-block-run",
            hopCount: 0,
            lane: .executor
        ))
        let humanBlocked = try await provider.execute(.init(
            id: "block-human-check",
            name: LocalAgentChatToolProvider.todoAcceptanceUpdateToolName,
            arguments: try toolArguments([
                "criterion_index": 2,
                "status": "blocked",
                "evidence": "当前没有测试账号。",
                "blocked_reason": "需要 Human 提供测试账号。",
                "requires_human": true,
            ])
        ))
        XCTAssertFalse(humanBlocked.isError, humanBlocked.content)
        let prematureBlock = try await provider.execute(.init(
            id: "premature-block",
            name: LocalAgentChatToolProvider.todoBlockToolName,
            arguments: #"{"reason":"等待测试账号"}"#
        ))
        XCTAssertTrue(prematureBlock.isError)
        XCTAssertTrue(prematureBlock.content.contains("actionable_acceptance_checks_remaining"))
        XCTAssertTrue(prematureBlock.content.contains("自动检查通过"))

        let independentPassed = try await provider.execute(.init(
            id: "pass-independent-check",
            name: LocalAgentChatToolProvider.todoAcceptanceUpdateToolName,
            arguments: try toolArguments([
                "criterion_index": 1,
                "status": "passed",
                "evidence": "自动化检查返回 0。",
                "requires_human": false,
            ])
        ))
        XCTAssertFalse(independentPassed.isError, independentPassed.content)
        XCTAssertTrue(independentPassed.content.contains(#""status":"blocked""#))
        let persisted = try await store.agentTodo(
            ownerUserID: "alice",
            agentID: agent.id,
            todoID: todo.id
        )
        XCTAssertEqual(persisted?.status, .blocked)
        XCTAssertEqual(persisted?.acceptanceChecks.map(\.status), [.passed, .blocked])
    }

    func testTodoAssigneeRoutesPrivateSourceReportToTeamWithoutInterrupting() async throws {
        let url = databaseURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let service = NativeAgentGroupChatService(databaseURL: url)
        let store = try await service.store()
        let manager = try await store.createAgent(
            ownerUserID: "alice",
            draft: .init(
                name: "项目经理",
                rolePrompt: "管理团队任务。",
                modelConfigID: "model",
                professionKey: "project_manager"
            )
        )
        let assignee = try await store.createAgent(
            ownerUserID: "alice",
            draft: .init(name: "测试员", rolePrompt: "执行验收。", modelConfigID: "model")
        )
        let team = try await store.createRoom(
            ownerUserID: "alice",
            projectID: "private-source-routing-project",
            draft: .init(name: "交付团队")
        )
        for (agent, role) in [(manager, "项目经理"), (assignee, "测试员")] {
            _ = try await store.addMember(
                ownerUserID: "alice",
                roomID: team.id,
                agentID: agent.id,
                draft: .init(role: role)
            )
        }
        _ = try await store.setProjectManager(
            ownerUserID: "alice",
            roomID: team.id,
            agentID: manager.id
        )
        let managerDirect = try await store.openHumanAgentDirect(
            ownerUserID: "alice",
            agentID: manager.id
        )
        let source = try await store.postMessage(
            ownerUserID: "alice",
            roomID: managerDirect.id,
            draft: .init(senderKind: .human, senderID: "alice", content: "请建立验收清单"),
            limits: .init()
        ).message
        _ = try await store.createAgentTodo(
            ownerUserID: "alice",
            agentID: assignee.id,
            requestKey: "private-source-routing-todo",
            draft: .init(
                title: "建立验收清单",
                teamRoomID: team.id,
                sourceRoomID: managerDirect.id,
                sourceMessageID: source.id,
                creatorAgentID: manager.id
            ),
            nowUnixMs: source.createdAtUnixMs + 1
        )
        let assigneeDirect = try await store.openHumanAgentDirect(
            ownerUserID: "alice",
            agentID: assignee.id
        )
        let wake = try await store.postMessage(
            ownerUserID: "alice",
            roomID: assigneeDirect.id,
            draft: .init(senderKind: .human, senderID: "alice", content: "检查任务状态"),
            limits: .init()
        ).message
        let claimedDelivery = try await store.claimNextDelivery(
            ownerUserID: "alice",
            agentID: assignee.id,
            nowUnixMs: wake.createdAtUnixMs + 1
        )
        let delivery = try XCTUnwrap(claimedDelivery)
        let provider = try await LocalAgentRelayMCPServer(
            service: service,
            now: { wake.createdAtUnixMs + 2 }
        ).connect(context: try .init(
            ownerUserID: "alice",
            projectID: assigneeDirect.projectID,
            roomID: assigneeDirect.id,
            agentID: assignee.id,
            deliveryID: delivery.id,
            triggerMessageID: delivery.messageID,
            rootMessageID: delivery.rootMessageID,
            runID: "private-source-routing-run",
            hopCount: delivery.hopCount
        ))
        try await activateProductSkill("chatos-todo-planning", on: provider)

        let listed = try await provider.execute(.init(
            id: "list-private-source-todo",
            name: LocalAgentChatToolProvider.todoListToolName,
            arguments: "{}"
        ))
        let listedJSON = try XCTUnwrap(
            try JSONSerialization.jsonObject(with: Data(listed.content.utf8)) as? [[String: Any]]
        )
        let sourceJSON = try XCTUnwrap(
            (listedJSON.first?["sources"] as? [[String: Any]])?.first
        )
        XCTAssertNil(sourceJSON["conversation_ref"])
        let messageReference = try XCTUnwrap(sourceJSON["message_ref"] as? String)
        let document = try await provider.execute(.init(
            id: "create-private-source-report",
            name: LocalAgentChatToolProvider.createDocumentToolName,
            arguments: try toolArguments([
                "name": "acceptance-report.md",
                "title": "验收报告",
                "markdown": "# 验收结果\n\n全部通过。",
            ])
        ))
        let documentJSON = try XCTUnwrap(
            try JSONSerialization.jsonObject(with: Data(document.content.utf8)) as? [String: Any]
        )
        let documentReference = try XCTUnwrap(documentJSON["document_ref"] as? String)
        let privateMessageCount = try await store.listMessages(
            ownerUserID: "alice",
            roomID: managerDirect.id,
            limit: 20
        ).count
        let inaccessible = try await provider.execute(.init(
            id: "report-to-private-source",
            name: LocalAgentChatToolProvider.sendMessageToolName,
            arguments: try toolArguments([
                "reply_to_message_ref": messageReference,
                "content": "验收已经完成。",
                "document_refs": [documentReference],
            ])
        ))
        XCTAssertTrue(inaccessible.isError)
        XCTAssertTrue(
            inaccessible.content.contains(#""code":"target_conversation_not_accessible""#)
        )
        XCTAssertTrue(
            inaccessible.content.contains(#""next_tool":"agent_workspace_snapshot""#)
        )
        XCTAssertTrue(inaccessible.content.contains("不要把路由失败升级为整轮阻塞"))
        let unchangedPrivateMessageCount = try await store.listMessages(
            ownerUserID: "alice",
            roomID: managerDirect.id,
            limit: 20
        ).count
        XCTAssertEqual(unchangedPrivateMessageCount, privateMessageCount)

        let workspace = try await provider.execute(.init(
            id: "workspace-after-private-source",
            name: LocalAgentChatToolProvider.workspaceSnapshotToolName,
            arguments: "{}"
        ))
        let workspaceJSON = try XCTUnwrap(
            try JSONSerialization.jsonObject(with: Data(workspace.content.utf8)) as? [String: Any]
        )
        let teamJSON = try XCTUnwrap(
            (workspaceJSON["teams"] as? [[String: Any]])?.first(where: {
                ($0["name"] as? String) == "交付团队"
            })
        )
        let teamReference = try XCTUnwrap(teamJSON["team_ref"] as? String)
        let managerReference = try XCTUnwrap(
            (teamJSON["members"] as? [[String: Any]])?.first(where: {
                ($0["is_project_manager"] as? Bool) == true
            })?["agent_ref"] as? String
        )
        let teamReport = try await provider.execute(.init(
            id: "report-to-team-after-private-source",
            name: LocalAgentChatToolProvider.sendMessageToolName,
            arguments: try toolArguments([
                "team_ref": teamReference,
                "content": "验收已经完成。",
                "document_refs": [documentReference],
                "mention_agent_refs": [managerReference],
            ])
        ))
        XCTAssertFalse(teamReport.isError)
        let teamMessages = try await store.listMessages(
            ownerUserID: "alice",
            roomID: team.id,
            limit: 20
        )
        XCTAssertEqual(teamMessages.last?.content, "验收已经完成。")
        XCTAssertEqual(teamMessages.last?.attachmentItems.map(\.name), ["acceptance-report.md"])
    }
}
