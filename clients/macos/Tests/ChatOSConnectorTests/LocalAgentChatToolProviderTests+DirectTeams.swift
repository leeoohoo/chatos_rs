import ChatOSAgentRuntime
@testable import ChatOSConnector
import ChatOSCore
import Foundation
import XCTest

extension LocalAgentChatToolProviderTests {
    func testOnlyReadOnlyHistoryStallCanRetryFromTeamDirectory() throws {
        let id = UUID()
        let context = try LocalAgentChatRunContext(
            ownerUserID: "owner", projectID: "chat", roomID: "direct", agentID: "member",
            deliveryID: "delivery", triggerMessageID: "trigger", rootMessageID: "trigger",
            runID: id.uuidString.lowercased(), hopCount: 0, selectedProjects: []
        )
        let read = AgentToolCall(id: "read", name: "chat_read_messages", arguments: "{}")
        var checkpoint = AgentRunCheckpoint(scope: LocalAgentGroupChatRun.runtimeScope(for: context),
                                             messages: [.init(role: .assistant, toolCalls: [read])])
        checkpoint.id = id
        checkpoint.status = .paused
        checkpoint.modelCalls = 11
        checkpoint.receipts[read.id] = .failure("当前会话引用不可用。请重新查询可读取的会话。")
        checkpoint.toolVisibility = .init(names: [read.name], openedNames: [read.name])
        var run = try LocalAgentGroupChatRun(
            id: id, context: context, modelConfigID: "model", policy: .init(), checkpoint: checkpoint,
            events: [.init(kind: "no_progress", detail: "stalled", modelCalls: 11)], createdAtUnixMs: 1, updatedAtUnixMs: 1
        )
        XCTAssertTrue(run.canRetryHistoryLookup)
        run.checkpoint.pendingCalls = [read]
        XCTAssertFalse(run.canRetryHistoryLookup)
        run.checkpoint.pendingCalls = []
        run.checkpoint.messages.insert(.init(role: .assistant, toolCalls: [
            .init(id: "sent", name: "chat_send_message", arguments: "{}")
        ]), at: 0)
        XCTAssertFalse(run.canRetryHistoryLookup)
    }

    func testPlainChatCanLocateJoinedTeamInviteAgentAndReadOnlyThatTeam() async throws {
        let url = databaseURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let service = NativeAgentGroupChatService(databaseURL: url)
        let store = try await service.store()
        let alice = "alice"
        let coordinator = try await store.createAgent(ownerUserID: alice, draft: .init(
            name: "Coordinator", rolePrompt: "Manage", modelConfigID: "model",
            defaultSkillIDs: LocalAgentPermission.normalized(preserving: [], canManageStaff: true)
        ))
        let author = try await store.createAgent(ownerUserID: alice, draft: .init(
            name: "Author", rolePrompt: "Write", modelConfigID: "model"
        ))
        let direct = try await store.openHumanAgentDirect(ownerUserID: alice, agentID: coordinator.id)
        let team = try await store.createRoom(ownerUserID: alice, projectID: "books", draft: .init(name: "Novel"))
        _ = try await store.createRoom(ownerUserID: alice, projectID: "hidden", draft: .init(name: "Unjoined"))
        _ = try await store.addMember(ownerUserID: alice, roomID: team.id, agentID: coordinator.id, draft: .init(role: "Coord"))
        let post = try await store.postMessage(ownerUserID: alice, roomID: direct.id, draft: .init(
            senderKind: .human, senderID: alice, content: "Invite Author", selectedProjects: []
        ))
        let claim = try await store.claimNextDelivery(ownerUserID: alice, agentID: coordinator.id, nowUnixMs: post.message.createdAtUnixMs + 1)
        let delivery = try XCTUnwrap(claim)
        let context = try LocalAgentChatRunContext(
            ownerUserID: alice, projectID: direct.projectID, roomID: direct.id, agentID: coordinator.id,
            deliveryID: delivery.id, triggerMessageID: post.message.id, rootMessageID: post.message.id,
            runID: "invite", hopCount: 0, selectedProjects: []
        )
        _ = try await store.postMessage(ownerUserID: alice, roomID: team.id, draft: .init(
            senderKind: .human, senderID: alice, content: "Chapter outline", mentionedAgentIDs: [coordinator.id]
        ))
        _ = try await store.postMessage(ownerUserID: alice, roomID: direct.id, draft: .init(
            senderKind: .human, senderID: alice, content: "Private notes", selectedProjects: [.init(id: "books", name: "Books")]
        ))
        let provider = try await LocalAgentRelayMCPServer(service: service).connect(context: context, progressiveCommunication: true)
        let registry = try await AgentToolProviderRegistry(providers: [provider])
        let disclosure = try await LocalAgentCommunicationToolDisclosure(
            registry: registry, chat: provider, saved: .init(names: LocalAgentCommunicationToolDisclosure.coreNames)
        )
        _ = try await disclosure.restore()
        let activate = AgentToolCall(id: "context", name: "agent_skill_activate",
            arguments: #"{"skill_ref":"product-skill:chatos-relay-context","tool_names":["chat_read_messages","agent_workspace_snapshot"]}"#)
        let opened = try await disclosure.execute(activate)
        XCTAssertFalse(opened.isError)
        func dictionary(_ result: AgentToolOutcome) throws -> [String: Any] {
            try XCTUnwrap(JSONSerialization.jsonObject(with: Data(result.content.utf8)) as? [String: Any])
        }
        for i in 1...2 {
            let invalid = try await disclosure.execute(.init(id: "bad-\(i)", name: "chat_read_messages",
                arguments: #"{"scope":"accessible","conversation_ref":"unused","cursor":"unused","before_message_ref":"unused"}"#))
            XCTAssertTrue(invalid.isError)
            XCTAssertTrue(invalid.content.contains("invalid_conversation_ref"))
            XCTAssertTrue(invalid.content.contains("Novel"))
            XCTAssertFalse(invalid.content.contains("Chapter outline"))
            XCTAssertFalse(invalid.content.contains("Unjoined"))
            if i == 2 {
                XCTAssertFalse(invalid.toolVisibility?.names.contains("chat_read_messages") == true)
                XCTAssertTrue(invalid.toolVisibility?.names.contains("agent_workspace_snapshot") == true)
            }
        }
        let restored = try await LocalAgentCommunicationToolDisclosure(
            registry: registry, chat: provider, saved: try XCTUnwrap(opened.toolVisibility)
        )
        let fresh = try await restored.restore(refreshHistory: true)
        XCTAssertEqual(fresh.names, ["agent_workspace_snapshot"])
        let newSnapshot = try await restored.execute(.init(id: "fresh", name: "agent_workspace_snapshot", arguments: "{}"))
        XCTAssertTrue(newSnapshot.toolVisibility?.names.contains("chat_read_messages") == true)
        let result = try await disclosure.execute(.init(id: "snapshot", name: "agent_workspace_snapshot", arguments: "{}"))
        XCTAssertTrue(result.toolVisibility?.names.contains("chat_read_messages") == true)
        let snapshot = try dictionary(result)
        XCTAssertEqual(snapshot["team_scope"] as? String, "joined_teams")
        let teams = try XCTUnwrap(snapshot["teams"] as? [[String: Any]])
        XCTAssertEqual(teams.count, 1)
        let joined = try XCTUnwrap(teams.first)
        XCTAssertEqual(joined["name"] as? String, "Novel")
        XCTAssertEqual(joined["is_current_agent_member"] as? Bool, true)
        let reference = try XCTUnwrap(joined["conversation_ref"] as? String)
        let args = try toolArguments(["conversation_ref": reference, "before_message_ref": " ", "cursor": " "])
        let read = try await disclosure.execute(.init(id: "read", name: "chat_read_messages", arguments: args))
        XCTAssertFalse(read.isError, read.content)
        XCTAssertTrue(read.content.contains("Chapter outline"))
        XCTAssertFalse(read.content.contains("Private notes"))
        let broad = try await disclosure.execute(.init(id: "broad", name: "chat_read_messages", arguments: #"{"scope":"accessible"}"#))
        XCTAssertFalse(broad.content.contains("Chapter outline"))
        XCTAssertFalse(broad.content.contains("Private notes"))
        let scoped = try LocalAgentChatRunContext(ownerUserID: alice, projectID: direct.projectID,
            roomID: direct.id, agentID: coordinator.id, deliveryID: delivery.id, triggerMessageID: post.message.id,
            rootMessageID: post.message.id, runID: "other", hopCount: 0, selectedProjects: [.init(id: "other", name: "Other")])
        let denied = try await store.agentHistory(context: scoped, roomID: team.id, limit: 20)
        XCTAssertTrue(denied.isEmpty)
        let agents = try XCTUnwrap(snapshot["agents"] as? [[String: Any]])
        let target = try XCTUnwrap(agents.first { $0["name"] as? String == author.draft.name }?["agent_ref"] as? String)
        let teamRef = try XCTUnwrap(joined["team_ref"] as? String)
        try await activateProductSkill("chatos-agent-staffing", on: provider)
        let invitation = try await provider.execute(.init(id: "invite-author", name: "agent_propose_existing_member",
            arguments: try toolArguments(["team_ref": teamRef, "target_agent_ref": target, "role": "Writer"])))
        XCTAssertFalse(invitation.isError, invitation.content)
        let members = try await store.listMembers(ownerUserID: alice, roomID: team.id)
        XCTAssertEqual(Set(members.map(\.agentID)), [coordinator.id, author.id])
        try await store.execute("UPDATE project_agent_room_members SET status='removed' WHERE room_id=? AND agent_id=?",
                                [.text(team.id), .text(coordinator.id)])
        let revoked = try await disclosure.execute(.init(id: "revoked", name: "chat_read_messages", arguments: args))
        XCTAssertTrue(revoked.isError)
        XCTAssertFalse(revoked.content.contains("Chapter outline"))
    }
}
