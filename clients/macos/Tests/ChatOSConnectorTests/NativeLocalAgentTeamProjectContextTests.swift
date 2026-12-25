@testable import ChatOSConnector
import ChatOSCodeReadWorkerClient
import ChatOSCodeReadWorkerProtocol
import ChatOSCore
import Foundation
import XCTest

final class NativeLocalAgentTeamProjectContextTests: XCTestCase {
    func testTeamExecutorReadsAndWritesBoundProjectWithoutConversationResource() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("team-project-context-\(UUID().uuidString)", isDirectory: true)
        let projectRoot = root.appendingPathComponent("repo", isDirectory: true)
        try FileManager.default.createDirectory(at: projectRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let stateURL = root.appendingPathComponent("connector-state.json")
        var state = NativeConnectorPersistentState.empty
        state.user = .init(id: "user-1", username: "user", displayName: nil, role: "user")
        state.deviceID = "device-1"
        state.workspaces = [.init(
            id: "workspace-1",
            alias: "workspace",
            absoluteRoot: root.path,
            fingerprint: "fingerprint-1"
        )]
        try NativeConnectorStateStore(stateURL: stateURL).save(state)
        let connector = try NativeLocalConnectorService(
            configuration: .init(
                gatewayBaseURL: URL(string: "http://127.0.0.1:1")!,
                stateURL: stateURL
            ),
            ticketProvider: TeamProjectTicketProvider()
        )
        let projects = NativeLocalProjectsService(
            connector: connector,
            databaseURL: root.appendingPathComponent("projects.pgstore")
        )
        let project = try await projects.create(
            ownerUserID: "user-1",
            draft: .init(
                name: "Team Project",
                workspaceID: "workspace-1",
                relativeRoot: "repo"
            )
        )
        let fixture = try await TeamExecutionFixture(root: root, projectID: project.id)
        let host = TeamProjectContextHostStub(fixture: fixture)
        let executor = NativeLocalAgentProjectToolExecutor(
            host: host,
            projects: projects,
            connector: connector,
            groupChat: fixture.chat,
            codeReadWorker: TeamProjectCodeReadWorker(expectedRoot: projectRoot)
        )

        let listed = try await executor.execute(
            ownerUserID: "user-1",
            invocation: Self.invocation(
                toolName: "list_dir",
                arguments: .object(["path": .string(".")])
            )
        )
        guard case let .object(listResult) = listed,
              case let .array(entries)? = listResult["entries"] else {
            return XCTFail("team project list_dir returned an invalid result")
        }
        XCTAssertTrue(entries.isEmpty)

        let opened = try await executor.execute(
            ownerUserID: "user-1",
            invocation: Self.invocation(toolName: "open_edit_session", arguments: .object([:]))
        )
        guard case let .object(openResult) = opened,
              case let .object(editResult)? = openResult["result"],
              case let .string(editID)? = editResult["session_id"] else {
            return XCTFail("team project edit session did not open")
        }
        _ = try await executor.execute(
            ownerUserID: "user-1",
            invocation: Self.invocation(
                toolName: "stage_edit_batch",
                arguments: .object([
                    "session_id": .string(editID),
                    "operations": .array([.object([
                        "kind": .string("write"),
                        "path": .string("team-result.md"),
                        "content": .string("Team executor can write the project."),
                        "expected_sha256": .null,
                    ])]),
                ])
            )
        )
        _ = try await executor.execute(
            ownerUserID: "user-1",
            invocation: Self.invocation(
                toolName: "commit_edit_session",
                arguments: .object(["session_id": .string(editID)]),
                requiresApproval: true,
                approvalStatus: "approved"
            )
        )

        XCTAssertEqual(
            try String(
                contentsOf: projectRoot.appendingPathComponent("team-result.md"),
                encoding: .utf8
            ),
            "Team executor can write the project."
        )

        let brokerExecutor = NativeLocalAgentProjectToolExecutor(
            host: TeamProjectContextHostStub(fixture: fixture, builtinKinds: ["TerminalController"]),
            projects: projects,
            connector: connector,
            groupChat: fixture.chat
        )
        let discovery = try await brokerExecutor.execute(
            ownerUserID: "user-1",
            invocation: Self.invocation(
                toolName: "capability_search",
                arguments: .object(["query": .string("TerminalController execute_command")])
            )
        )
        guard case let .object(result) = discovery,
              case let .object(content)? = result["content"],
              case let .array(matches)? = content["matches"] else {
            return XCTFail("Built-in capability search returned an invalid result")
        }
        XCTAssertFalse(matches.isEmpty)

        let read = try await brokerExecutor.execute(
            ownerUserID: "user-1",
            invocation: Self.invocation(
                toolName: "execute_command",
                arguments: .object([
                    "command": .string("cat team-result.md; (printf blocked > should-not-exist.txt) 2>/dev/null"),
                    "purpose": .string("Verify the source is readable and write-protected"),
                ]),
                requiresApproval: true,
                approvalStatus: "approved"
            )
        )
        guard case let .object(terminal) = read else { return XCTFail("Expected terminal result") }
        XCTAssertEqual(terminal["stdout"], .string("Team executor can write the project."))
        XCTAssertEqual(terminal["success"], .bool(false))
        XCTAssertFalse(FileManager.default.fileExists(atPath: projectRoot.appendingPathComponent("should-not-exist.txt").path))
    }

    func testTeamExecutorRejectsMismatchedProjectIdentity() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("team-project-identity-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let stateURL = root.appendingPathComponent("connector-state.json")
        var state = NativeConnectorPersistentState.empty
        state.user = .init(id: "user-1", username: "user", displayName: nil, role: "user")
        state.deviceID = "device-1"
        try NativeConnectorStateStore(stateURL: stateURL).save(state)
        let connector = try NativeLocalConnectorService(
            configuration: .init(
                gatewayBaseURL: URL(string: "http://127.0.0.1:1")!,
                stateURL: stateURL
            ),
            ticketProvider: TeamProjectTicketProvider()
        )
        let fixture = try await TeamExecutionFixture(root: root, projectID: "project-1")
        let resolver = NativeLocalAgentProjectContextResolver(
            host: TeamProjectContextHostStub(
                fixture: fixture,
                identityProjectID: "other-project"
            ),
            projects: NativeLocalProjectsService(
                connector: connector,
                databaseURL: root.appendingPathComponent("projects.pgstore")
            ),
            connector: connector,
            groupChat: fixture.chat
        )

        do {
            _ = try await resolver.resolve(ownerUserID: "user-1", runID: "run-1")
            XCTFail("mismatched team project identity must be rejected")
        } catch let error as NativeLocalAgentPlatformToolError {
            XCTAssertEqual(error, .invalidRunContext)
        }
    }

    private static func invocation(
        toolName: String,
        arguments: LocalAgentJSONValue,
        requiresApproval: Bool = false,
        approvalStatus: String = "not_required"
    ) -> LocalAgentToolInvocationRecord {
        .init(
            invocationID: "invocation-\(toolName)",
            runID: "run-1",
            batchID: "batch-1",
            callID: "call-\(toolName)",
            toolName: toolName,
            executionRoute: "platform",
            arguments: arguments,
            sideEffecting: requiresApproval,
            requiresApproval: requiresApproval,
            approvalStatus: approvalStatus,
            approvalDecidedBy: requiresApproval ? "user" : nil,
            approvalReason: nil,
            approvalDecidedAtUnixMs: requiresApproval ? 1 : nil,
            status: "running",
            result: nil,
            error: nil,
            version: 1,
            claimToken: "claim-token",
            claimUntilUnixMs: 2,
            createdAtUnixMs: 1,
            updatedAtUnixMs: 1
        )
    }
}

private struct TeamProjectCodeReadWorker: CodeReadWorkerExecuting {
    let expectedRoot: URL

    func execute(
        operation: String,
        arguments _: [String: CodeReadWorkerJSONValue],
        projectRoot: URL,
        requestCWD _: String?,
        defaultToolRoot _: String?,
        ripgrepURL _: URL?
    ) async throws -> CodeReadWorkerJSONValue {
        XCTAssertEqual(operation, "list_dir")
        XCTAssertEqual(projectRoot.standardizedFileURL, expectedRoot.standardizedFileURL)
        return .object(["entries": .array([]), "truncated": .bool(false)])
    }
}

private struct TeamProjectTicketProvider: LocalConnectorPairingTicketProviding {
    func issueLocalConnectorPairingTicket() async throws -> String { "unused" }
}

private struct TeamExecutionFixture: Sendable {
    let chat: NativeAgentGroupChatService
    let projectID: String
    let delivery: ProjectAgentDelivery
    let todoID: String

    init(root: URL, projectID: String) async throws {
        self.projectID = projectID
        chat = NativeAgentGroupChatService(databaseURL: root.appendingPathComponent("team.pgstore"))
        let store = try await chat.store()
        let owner = "user-1"
        let agent = try await store.createAgent(
            ownerUserID: owner, draft: .init(name: "Executor", rolePrompt: "Test", modelConfigID: "test")
        )
        let room = try await store.createRoom(
            ownerUserID: owner, projectID: projectID, draft: .init(name: "Team")
        )
        _ = try await store.addMember(
            ownerUserID: owner, roomID: room.id, agentID: agent.id, draft: .init(role: "Executor")
        )
        let source = try await store.postMessage(ownerUserID: owner, roomID: room.id, draft: .init(
            senderKind: .human, senderID: owner, content: "Update the team project"
        )).message
        let todo = try await store.createAgentTodo(
            ownerUserID: owner, agentID: agent.id, requestKey: "team-test",
            draft: .init(title: "Update project", teamRoomID: room.id, sourceRoomID: room.id,
                         sourceMessageID: source.id,
                         executionPlan: .init(builtinCapabilities: [.projectRead, .projectWrite])),
            nowUnixMs: source.createdAtUnixMs + 1
        )
        todoID = todo.id
        _ = try await store.startNextReadyAgentTodo(
            ownerUserID: owner, agentID: agent.id, nowUnixMs: source.createdAtUnixMs + 2
        )
        let claimed = try await store.claimNextDelivery(
            ownerUserID: owner, agentID: agent.id, lane: .executor, nowUnixMs: source.createdAtUnixMs + 3
        )
        delivery = try XCTUnwrap(claimed)
    }
}

private actor TeamProjectContextHostStub: LocalAgentHostClientServicing {
    let fixture: TeamExecutionFixture
    var projectID: String { fixture.projectID }
    let identityProjectID: String
    let builtinKinds: [String]

    init(
        fixture: TeamExecutionFixture, identityProjectID: String? = nil,
        builtinKinds: [String] = ["CodeMaintainerRead", "CodeMaintainerWrite", "TerminalController"]
    ) {
        self.fixture = fixture
        self.identityProjectID = identityProjectID ?? fixture.projectID
        self.builtinKinds = builtinKinds
    }

    func start(ownerUserID: String) async throws {}
    func stop() async {}

    func request(command: Data) async throws -> Data {
        let object = try JSONSerialization.jsonObject(with: command) as? [String: Any]
        switch object?["type"] as? String {
        case "get_run":
            return try response([
                "type": "run",
                "run": [
                    "run_id": "run-1",
                    "owner_user_id": "user-1",
                    "owner_entity_type": "conversation_turn",
                    "owner_entity_id": "turn-1",
                    "profile_key": "task_execution",
                    "capability_policy_revision": "policy-1",
                    "input": [
                        "conversation_id": "agent-team-executor-" + fixture.delivery.id,
                        "project_id": projectID,
                        "owned_paths": [],
                        "tool_options": [
                            "requires_execution": true,
                            "enabled_builtin_kinds": builtinKinds,
                            "plugin_hints": [],
                            "plugin_release_snapshots": [],
                            "external_mcp_config_ids": [],
                        ],
                        "team_executor_context": [
                            "schema_version": 1,
                            "delivery_id": fixture.delivery.id,
                            "todo_id": fixture.todoID,
                            "team_id": fixture.delivery.roomID,
                            "agent_id": fixture.delivery.targetAgentID,
                            "project_id": projectID,
                        ],
                        "agent_execution_context": [
                            "schema_version": 2,
                            "room_id": fixture.delivery.roomID,
                            "agent_id": fixture.delivery.targetAgentID,
                            "project_id": identityProjectID,
                        ],
                    ],
                    "status": "running",
                    "version": 1,
                    "terminal_outcome": NSNull(),
                    "created_at_unix_ms": 1,
                    "updated_at_unix_ms": 1,
                ],
            ])
        case "get_conversation_context":
            return try response([
                "type": "conversation",
                "conversation": [
                    "conversation": [
                        "conversation_id": "agent-team-executor-" + fixture.delivery.id,
                        "owner_user_id": "user-1",
                        "title": "Team Project · Todo",
                        "resource": NSNull(),
                        "version": 1,
                        "created_at_unix_ms": 1,
                        "updated_at_unix_ms": 1,
                    ],
                    "turns": [],
                    "messages": [],
                    "attachments": [],
                ],
            ])
        case "get_run_skill_bundle":
            return try response(["type": "run_skill_bundle", "run_id": "run-1", "bundle": NSNull()])
        case "get_run_skill_activations":
            return try response(["type": "run_skill_activations", "run_id": "run-1", "skill_refs": []])
        case "get_run_capability_disclosures":
            return try response(["type": "run_capability_disclosures", "run_id": "run-1", "disclosures": []])
        default:
            throw CocoaError(.featureUnsupported)
        }
    }

    private func response(_ object: Any) throws -> Data {
        try JSONSerialization.data(withJSONObject: object)
    }
}
