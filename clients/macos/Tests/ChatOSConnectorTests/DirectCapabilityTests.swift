import ChatOSAgentRuntime
@testable import ChatOSConnector
import ChatOSCore
import Foundation
import XCTest

final class DirectCapabilityTests: XCTestCase {
    func testRoleContextDropsOnlyLegacyHiringFacts() {
        let rule = "只做用户交办的工作。"
        let boundary = "不要自行开工或假定已加入任何群。"
        let prompt = rule + "目前用户只要求再增加一名全栈开发工程师，尚未指定项目或具体开发任务；" + boundary
        XCTAssertEqual(LocalAgentRoleContext.current(prompt), rule + boundary)
        XCTAssertEqual(LocalAgentRoleContext.current(rule + "尚未指定项目时先核对范围。"), rule + "尚未指定项目时先核对范围。")
    }

    func testDiscoveryActivationPrivacyAndRevocationWithoutProjectOrPlugin() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let chat = NativeAgentGroupChatService(databaseURL: folder.appendingPathComponent("chat.db"))
        let store = try await chat.store()
        let owner = "user-1"
        func draft(_ grants: [String]) -> LocalAgentProfileDraft {
            .init(name: "Agent", rolePrompt: "用中文回复", modelConfigID: "model", permissionIDs: grants)
        }
        let profile = try await store.createAgent(ownerUserID: owner, draft: draft([]))
        let room = try await store.openHumanAgentDirect(ownerUserID: owner, agentID: profile.id)
        let post = try await store.postMessage(ownerUserID: owner, roomID: room.id, draft: .init(
            senderKind: .human, senderID: owner, content: "看看我的记事本", selectedProjects: []
        ))
        let pending = try await store.claimNextDelivery(ownerUserID: owner, agentID: profile.id, nowUnixMs: 100)
        let delivery = try XCTUnwrap(pending)
        let id = UUID()
        func context(_ projects: [ProjectAgentMessageProject]?) throws -> LocalAgentChatRunContext {
            try .init(ownerUserID: owner, projectID: room.projectID, roomID: room.id, agentID: profile.id,
                      deliveryID: delivery.id, triggerMessageID: post.message.id, rootMessageID: post.message.id,
                      runID: id.uuidString.lowercased(), hopCount: 0, selectedProjects: projects)
        }
        let messages = try LocalAgentGroupChatScheduler.initialMessages(
            profile: profile, delivery: delivery,
            communicationSkill: LocalAgentCompactCommunicationSkill.snapshot(language: .english, audience: .manager),
            builtinCapabilities: [], directProjects: []
        )
        XCTAssertTrue(messages[0].content.contains("用中文回复"))
        XCTAssertTrue(messages[0].content.contains(LocalAgentPromptCatalog.render(.autonomy)))
        XCTAssertTrue(messages[0].content.contains(LocalAgentPromptCatalog.render(.direct, values: ["inbox_tool": "chat_read_inbox"])))
        let direct = try context([])
        var checkpoint = AgentRunCheckpoint(scope: LocalAgentGroupChatRun.runtimeScope(for: direct), messages: [])
        checkpoint.id = id
        let initial = AgentToolVisibility(names: LocalAgentCommunicationToolDisclosure.coreNames)
        checkpoint.toolVisibility = initial
        try await store.saveRun(.init(id: id, context: direct, modelConfigID: "model", policy: .init(),
                                      checkpoint: checkpoint, createdAtUnixMs: 100, updatedAtUnixMs: 100))
        let host = NotepadHostStub()
        let service = NativeLocalAgentNotepadService(host: host)
        await service.configure(ownerUserID: owner)
        let skills = ProductToolSkillSession()
        let provider = LocalAgentDirectNotepadTools(context: direct, store: store, service: service, productSkills: skills)
        let relay = try await LocalAgentRelayMCPServer(service: chat).connect(
            context: direct, progressiveCommunication: true, productSkillSession: skills
        )
        func session(_ visibility: AgentToolVisibility) async throws -> LocalAgentCommunicationToolDisclosure {
            let registry = try await AgentToolProviderRegistry(providers: [relay, provider, LocalAgentBuiltinSearchProvider()])
            let result = try await LocalAgentCommunicationToolDisclosure(registry: registry, chat: relay, saved: visibility)
            _ = try await result.restore()
            return result
        }
        let denied = try await session(initial)
        func search(_ query: String) -> AgentToolCall {
            .init(id: UUID().uuidString, name: "capability_search", arguments: #"{"query":"\#(query)"}"#)
        }
        let miss = try await denied.execute(search("zzzzzz"))
        XCTAssertTrue(miss.content.contains("no_match"))
        for term in ["看记事本", "日记", "笔记", "diary", "notepad"] {
            let match = try await denied.execute(search(term))
            XCTAssertTrue(match.content.contains("permission_required"), match.content)
            XCTAssertTrue(match.content.contains("notepad_read_note"))
            XCTAssertFalse(match.content.contains("note-1"))
        }
        let activate = AgentToolCall(id: "open", name: "agent_skill_activate",
            arguments: #"{"skill_ref":"product-skill:chatos-notepad","tool_names":["notepad_read_note"]}"#)
        let unavailable = try await denied.execute(activate)
        XCTAssertTrue(unavailable.isError)
        let read = AgentToolCall(id: "read", name: "notepad_read_note", arguments: #"{"id":"note-1"}"#)
        let write = AgentToolCall(id: "edit", name: "notepad_update_note",
            arguments: #"{"id":"note-1","version":1,"content":"new"}"#)
        let readOnly = [LocalAgentPermission.privateNoteRead]
        _ = try await store.updateAgentProfile(ownerUserID: owner, agentID: profile.id, draft: draft(readOnly))
        let privateChat = try await session(initial)
        let open = try await privateChat.execute(activate)
        XCTAssertTrue(open.toolVisibility?.names.contains(read.name) == true, open.content)
        let note = try await privateChat.execute(read)
        XCTAssertTrue(note.content.contains("body"), note.content)
        XCTAssertFalse(note.content.contains(".md"))
        let visibility = try XCTUnwrap(note.toolVisibility)
        XCTAssertEqual(visibility.containsPrivateNotes, true)
        let restored = try await session(JSONDecoder().decode(AgentToolVisibility.self, from: JSONEncoder().encode(visibility)))
        let crossRoom = try await restored.execute(.init(id: "send", name: "chat_send_message",
            arguments: #"{"team_ref":"other","content":"body"}"#))
        XCTAssertTrue(crossRoom.isError)
        XCTAssertTrue(crossRoom.content.contains("Private Notepad"))
        let refused = try await provider.execute(write)
        XCTAssertTrue(refused.isError)
        let nonPrivate = LocalAgentDirectNotepadTools(context: try context(nil), store: store,
                                                      service: service, productSkills: skills)
        let nonPrivateTools = try await nonPrivate.definitions()
        XCTAssertTrue(nonPrivateTools.isEmpty)
        let writable = readOnly + [LocalAgentPermission.privateNoteWrite]
        _ = try await store.updateAgentProfile(ownerUserID: owner, agentID: profile.id, draft: draft(writable))
        let updated = try await provider.execute(write)
        XCTAssertTrue(updated.content.contains("updated"))
        let command = try await host.lastCommand()
        XCTAssertEqual(command.ownerUserID, owner)
        XCTAssertEqual(command.expectedVersion, 1)
        let stale = try await provider.execute(write)
        XCTAssertTrue(stale.isError)
        XCTAssertTrue(stale.content.contains("conflict"))
        await service.configure(ownerUserID: "another-owner")
        let wrongOwner = try await provider.execute(read)
        XCTAssertTrue(wrongOwner.isError)
        await service.configure(ownerUserID: owner)
        _ = try await store.updateAgentProfile(ownerUserID: owner, agentID: profile.id, draft: draft([]))
        let revoked = try await restored.execute(read)
        XCTAssertTrue(revoked.isError)
        XCTAssertFalse(revoked.content.contains("body"))
        let inbox = try await restored.execute(.init(id: "inbox", name: "chat_read_inbox", arguments: "{}"))
        XCTAssertFalse(inbox.isError, inbox.content)
        let finish = try await restored.execute(.init(id: "done", name: "agent_cycle_complete",
            arguments: #"{"request_report":{"state":"in_progress","evidence":"private body"}}"#))
        XCTAssertFalse(finish.isError, finish.content)
        XCTAssertFalse(finish.content.contains("private body"))
        let reports = try await store.previousRequestReports(direct, messageIDs: [post.message.id])
        XCTAssertTrue(reports.isEmpty)
    }

    func testBilingualGuidanceIsIndependentOfMessageLanguage() throws {
        XCTAssertEqual(ChatOSLanguage(promptLanguage: nil), .english)
        XCTAssertEqual(ChatOSLanguage(promptLanguage: "invalid"), .english)
        for language in ChatOSLanguage.allCases {
            let voice = LocalAgentPromptCatalog.render(
                .voice, language: language, values: ["agent_name": "Sam", "role_prompt": "角色"]
            )
            XCTAssertTrue(voice.contains("<AGENT>"))
            XCTAssertTrue(voice.contains("角色"))
        }
    }
}
