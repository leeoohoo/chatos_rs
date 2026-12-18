import ChatOSAgentRuntime
@testable import ChatOSConnector
import ChatOSCore
import Foundation
import XCTest

extension LocalAgentChatToolProviderTests {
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
}
