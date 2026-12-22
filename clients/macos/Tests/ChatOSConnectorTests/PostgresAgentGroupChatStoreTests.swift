@testable import ChatOSConnector
import ChatOSCore
import ChatOSAgentRuntime
import Foundation
import XCTest

final class PostgresAgentGroupChatStoreTests: XCTestCase {
    struct NoNetworkTicketProvider: LocalConnectorPairingTicketProviding {
        func issueLocalConnectorPairingTicket() async throws -> String {
            throw URLError(.notConnectedToInternet)
        }
    }

    func databaseURL() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("agent-group-chat-\(UUID().uuidString)")
            .appendingPathComponent("group-chat.db")
    }

    func toolArguments(_ value: [String: Any]) throws -> String {
        let data = try JSONSerialization.data(withJSONObject: value, options: [.sortedKeys])
        return try XCTUnwrap(String(data: data, encoding: .utf8))
    }

    func executePostgres(_ databaseURL: URL, sql: String) throws {
        try AgentGroupChatDatabase.open(at: databaseURL).run(sql)
    }

    func postgresInt(_ databaseURL: URL, sql: String) throws -> Int64 {
        try XCTUnwrap(AgentGroupChatDatabase.open(at: databaseURL).run(sql).first?.integer(0))
    }

    func postgresText(_ databaseURL: URL, sql: String) throws -> String {
        try XCTUnwrap(AgentGroupChatDatabase.open(at: databaseURL).run(sql).first?.text(0))
    }

    func testRequirementSurveyCapabilitiesRemainReadableWithoutMutation() async throws {
        let url = databaseURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let store = try PostgresAgentGroupChatStore(databaseURL: url)
        let agent = try await makeAgent(store, name: "兼容旧任务 Agent")
        let room = try await makeRoom(store)
        _ = try await store.addMember(
            ownerUserID: "alice",
            roomID: room.id,
            agentID: agent.id,
            draft: .init(role: "执行者")
        )
        let todo = try await store.createAgentTodo(
            ownerUserID: "alice",
            agentID: agent.id,
            requestKey: "legacy-requirement-survey-capabilities",
            draft: .init(title: "读取旧调研任务", teamRoomID: room.id),
            nowUnixMs: 100
        )
        let legacyPlan = """
        {"builtinCapabilities":["requirement_survey_read","requirement_survey_write"],"plugins":[],"requiresExecution":true,"selectedAtUnixMs":99,"selectionRevision":"local-capability-catalog-v1"}
        """
        try executePostgres(
            url,
            sql: "UPDATE local_agent_todos SET execution_plan_json = '\(legacyPlan)' WHERE id = '\(todo.id)'"
        )

        let loaded = try await store.agentTodo(
            ownerUserID: "alice",
            agentID: agent.id,
            todoID: todo.id
        )

        XCTAssertEqual(
            loaded?.executionPlan.builtinCapabilities,
            [.requirementSurveyRead, .requirementSurveyWrite]
        )
        XCTAssertEqual(loaded?.executionPlan.selectionRevision, "local-capability-catalog-v1")
        XCTAssertEqual(try postgresText(
            url,
            sql: "SELECT execution_plan_json FROM local_agent_todos WHERE id = '\(todo.id)'"
        ), legacyPlan)
    }

    func testUnknownPersistedTodoCapabilityStillFailsStrictly() async throws {
        let url = databaseURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let store = try PostgresAgentGroupChatStore(databaseURL: url)
        let agent = try await makeAgent(store, name: "未知能力 Agent")
        let room = try await makeRoom(store)
        _ = try await store.addMember(
            ownerUserID: "alice",
            roomID: room.id,
            agentID: agent.id,
            draft: .init(role: "执行者")
        )
        let todo = try await store.createAgentTodo(
            ownerUserID: "alice",
            agentID: agent.id,
            requestKey: "unknown-persisted-capability",
            draft: .init(title: "拒绝未知能力", teamRoomID: room.id),
            nowUnixMs: 100
        )
        let unknownPlan = """
        {"builtinCapabilities":["future_untrusted_capability"],"plugins":[],"requiresExecution":true,"selectedAtUnixMs":99,"selectionRevision":"local-capability-catalog-v1"}
        """
        try executePostgres(
            url,
            sql: "UPDATE local_agent_todos SET execution_plan_json = '\(unknownPlan)' WHERE id = '\(todo.id)'"
        )

        do {
            _ = try await store.agentTodo(
                ownerUserID: "alice",
                agentID: agent.id,
                todoID: todo.id
            )
            XCTFail("unknown persisted capabilities must remain a hard failure")
        } catch let error as AgentGroupChatError {
            XCTAssertEqual(error.localizedDescription, "Agent 群聊存储不可用：invalid Agent Todo execution plan")
        }
    }

    func makeAgent(
        _ store: PostgresAgentGroupChatStore,
        owner: String = "alice",
        name: String,
        canManageStaff: Bool = false,
        canAccessLocalProjects: Bool = false
    ) async throws -> LocalAgentProfile {
        try await store.createAgent(
            ownerUserID: owner,
            draft: .init(
                name: name,
                rolePrompt: "你是\(name)，只处理当前项目中明确交给你的工作。",
                modelConfigID: "model-1",
                defaultSkillIDs: LocalAgentPermission.normalized(
                    preserving: [],
                    canManageStaff: canManageStaff,
                    canAccessLocalProjects: canAccessLocalProjects
                )
            )
        )
    }

    func makeRoom(
        _ store: PostgresAgentGroupChatStore,
        owner: String = "alice",
        projectID: String = "project-1"
    ) async throws -> ProjectAgentRoom {
        try await store.createRoom(
            ownerUserID: owner,
            projectID: projectID,
            draft: .init(name: "项目群聊", goal: "协作完成项目")
        )
    }

}
