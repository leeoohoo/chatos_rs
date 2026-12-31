import ChatOSAgentRuntime
@testable import ChatOSConnector
import ChatOSCore
import Foundation
import XCTest

extension PostgresAgentGroupChatStoreTests {
    func testSameNameProjectsAndComposeReferencesUseTheMessageSnapshot() throws {
        let a = ProjectAgentMessageProject(id: "internal-alpha", name: "Website")
        let b = ProjectAgentMessageProject(id: "internal-beta", name: "Website")
        let c = ProjectAgentMessageProject(id: "internal-gamma", name: "Service")
        let selection = [a, b, c]
        XCTAssertNotEqual(a.label(in: selection), b.label(in: selection))
        XCTAssertFalse(a.label(in: selection).contains(a.id))
        XCTAssertEqual(a.label(in: selection), a.label(in: [b, a]))
        XCTAssertEqual(c.label(in: selection), c.name)
        func context(_ project: String) throws -> LocalAgentChatRunContext {
            try .init(ownerUserID: "owner", projectID: project, roomID: "room", agentID: "agent",
                      deliveryID: "d", triggerMessageID: "m", rootMessageID: "m", runID: "r",
                      hopCount: 0, selectedProjects: selection)
        }
        let direct = try context("direct:room")
        XCTAssertNil(try LocalAgentTaskTools.composeProjects([:], context: direct, project: b))
        let explicit = ["compose_read_slots": [1]]
        XCTAssertEqual(try LocalAgentTaskTools.composeProjects(explicit, context: direct, project: b), [a])
        XCTAssertThrowsError(try LocalAgentTaskTools.composeProjects(explicit, context: context("group:room"), project: b))
        for input: [Any] in [[], [2], [1, 1], [0], [4], [true], [1.5]] {
            XCTAssertThrowsError(try LocalAgentTaskTools.composeProjects(["compose_read_slots": input], context: direct, project: b))
        }
    }

    func testProjectScopeFollowsEachMessageInTheSamePrivateChat() async throws {
        let url = databaseURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let store = try PostgresAgentGroupChatStore(databaseURL: url)
        let owner = "alice"
        let agent = try await makeAgent(store, name: "Coordinator", canAccessLocalProjects: true)
        let room = try await store.openHumanAgentDirect(ownerUserID: owner, agentID: agent.id)
        let projects = ["Alpha", "Beta", "Gamma"].map {
            LocalProjectRecord(id: $0, ownerUserID: owner, draft: .init(name: $0, workspaceID: "ws"),
                               createdAtUnixMs: 1, updatedAtUnixMs: 1)
        }
        for names in [[], ["Alpha", "Gamma"], ["Gamma", "Unavailable", "Alpha"], ["Beta"], ["Unavailable"], []] {
            let selection = names.map { ProjectAgentMessageProject(id: $0, name: $0) }
            let post = try await store.postMessage(ownerUserID: owner, roomID: room.id, draft: .init(
                senderKind: .human, senderID: owner, content: "列出项目", selectedProjects: selection
            ))
            let now = post.message.createdAtUnixMs + 1
            let claim = try await store.claimNextDelivery(ownerUserID: owner, agentID: agent.id, nowUnixMs: now)
            let delivery = try XCTUnwrap(claim)
            func provider(_ selected: [ProjectAgentMessageProject]) throws -> LocalAgentProjectToolProvider {
                let context = try LocalAgentChatRunContext(
                    ownerUserID: owner, projectID: room.projectID, roomID: room.id, agentID: agent.id,
                    deliveryID: delivery.id, triggerMessageID: delivery.messageID, rootMessageID: delivery.rootMessageID,
                    runID: UUID().uuidString.lowercased(), hopCount: 0, selectedProjects: selected
                )
                return .init(store: store, projects: projects, context: context)
            }
            let providerForMessage = try provider(selection)
            let result = try await providerForMessage.execute(.init(id: "read", name: "project_catalog", arguments: "{}"))
            let json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(result.content.utf8)) as? [String: Any])
            let records = try XCTUnwrap(json["projects"] as? [[String: Any]])
            let expected = projects.filter { names.isEmpty || names.contains($0.id) }
            XCTAssertEqual(records.compactMap { $0["name"] as? String }, expected.map(\.draft.name))
            for record in records {
                let name = try XCTUnwrap(record["name"] as? String)
                let slot = names.firstIndex(of: name).map { $0 + 1 }
                XCTAssertEqual(record["project_slot"] as? Int, slot)
                if let slot { XCTAssertEqual(record["project_option"] as? String, "existing_\(slot)") }
            }
            if !names.isEmpty {
                let widened = try await provider([]).definitions()
                XCTAssertTrue(widened.isEmpty, "Dropping a message's selection must not restore a broader catalog")
            }
            _ = try await store.completeManagerCycleDelivery(
                ownerUserID: owner, deliveryID: delivery.id, agentID: agent.id,
                readThroughMessageIDsByRoom: [room.id: post.message.id], nowUnixMs: now
            )
            let expired = try await providerForMessage.definitions()
            XCTAssertTrue(expired.isEmpty)
        }
    }

    func testPrivateProjectManagementUsesCurrentSelectionWithOrWithoutFiles() async throws {
        let url = databaseURL()
        let root = url.deletingLastPathComponent()
        defer { try? FileManager.default.removeItem(at: root) }
        let service = NativeAgentGroupChatService(databaseURL: url)
        let store = try await service.store()
        let stateURL = root.appendingPathComponent("connector.json")
        let owner = "alice"
        var state = NativeConnectorPersistentState.empty
        state.user = .init(id: owner, username: owner, displayName: nil, role: "user")
        state.deviceID = "device"
        state.workspaces = [.init(id: "ws", alias: "Workspace", absoluteRoot: root.path, fingerprint: "test")]
        try NativeConnectorStateStore(stateURL: stateURL).save(state)
        let connector = try NativeLocalConnectorService(
            configuration: .init(gatewayBaseURL: URL(string: "http://127.0.0.1:1")!, stateURL: stateURL),
            ticketProvider: NoNetworkTicketProvider()
        )
        let projects = NativeLocalProjectsService(
            connector: connector, databaseURL: root.appendingPathComponent("projects.pgstore"),
            codeReadWorker: ConnectorCoreCodeReadWorker()
        )
        let assemble = LocalAgentGroupChatScheduler.additionalProviders(
            agentGroupChatService: service, localProjectsService: projects, localConnectorService: connector,
            notepadService: .init(host: nil), directProjectTasks: nil
        )
        let first = try await projects.createInDefaultWorkspace(ownerUserID: owner, name: "Alpha")
        let second = try await projects.createInDefaultWorkspace(ownerUserID: owner, name: "Bravo")
        let candidate = try await makeAgent(store, name: "Designer")
        let selection = [ProjectAgentMessageProject(id: second.id, name: second.name)]
        for selected in [selection, []] {
            let agent = try await makeAgent(store, name: "Coordinator", canManageStaff: true, canAccessLocalProjects: true)
            let room = try await store.openHumanAgentDirect(ownerUserID: owner, agentID: agent.id)
            let members = try await store.listMembers(ownerUserID: owner, roomID: room.id)
            let member = try XCTUnwrap(members.first)
            let post = try await store.postMessage(ownerUserID: owner, roomID: room.id, draft: .init(
                senderKind: .human, senderID: owner, content: "查看项目并建群", selectedProjects: selected
            ))
            let claim = try await store.claimNextDelivery(
                ownerUserID: owner, agentID: agent.id, nowUnixMs: post.message.createdAtUnixMs + 1
            )
            let delivery = try XCTUnwrap(claim)
            let context = try LocalAgentChatRunContext(
                ownerUserID: owner, projectID: room.projectID, roomID: room.id, agentID: agent.id,
                deliveryID: delivery.id, triggerMessageID: delivery.messageID, rootMessageID: delivery.rootMessageID,
                runID: UUID().uuidString.lowercased(), hopCount: 0, selectedProjects: post.message.selectedProjects
            )
            let messages = try LocalAgentGroupChatScheduler.initialMessages(
                profile: agent, delivery: delivery,
                communicationSkill: LocalAgentCompactCommunicationSkill.snapshot(language: .simplifiedChinese, audience: .manager),
                builtinCapabilities: [], directProjects: selected
            )
            XCTAssertTrue(messages[0].content.contains("project_catalog"))
            XCTAssertTrue(messages[0].content.contains("无需再次确认") || messages[0].content.contains("不需要逐项再次确认"))
            let skills = ProductToolSkillSession()
            let relay = try await LocalAgentRelayMCPServer(service: service).connect(
                context: context, progressiveCommunication: true, productSkillSession: skills
            )
            let providers = try await assemble(agent, member, context, skills)
            let registry = try await AgentToolProviderRegistry(providers: [relay] + providers)
            let disclosure = try await LocalAgentCommunicationToolDisclosure(
                registry: registry, chat: relay, saved: .init(names: LocalAgentCommunicationToolDisclosure.coreNames)
            )
            _ = try await disclosure.restore()
            let names = Set(registry.definitions.map(\.name))
            XCTAssertTrue(names.contains("agent_propose_member"))
            XCTAssertEqual(names.contains("read_file_range"), !selected.isEmpty)
            XCTAssertEqual(names.contains("team_propose_new_project"), selected.isEmpty)
            XCTAssertEqual(names.contains("team_propose_import_directory"), selected.isEmpty)
            let open = try await disclosure.execute(.init(
                id: "open", name: "agent_skill_activate",
                arguments: #"{"skill_ref":"product-skill:chatos-skill-runtime","tool_names":["project_catalog"]}"#
            ))
            XCTAssertTrue(open.toolVisibility?.names.contains("project_catalog") == true, open.content)
            let catalog = try await disclosure.execute(.init(id: "catalog", name: "project_catalog", arguments: "{}"))
            XCTAssertFalse(catalog.isError, catalog.content)
            XCTAssertEqual(catalog.content.contains("Alpha"), selected.isEmpty)
            XCTAssertTrue(catalog.content.contains("Bravo"))
            XCTAssertFalse(catalog.content.contains(first.id))
            let projectProvider = try XCTUnwrap(providers.compactMap { $0 as? LocalAgentProjectToolProvider }.first)
            let create: AgentToolCall
            if selected.isEmpty {
                XCTAssertTrue(catalog.content.contains(#""total_project_count":2"#))
                create = .init(id: "create", name: "team_propose_new_project",
                               arguments: #"{"project_name":"Charlie","team_name":"New Team"}"#)
            } else {
                XCTAssertTrue(catalog.content.contains(#""total_project_count":1"#))
                XCTAssertTrue(catalog.content.contains("selected_projects"))
                let existing = try XCTUnwrap(registry.definitions.first { $0.name == "team_propose_existing" })
                XCTAssertFalse(String(decoding: existing.schema, as: UTF8.self).contains("Alpha"))
                for name in ["team_propose_new_project", "team_propose_import_directory"] {
                    do {
                        _ = try await projectProvider.execute(.init(id: "forbidden", name: name, arguments: "{}"))
                        XCTFail("Selected projects cannot be expanded by creating or importing another one")
                    } catch AgentGroupChatError.permissionDenied {}
                }
                do {
                    _ = try await store.createTeamProposal(
                        ownerUserID: owner, sourceRoomID: room.id, proposerAgentID: agent.id,
                        sourceDeliveryID: delivery.id, requestKey: "outside",
                        draft: .init(existingProjectID: first.id, teamName: "Outside"), nowUnixMs: 200
                    )
                    XCTFail("The stored message scope must also apply to the durable proposal")
                } catch AgentGroupChatError.permissionDenied {}
                create = .init(id: "create", name: "team_propose_existing",
                               arguments: #"{"project_option":"existing_1","team_name":"Selected Team"}"#)
            }
            let activated = try await disclosure.execute(.init(
                id: "setup", name: "agent_skill_activate",
                arguments: try toolArguments(["skill_ref": "product-skill:chatos-project-team-setup", "tool_names": [create.name]])
            ))
            XCTAssertTrue(activated.toolVisibility?.names.contains(create.name) == true, activated.content)
            let result = try await disclosure.execute(create)
            XCTAssertTrue(result.content.contains(#""status":"approved""#), result.content)
            let proposals = try await store.listTeamProposals(ownerUserID: owner, sourceRoomID: room.id, status: nil)
            XCTAssertEqual(proposals.map(\.status), [.approved])
            let actual = try await store.room(ownerUserID: owner, roomID: XCTUnwrap(proposals.first?.createdRoomID))
            if selected.isEmpty {
                let all = try await projects.registry().list(ownerUserID: owner)
                let newProject = try XCTUnwrap(all.first { $0.draft.name == "Charlie" })
                XCTAssertNotEqual(actual?.projectID, newProject.id)
                XCTAssertTrue(actual?.isGroupChat == true)
                let refreshed = try await projectProvider.execute(.init(id: "verify", name: "project_catalog", arguments: "{}"))
                XCTAssertTrue(refreshed.content.contains("Charlie"))
                XCTAssertTrue(refreshed.content.contains(#""total_project_count":3"#))
            } else {
                XCTAssertNotEqual(actual?.projectID, second.id)
                XCTAssertTrue(actual?.isGroupChat == true)
            }
            let contextTools = try await disclosure.execute(.init(
                id: "context", name: "agent_skill_activate",
                arguments: #"{"skill_ref":"product-skill:chatos-relay-context","tool_names":["agent_workspace_snapshot"]}"#
            ))
            XCTAssertTrue(contextTools.toolVisibility?.names.contains("agent_workspace_snapshot") == true, contextTools.content)
            let snapshot = try await disclosure.execute(.init(id: "snapshot", name: "agent_workspace_snapshot", arguments: "{}"))
            let workspace = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(snapshot.content.utf8)) as? [String: Any])
            XCTAssertEqual(workspace["team_scope"] as? String, selected.isEmpty ? "joined_and_created_teams" : "selected_projects")
            let teams = try XCTUnwrap(workspace["teams"] as? [[String: Any]])
            XCTAssertEqual(teams.count, 1)
            XCTAssertEqual(teams.first?["name"] as? String, actual?.draft.name)
            XCTAssertNil(teams.first?["conversation_ref"])
            let agents = try XCTUnwrap(workspace["agents"] as? [[String: Any]])
            let target = try XCTUnwrap(agents.first { $0["name"] as? String == "Designer" }?["agent_ref"] as? String)
            let team = try XCTUnwrap(teams.first?["team_ref"] as? String)
            let staffing = try await disclosure.execute(.init(
                id: "staff", name: "agent_skill_activate",
                arguments: #"{"skill_ref":"product-skill:chatos-agent-staffing","tool_names":["agent_propose_existing_member"]}"#
            ))
            XCTAssertTrue(staffing.toolVisibility?.names.contains("agent_propose_existing_member") == true, staffing.content)
            let invite = try await disclosure.execute(.init(
                id: "invite", name: "agent_propose_existing_member",
                arguments: try toolArguments(["team_ref": team, "target_agent_ref": target, "role": "Design"])
            ))
            XCTAssertTrue(invite.content.contains(#""status":"approved""#), invite.content)
            let newMembers = try await store.listMembers(ownerUserID: owner, roomID: XCTUnwrap(actual?.id))
            XCTAssertEqual(newMembers.map(\.agentID), [candidate.id])
            let revoked = try await store.updateAgentProfile(ownerUserID: owner, agentID: agent.id, draft: .init(
                name: agent.draft.name, rolePrompt: "Same role", modelConfigID: "model",
                defaultSkillIDs: agent.draft.permissionIDs, permissionIDs: []
            ))
            let after = try await assemble(revoked, member, context, skills)
            XCTAssertFalse(after.contains { $0 is LocalAgentProjectToolProvider })
            let remaining = try await relay.definitions().map(\.name)
            XCTAssertFalse(remaining.contains("agent_propose_member"))
            do {
                _ = try await projectProvider.execute(.init(id: "stale", name: "project_catalog", arguments: "{}"))
                XCTFail("A provider created before revocation must recheck the persisted grant")
            } catch AgentGroupChatError.permissionDenied {}
        }
    }
}

extension PostgresAgentGroupChatStoreTests {
    func testSelectedProjectLimitsTeamAndTodoDiscoveryAndScheduling() async throws {
        let url = databaseURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let service = NativeAgentGroupChatService(databaseURL: url)
        let store = try await service.store()
        let owner = "alice"
        let agent = try await makeAgent(store, name: "Coordinator", canManageStaff: true, canAccessLocalProjects: true)
        for (name, priority) in [("Hidden", 99), ("Selected", 1)] {
            let team = try await store.createRoom(ownerUserID: owner, projectID: name, draft: .init(name: name))
            _ = try await store.addMember(ownerUserID: owner, roomID: team.id, agentID: agent.id, draft: .init(role: "Manager"))
            _ = try await store.setProjectManager(ownerUserID: owner, roomID: team.id, agentID: agent.id)
            _ = try await store.createAgentTodo(
                ownerUserID: owner, agentID: agent.id, requestKey: name,
                draft: .init(title: name + " work", priority: priority, teamRoomID: team.id), nowUnixMs: 100
            )
        }
        let direct = try await store.openHumanAgentDirect(ownerUserID: owner, agentID: agent.id)
        let selection = [ProjectAgentMessageProject(id: "Selected", name: "Selected")]
        let post = try await store.postMessage(ownerUserID: owner, roomID: direct.id, draft: .init(
            senderKind: .human, senderID: owner, content: "查看本项目任务", selectedProjects: selection
        ))
        let claim = try await store.claimNextDelivery(
            ownerUserID: owner, agentID: agent.id, nowUnixMs: post.message.createdAtUnixMs + 1
        )
        let delivery = try XCTUnwrap(claim)
        let context = try LocalAgentChatRunContext(
            ownerUserID: owner, projectID: direct.projectID, roomID: direct.id, agentID: agent.id,
            deliveryID: delivery.id, triggerMessageID: delivery.messageID, rootMessageID: delivery.rootMessageID,
            runID: UUID().uuidString.lowercased(), hopCount: 0, selectedProjects: selection
        )
        let relay = try await LocalAgentRelayMCPServer(service: service).connect(context: context)
        let call = AgentToolCall(id: "check", name: "check", arguments: "{}")
        let results = try await [
            relay.workspaceSnapshot(call), relay.todoExecutionOptions(call), relay.listTodos(call),
            relay.todoScheduleState(call), relay.startNextTodo(call),
        ]
        for result in results {
            XCTAssertTrue(result.content.contains("Selected"), result.content)
            XCTAssertFalse(result.content.contains("Hidden"), result.content)
        }
        let other = try await store.agentTodoScheduleState(ownerUserID: owner, agentID: agent.id, projectIDs: ["Hidden"])
        XCTAssertNil(other.runningTodo)
        XCTAssertEqual(other.readyTodo?.title, "Hidden work")
        let selected = try await store.agentTodoScheduleState(ownerUserID: owner, agentID: agent.id, projectIDs: ["Selected"])
        XCTAssertEqual(selected.runningTodo?.title, "Selected work")
        XCTAssertNil(selected.readyTodo)
    }
}
