import ChatOSAgentRuntime
@testable import ChatOSConnector
import ChatOSCore
import Foundation
import XCTest

extension PostgresAgentGroupChatStoreTests {
    func testPrivateComputerReadFollowsSelectionAndRevocationAcrossMessages() async throws {
        guard ProcessInfo.processInfo.environment["CHATOS_CODE_READ_WORKER_PATH"] != nil else {
            throw XCTSkip("Set CHATOS_CODE_READ_WORKER_PATH to the built Code Read Worker")
        }
        let url = databaseURL()
        let root = url.deletingLastPathComponent()
        defer { try? FileManager.default.removeItem(at: root) }
        let otherRoot = ProcessInfo.processInfo.environment["CHATOS_TEST_SECOND_VOLUME_ROOT"]
            .map { URL(fileURLWithPath: $0, isDirectory: true) } ?? FileManager.default.temporaryDirectory
        let folder = otherRoot.appendingPathComponent("drive test " + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let outside = folder.appendingPathComponent("我的文档.txt")
        try "first line\nOutsideMarker\nlast line".write(to: outside, atomically: true, encoding: .utf8)
        let workspace = root.appendingPathComponent("Workspace")
        let projectDir = workspace.appendingPathComponent("Selected")
        try FileManager.default.createDirectory(at: projectDir, withIntermediateDirectories: true)
        try "InsideMarker".write(to: projectDir.appendingPathComponent("inside.txt"), atomically: true, encoding: .utf8)
        try FileManager.default.createSymbolicLink(at: projectDir.appendingPathComponent("link.txt"), withDestinationURL: outside)
        let owner = "alice"
        let service = NativeAgentGroupChatService(databaseURL: url)
        let store = try await service.store()
        func connector(for user: String) throws -> NativeLocalConnectorService {
            let stateURL = root.appendingPathComponent(user + ".json")
            var state = NativeConnectorPersistentState.empty
            state.user = .init(id: user, username: user, displayName: nil, role: "user")
            state.deviceID = "device"
            state.workspaces = [.init(id: "ws", alias: "Workspace", absoluteRoot: workspace.path, fingerprint: "test")]
            try NativeConnectorStateStore(stateURL: stateURL).save(state)
            return try NativeLocalConnectorService(
                configuration: .init(gatewayBaseURL: URL(string: "http://127.0.0.1:1")!, stateURL: stateURL),
                ticketProvider: NoNetworkTicketProvider()
            )
        }
        let local = try connector(for: owner)
        let projects = NativeLocalProjectsService(connector: local, databaseURL: root.appendingPathComponent("projects.pgstore"))
        let selected = try await projects.create(ownerUserID: owner, draft: .init(
            name: "Selected", workspaceID: "ws", relativeRoot: "Selected"
        ))
        let assemble = LocalAgentGroupChatScheduler.additionalProviders(
            agentGroupChatService: service, localProjectsService: projects, localConnectorService: local,
            notepadService: .init(host: nil), directProjectTasks: nil
        )
        let permission = LocalAgentPermission.computerFileReadWrite
        func draft(_ enabled: Bool) -> LocalAgentProfileDraft {
            .init(name: "Coordinator", rolePrompt: "Help", modelConfigID: "model",
                  defaultSkillIDs: [permission], permissionIDs: enabled ? [permission] : [])
        }
        let agent = try await store.createAgent(ownerUserID: owner, draft: draft(false))
        let room = try await store.openHumanAgentDirect(ownerUserID: owner, agentID: agent.id)
        let members = try await store.listMembers(ownerUserID: owner, roomID: room.id)
        let member = try XCTUnwrap(members.first)
        let choice = ProjectAgentMessageProject(id: selected.id, name: selected.name)
        let initial = AgentToolVisibility(names: LocalAgentCommunicationToolDisclosure.coreNames)
        let read = AgentToolCall(id: "read", name: "local_read_file_range", arguments: try toolArguments([
            "path": outside.path, "start_line": 2, "end_line": 2
        ]))
        let names = ["local_list_dir", "local_find_files", "local_search_text", "local_read_file_range"]
        for (turn, selection) in [[], [], [choice], []].enumerated() {
            let enabled = turn > 0
            let profile = try await store.updateAgentProfile(ownerUserID: owner, agentID: agent.id, draft: draft(enabled))
            let post = try await store.postMessage(ownerUserID: owner, roomID: room.id, draft: .init(
                senderKind: .human, senderID: owner, content: "找文件并读取第二行", selectedProjects: selection
            ))
            let now = post.message.createdAtUnixMs + 1
            let claim = try await store.claimNextDelivery(ownerUserID: owner, agentID: agent.id, nowUnixMs: now)
            let delivery = try XCTUnwrap(claim)
            let id = UUID()
            func context(_ selected: [ProjectAgentMessageProject]?) throws -> LocalAgentChatRunContext {
                try .init(ownerUserID: owner, projectID: room.projectID, roomID: room.id, agentID: agent.id,
                          deliveryID: delivery.id, triggerMessageID: delivery.messageID, rootMessageID: delivery.rootMessageID,
                          runID: id.uuidString.lowercased(), hopCount: 0, selectedProjects: selected)
            }
            let run = try context(selection)
            var checkpoint = AgentRunCheckpoint(scope: LocalAgentGroupChatRun.runtimeScope(for: run), messages: [])
            checkpoint.id = id
            checkpoint.toolVisibility = initial
            try await store.saveRun(.init(id: id, context: run, modelConfigID: "model", policy: .init(),
                                          checkpoint: checkpoint, createdAtUnixMs: now, updatedAtUnixMs: now))
            let skills = ProductToolSkillSession()
            let providers = try await assemble(profile, member, run, skills)
            let relay = try await LocalAgentRelayMCPServer(service: service).connect(
                context: run, progressiveCommunication: true, productSkillSession: skills
            )
            let registry = try await AgentToolProviderRegistry(providers: [relay] + providers)
            let files = registry.definitions.filter { $0.providerID == ProductToolProviderID.computerFiles }
            XCTAssertEqual(Set(files.map(\.name)), enabled && selection.isEmpty ? Set(names) : [])
            XCTAssertTrue(files.allSatisfy { $0.effect == .readOnly })
            XCTAssertEqual(registry.definitions.contains { $0.name == "read_file_range" }, !selection.isEmpty)
            XCTAssertFalse(registry.definitions.contains { $0.name == "project_catalog" })
            let beforeActivation = try await registry.execute(read)
            XCTAssertTrue(beforeActivation.isError)
            if !selection.isEmpty {
                let forged = LocalAgentDirectComputerFiles(context: try context([]), store: store, connector: local, productSkills: skills)
                let rejected = try await forged.definitions()
                XCTAssertTrue(rejected.isEmpty)
                for path in ["inside.txt", outside.path, "link.txt"] {
                    let output = try await registry.execute(.init(
                        id: "scoped", name: "read_file_range",
                        arguments: try toolArguments(["path": path, "start_line": 1, "end_line": 3])
                    ))
                    XCTAssertEqual(output.content.contains("InsideMarker"), path == "inside.txt", output.content)
                    XCTAssertFalse(output.content.contains("OutsideMarker"))
                }
            } else if enabled {
                let disclosure = try await LocalAgentCommunicationToolDisclosure(registry: registry, chat: relay, saved: initial)
                _ = try await disclosure.restore()
                let open = try await disclosure.execute(.init(
                    id: "open", name: "agent_skill_activate",
                    arguments: try toolArguments(["skill_ref": "product-skill:chatos-computer-files", "tool_names": names])
                ))
                XCTAssertTrue(open.toolVisibility?.names.contains(read.name) == true, open.content)
                let result = try await disclosure.execute(read)
                XCTAssertTrue(result.content.contains("OutsideMarker"), result.content)
                XCTAssertFalse(result.content.contains("first line"))
                let wrongAccount = LocalAgentDirectComputerFiles(
                    context: run, store: store, connector: try connector(for: "bob"), productSkills: skills
                )
                let refused = try await wrongAccount.execute(read)
                XCTAssertTrue(refused.isError)
                let nonDirect = LocalAgentDirectComputerFiles(context: try context(nil), store: store, connector: local, productSkills: skills)
                let background = try await nonDirect.execute(read)
                XCTAssertTrue(background.isError)
                if turn == 1 {
                    for (name, extra) in [("local_list_dir", [:]), ("local_find_files", ["query": "文档"]),
                                          ("local_search_text", ["pattern": "OutsideMarker"])] {
                        var args = extra
                        args["path"] = folder.path
                        let found = try await disclosure.execute(.init(id: name, name: name, arguments: try toolArguments(args)))
                        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(found.content.utf8)) as? [String: Any])
                        let key = name == "local_list_dir" ? "entries" : name == "local_find_files" ? "matches" : "results"
                        let items = try XCTUnwrap(json[key] as? [[String: Any]], found.content)
                        XCTAssertEqual(items.first?["path"] as? String, outside.resolvingSymlinksInPath().path)
                    }
                    let provider = try XCTUnwrap(providers.compactMap { $0 as? LocalAgentDirectComputerFiles }.first)
                    let mutation = try await provider.execute(.init(id: "bad", name: "project_delete_entry_v1", arguments: read.arguments))
                    XCTAssertTrue(mutation.isError)
                    XCTAssertTrue(FileManager.default.fileExists(atPath: outside.path))
                } else {
                    _ = try await store.updateAgentProfile(ownerUserID: owner, agentID: agent.id, draft: draft(false))
                    let revoked = try await disclosure.execute(read)
                    XCTAssertTrue(revoked.isError)
                    XCTAssertFalse(revoked.content.contains("OutsideMarker"))
                }
            }
            _ = try await store.completeManagerCycleDelivery(ownerUserID: owner, deliveryID: delivery.id, agentID: agent.id,
                                                           readThroughMessageIDsByRoom: [room.id: post.message.id], nowUnixMs: now)
            let expired = try await registry.execute(read)
            XCTAssertTrue(expired.isError)
        }
    }
}
