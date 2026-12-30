import ChatOSAgentRuntime
@testable import ChatOSConnector
import ChatOSCore
import Foundation
import XCTest

extension LocalAgentChatToolProviderTests {
    func testFiveCreationCallsReuseOneAgentAndExposeVerificationAcrossResume() async throws {
        let url = databaseURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let service = NativeAgentGroupChatService(databaseURL: url)
        let store = try await service.store()
        let manager = try await store.createAgent(ownerUserID: "alice", draft: .init(
            name: "小爱", rolePrompt: "Manage", modelConfigID: "model",
            permissionIDs: LocalAgentPermission.normalized(preserving: [], canManageStaff: true)
        ))
        let room = try await store.openHumanAgentDirect(ownerUserID: "alice", agentID: manager.id)
        let post = try await store.postMessage(ownerUserID: "alice", roomID: room.id, draft: .init(
            senderKind: .human, senderID: "alice", content: "帮我找一个运维吧", selectedProjects: []
        ))
        let claim = try await store.claimNextDelivery(
            ownerUserID: "alice", agentID: manager.id, nowUnixMs: post.message.createdAtUnixMs + 1
        )
        let context = try LocalAgentChatRunContext(
            ownerUserID: "alice", projectID: room.projectID, roomID: room.id, agentID: manager.id,
            deliveryID: XCTUnwrap(claim).id, triggerMessageID: post.message.id, rootMessageID: post.message.id,
            runID: "staffing", hopCount: 0, selectedProjects: []
        )
        func session(_ visibility: AgentToolVisibility) async throws -> LocalAgentCommunicationToolDisclosure {
            let provider = try await LocalAgentRelayMCPServer(service: service).connect(
                context: context, progressiveCommunication: true
            )
            let registry = try await AgentToolProviderRegistry(providers: [provider])
            return try await LocalAgentCommunicationToolDisclosure(registry: registry, chat: provider, saved: visibility)
        }
        let disclosure = try await session(.init(names: LocalAgentCommunicationToolDisclosure.coreNames))
        _ = try await disclosure.restore()
        let opened = try await disclosure.execute(.init(
            id: "open", name: "agent_skill_activate",
            arguments: #"{"skill_ref":"product-skill:chatos-agent-staffing","tool_names":["agent_propose_member"]}"#
        ))
        XCTAssertTrue(opened.toolVisibility?.names.contains("agent_propose_member") == true, opened.content)
        func create(_ id: String, _ name: String = "小维") throws -> AgentToolCall {
            .init(id: id, name: "agent_propose_member", arguments: try toolArguments([
                "name": name, "role": "运维工程师", "role_prompt": "Manage deployments"
            ]))
        }
        let first = try await disclosure.execute(create("call-1"))
        XCTAssertFalse(first.isError, first.content)
        let receipt = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(first.content.utf8)) as? [String: Any])
        let reference = try XCTUnwrap(receipt["agent_ref"] as? String)
        let saved = try XCTUnwrap(first.toolVisibility)
        XCTAssertTrue(saved.names.contains("agent_workspace_snapshot"))
        XCTAssertFalse(saved.names.contains("agent_propose_member"))
        // A batch can already contain multiple calls before the next tool list takes effect.
        for index in 2...5 {
            let replay = try await disclosure.execute(create("call-\(index)"))
            XCTAssertFalse(replay.isError, replay.content)
            XCTAssertFalse(replay.madeProgress)
            XCTAssertTrue(replay.content.contains(#""already_created":true"#))
            XCTAssertTrue(replay.content.contains(reference))
        }
        let proposals = try await store.listAgentProposals(ownerUserID: "alice", roomID: room.id)
        XCTAssertEqual(proposals.count, 1)
        let id = try XCTUnwrap(proposals.first?.createdAgentID)
        XCTAssertFalse(first.content.contains(id))
        XCTAssertTrue(first.content.contains(#""already_created":false"#))
        XCTAssertTrue(first.content.contains(#""next_tool":"agent_workspace_snapshot""#))
        let persisted = try JSONEncoder().encode(saved)
        let resumed = try await session(JSONDecoder().decode(AgentToolVisibility.self, from: persisted))
        let tools = try await resumed.restore()
        XCTAssertTrue(tools.names.contains("agent_workspace_snapshot"))
        XCTAssertFalse(tools.names.contains("agent_propose_member"))
        let snapshot = try await resumed.execute(.init(id: "verify", name: "agent_workspace_snapshot", arguments: "{}"))
        XCTAssertFalse(snapshot.isError, snapshot.content)
        XCTAssertTrue(snapshot.toolVisibility?.names.contains("agent_propose_member") == true)
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(snapshot.content.utf8)) as? [String: Any])
        let agents = try XCTUnwrap(body["agents"] as? [[String: Any]])
        XCTAssertEqual(agents.filter { $0["name"] as? String == "小维" }.count, 1)
        let repeated = try await resumed.execute(create("after-resume"))
        XCTAssertFalse(repeated.isError, repeated.content)
        XCTAssertFalse(repeated.madeProgress)
        _ = try await resumed.execute(.init(id: "verify-again", name: "agent_workspace_snapshot", arguments: "{}"))
        let other = try await resumed.execute(create("other", "小安"))
        XCTAssertTrue(other.madeProgress, other.content)
        let profiles = try await store.listAgents(ownerUserID: "alice")
        XCTAssertEqual(profiles.map(\.draft.name).sorted(), ["小安", "小爱", "小维"].sorted())
        _ = try await store.archiveAgent(ownerUserID: "alice", agentID: id, nowUnixMs: post.message.createdAtUnixMs + 50)
        let archived = try await resumed.execute(create("after-archive"))
        XCTAssertTrue(archived.isError)
        XCTAssertTrue(archived.content.contains("agent_creation_conflict"))
        XCTAssertTrue(archived.content.contains(#""retryable":false"#))
        let remaining = try await store.listAgents(ownerUserID: "alice")
        XCTAssertFalse(remaining.contains { $0.draft.name == "小维" })
    }
}
