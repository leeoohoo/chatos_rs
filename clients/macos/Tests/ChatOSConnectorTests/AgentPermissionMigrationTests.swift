@testable import ChatOSConnector
import ChatOSCore
import Foundation
import XCTest

extension PostgresAgentGroupChatStoreTests {
    func testVersionElevenUpgradeAddsReportsWithoutReplayingMessages() async throws {
        let url = databaseURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let original = try PostgresAgentGroupChatStore(databaseURL: url)
        let agent = try await original.createAgent(ownerUserID: "alice", draft: .init(name: "Test", rolePrompt: "Review", modelConfigID: "model"))
        let room = try await original.openHumanAgentDirect(ownerUserID: "alice", agentID: agent.id)
        let post = try await original.postMessage(ownerUserID: "alice", roomID: room.id, draft: .init(
            senderKind: .human, senderID: "alice", content: "Check", selectedProjects: []
        ))
        let db = try AgentGroupChatDatabase.open(at: url)
        try db.run("""
            ALTER TABLE project_agent_deliveries DROP COLUMN request_report_json, DROP COLUMN request_report_message_id;
            UPDATE desktop_components SET version = 11 WHERE component = 'agent_group_chat'
            """)
        _ = try AgentGroupChatDatabase.open(at: url)
        _ = try AgentGroupChatDatabase.open(at: url)
        let rows = try db.run("SELECT id, status, request_report_json, request_report_message_id FROM project_agent_deliveries")
        XCTAssertEqual(rows.count, 1)
        XCTAssertEqual(rows.first?.text(0), post.deliveries.first?.id)
        XCTAssertEqual(rows.first?.text(1), "pending")
        XCTAssertNil(rows.first?.text(2))
        XCTAssertNil(rows.first?.text(3))
    }

    func testVersionEightUpgradePreservesActiveTaskAndAcceptsLateContinuation() async throws {
        let url = databaseURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let db = try AgentGroupChatDatabase.open(at: url)
        try db.run("""
            ALTER TABLE local_agent_direct_task_dispatches
              DROP COLUMN continuation_message_id, DROP COLUMN continuation_note, DROP COLUMN continuation_version,
              DROP COLUMN pending_resume;
            INSERT INTO local_agent_direct_task_dispatches
              (owner_user_id, graph_id, request_json, published_status, published_task_version, progress_cursor)
              VALUES ('alice', 'graph', '{"source":{"triggerMessageID":"original"}}', 'running', 4, 17);
            UPDATE desktop_components SET version = 8 WHERE component = 'agent_group_chat'
            """)
        let store = try PostgresAgentGroupChatStore(databaseURL: url)
        let original = try await store.taskReportingID(owner: "alice", graph: "graph")
        XCTAssertEqual(original, "original")
        try await store.recordDirectTaskPublication(ownerUserID: "alice", graphID: "graph",
            status: "retry_scheduled", version: 3, finished: false, continuationID: "new", continuationNote: "Verify")
        _ = try AgentGroupChatDatabase.open(at: url)
        let rows = try db.run("""
            SELECT published_status, published_task_version, progress_cursor,
                   continuation_message_id, continuation_version, continuation_note
              FROM local_agent_direct_task_dispatches
            """)
        XCTAssertEqual(rows.count, 1)
        XCTAssertEqual(rows.first?.text(0), "running")
        XCTAssertEqual(rows.first?.integer(1), 4)
        XCTAssertEqual(rows.first?.integer(2), 17)
        XCTAssertEqual(rows.first?.text(3), "new")
        XCTAssertEqual(rows.first?.integer(4), 3)
        XCTAssertEqual(rows.first?.text(5), "Verify")
    }

    func testVersionTwoUpgradeAddsResultTriggerWithoutReplayingDeliveries() async throws {
        let url = databaseURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let store = try PostgresAgentGroupChatStore(databaseURL: url)
        let agent = try await store.createAgent(
            ownerUserID: "alice", draft: .init(name: "Agent", rolePrompt: "Review", modelConfigID: "test")
        )
        let room = try await store.openHumanAgentDirect(ownerUserID: "alice", agentID: agent.id)
        let original = try await store.postMessage(ownerUserID: "alice", roomID: room.id, draft: .init(
            senderKind: .human, senderID: "alice", content: "Check", selectedProjects: []
        ))
        let first = try await store.claimNextDelivery(ownerUserID: "alice", agentID: agent.id, nowUnixMs: 1)
        _ = try await store.completeManagerCycleDelivery(
            ownerUserID: "alice", deliveryID: XCTUnwrap(first?.id), agentID: agent.id,
            readThroughMessageIDsByRoom: [room.id: original.message.id], nowUnixMs: 2
        )

        let database = try AgentGroupChatDatabase.open(at: url)
        try database.run("""
            ALTER TABLE project_agent_deliveries DROP CONSTRAINT project_agent_deliveries_trigger_kind_check,
                ADD CONSTRAINT project_agent_deliveries_trigger_kind_check
                CHECK(trigger_kind IN ('mention','default_agent','agent_mention','heartbeat','todo','todo_status'))
            """)
        try database.run("ALTER TABLE project_agent_rooms DROP COLUMN execution_paused")
        try database.run("UPDATE desktop_components SET version = 2 WHERE component = 'agent_group_chat'")
        let insert = """
            INSERT INTO project_agent_deliveries
                (owner_user_id, id, room_id, message_id, root_message_id, target_agent_id,
                 trigger_kind, status, attempt, hop_count, deduplication_key, created_at_unix_ms)
            SELECT owner_user_id, 'wake', room_id, message_id, root_message_id, target_agent_id,
                   'direct_task_result', 'pending', 0, 0, 'wake', 3 FROM project_agent_deliveries
            """
        XCTAssertThrowsError(try database.run(insert))
        _ = try AgentGroupChatDatabase.open(at: url)
        let rows = try database.run("SELECT id, status FROM project_agent_deliveries")
        XCTAssertEqual(rows.count, 1)
        XCTAssertEqual(rows.first?.text(0), first?.id)
        XCTAssertEqual(rows.first?.text(1), "completed")
        try database.run(insert)
        _ = try AgentGroupChatDatabase.open(at: url)
        XCTAssertEqual(try database.run("SELECT count(*) FROM project_agent_deliveries").first?.integer(0), 2)
    }

    func testFailedPermissionMigrationPreservesLegacyStoreForRetry() throws {
        let url = databaseURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let legacy = try DesktopPostgres(at: url, component: "agent_group_chat",
                                         schema: DesktopPostgres.schemaResource("AgentGroupChat"))
        try legacy.run("ALTER TABLE local_agent_profiles DROP COLUMN permission_ids_json")
        try legacy.run("ALTER TABLE project_agent_rooms DROP COLUMN execution_paused")
        try legacy.run("""
            INSERT INTO local_agent_profiles
            (owner_user_id, id, name, description, role_prompt, model_config_id, default_plugin_ids_json,
             default_skill_ids_json, status, created_at_unix_ms, updated_at_unix_ms)
            VALUES ('alice', 'test', 'Agent', '', 'Custom', 'model', '[]', 'invalid', 'active', 1, 1)
            """)
        XCTAssertThrowsError(try AgentGroupChatDatabase.open(at: url))
        let version = "SELECT version FROM desktop_components WHERE component='agent_group_chat'"
        XCTAssertEqual(try legacy.run(version).first?.integer(0), 1)
        XCTAssertTrue(try legacy.run("""
            SELECT 1 FROM information_schema.columns
            WHERE table_schema = current_schema() AND table_name = 'local_agent_profiles'
                AND column_name = 'permission_ids_json'
            """).isEmpty)
        try legacy.run(#"UPDATE local_agent_profiles SET default_skill_ids_json = '["local.project.list"]'"#)
        _ = try AgentGroupChatDatabase.open(at: url)
        XCTAssertEqual(try legacy.run(version).first?.integer(0), 13)
        XCTAssertTrue(try legacy.run("""
            SELECT work_ref, last_progress_id, last_progress_version FROM local_agent_direct_task_dispatches
            """).isEmpty)
        XCTAssertTrue(try legacy.run("SELECT * FROM local_agent_work_messages").isEmpty)
        XCTAssertTrue(try legacy.run("SELECT * FROM local_agent_work_outbox").isEmpty)
        let row = try XCTUnwrap(legacy.run("SELECT default_skill_ids_json, permission_ids_json FROM local_agent_profiles").first)
        XCTAssertEqual(row.text(0), "[]")
        XCTAssertEqual(row.text(1), #"["local.project.list"]"#)
    }

    func testLegacyProfileMigrationSeparatesPermissionsAndPreservesCustomPrompts() async throws {
        let url = databaseURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let oldDefault = "只处理用户和项目团队明确交给你的工作。先通过 Relay MCP 理解当前项目、团队和群聊上下文，再按职责行动并回复；涉及项目创建或人员变更时必须等待 Human 确认。"
        let custom = oldDefault + "保留我的自定义要求。"
        let legacy = try DesktopPostgres(at: url, component: "agent_group_chat",
                                         schema: DesktopPostgres.schemaResource("AgentGroupChat"))
        try legacy.run("ALTER TABLE local_agent_profiles DROP COLUMN permission_ids_json")
        try legacy.run("ALTER TABLE project_agent_rooms DROP COLUMN execution_paused")
        for (owner, prompt, ids) in [
            ("alice", oldDefault, #"["skill.custom","agent.staff.hire","local.project.list","agent.staff.terminate","private.notepad.read"]"#),
            ("bob", custom, #"["builtin.project-steward","skill.other"]"#),
            ("carol", custom, #"["skill.custom"]"#),
        ] {
            try legacy.run("""
                INSERT INTO local_agent_profiles
                (owner_user_id, id, name, description, role_prompt, model_config_id, default_plugin_ids_json,
                 default_skill_ids_json, status, created_at_unix_ms, updated_at_unix_ms)
                VALUES (?, 'shared-id', 'Agent', '', ?, 'model', '["plugin"]', ?, 'active', 1, 1)
                """, [.text(owner), .text(prompt), .text(ids)])
        }
        let store = try PostgresAgentGroupChatStore(databaseURL: url)
        func profile(_ owner: String) async throws -> LocalAgentProfileDraft {
            let agents = try await store.listAgents(ownerUserID: owner)
            return try XCTUnwrap(agents.first?.draft)
        }
        let alice = try await profile("alice")
        XCTAssertEqual(alice.defaultSkillIDs, ["skill.custom"])
        XCTAssertEqual(alice.defaultPluginIDs, ["plugin"])
        XCTAssertEqual(alice.permissionIDs, ["agent.staff.hire", "agent.staff.terminate", "local.project.list", "private.notepad.read"])
        XCTAssertEqual(alice.rolePrompt, LocalAgentPromptCatalog.render(.agentDefaultRole, language: .simplifiedChinese))
        XCTAssertFalse(alice.rolePrompt.contains("等待 Human 确认"))
        let bob = try await profile("bob")
        XCTAssertEqual(bob.rolePrompt, custom)
        XCTAssertEqual(bob.defaultSkillIDs, ["skill.other"])
        XCTAssertEqual(bob.permissionIDs, ["agent.staff.hire", "agent.staff.terminate", "local.project.list"])
        let carol = try await profile("carol")
        XCTAssertTrue(carol.permissionIDs.isEmpty)
        XCTAssertEqual(carol.rolePrompt, custom)

        // Editing membership cannot replace the grants on the reusable profile.
        let room = try await makeRoom(store)
        _ = try await store.addMember(ownerUserID: "alice", roomID: room.id, agentID: "shared-id", draft: .init(role: "Member"))
        let edit = try await store.updateAgentMembership(
            ownerUserID: "alice", roomID: room.id, agentID: "shared-id",
            profileDraft: .init(name: "Renamed", rolePrompt: "Changed", modelConfigID: "model"),
            memberDraft: .init(role: "Coordinator")
        )
        XCTAssertEqual(edit.profile.draft.permissionIDs, alice.permissionIDs)
        // Re-opening a migrated database must not turn a Skill into an authorization.
        _ = try await store.updateAgentProfile(ownerUserID: "alice", agentID: "shared-id", draft: .init(
            name: "Agent", rolePrompt: custom, modelConfigID: "model",
            defaultSkillIDs: ["local.project.list", "agent.staff.hire", "agent.staff.terminate"], permissionIDs: []
        ))
        let reopened = try PostgresAgentGroupChatStore(databaseURL: url)
        let saved = try await reopened.listAgents(ownerUserID: "alice")
        XCTAssertEqual(saved.first?.draft.permissionIDs, [])
        XCTAssertEqual(saved.first?.draft.defaultSkillIDs, ["local.project.list", "agent.staff.hire", "agent.staff.terminate"])
        XCTAssertEqual(saved.first?.draft.rolePrompt, custom)
        XCTAssertEqual(try legacy.run("SELECT version FROM desktop_components WHERE component='agent_group_chat'").first?.integer(0), 13)
    }
}
