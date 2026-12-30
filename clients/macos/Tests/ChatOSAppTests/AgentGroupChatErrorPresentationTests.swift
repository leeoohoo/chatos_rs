import AppKit
import ChatOSAgentRuntime
@testable import ChatOSApp
@testable import ChatOSConnector
import ChatOSCore
import Combine
import Foundation
import SwiftUI
import XCTest

@MainActor
final class AgentGroupChatErrorPresentationTests: XCTestCase {
    func testDirectComposerSwitchesBetweenSendPauseAndResumeWithoutSendingDraft() async throws {
        try await exercisePausedComposer(revise: false)
    }

    func testPausedComposerReplacesPendingInstructionBeforeReleasingRoom() async throws {
        try await exercisePausedComposer(revise: true)
    }

    private func exercisePausedComposer(revise: Bool) async throws {
        guard let executable = ProcessInfo.processInfo.environment["CHATOS_LOCAL_AGENT_HOST_PATH"] else {
            throw XCTSkip("Requires Local Agent Host")
        }
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }
        let store = try await fixture.groupChatService.store()
        let agent = try await store.createAgent(ownerUserID: "alice", draft: .init(
            name: "First", rolePrompt: "Test", modelConfigID: "model"
        ))
        let room = try await store.openHumanAgentDirect(ownerUserID: "alice", agentID: agent.id)
        let host = NativeLocalAgentHostLifecycle(configuration: .init(
            executableURL: URL(fileURLWithPath: executable), databaseURL: fixture.rootURL.appendingPathComponent("host.db"),
            memorySourceID: "direct-composer-test"
        ))
        let controller = NativeLocalAgentDirectProjectTasks(
            host: host, conversations: .init(host: host, workspace: .init(host: host)), projects: fixture.projectsService,
            groupChat: fixture.groupChatService, wakeWorker: {}
        )
        let chat = AgentDirectChatViewModel(
            ownerUserID: "alice", conversationID: room.id, service: fixture.groupChatService,
            scheduler: fixture.scheduler, builderService: fixture.builderService,
            projectsService: fixture.projectsService, pauseService: controller
        )
        try await host.startForBootstrap(ownerUserID: "alice")
        do {
            await chat.load()
            XCTAssertEqual(chat.composerAction, .send)
            XCTAssertTrue(chat.canSubmit)
            let first = try await store.postMessage(ownerUserID: "alice", roomID: room.id, draft: .init(
                senderKind: .human, senderID: "alice", content: "First"
            ))
            await chat.load()
            XCTAssertEqual(chat.composerAction, .pause)
            chat.draftMessage = "unsent"
            let pause = try XCTUnwrap(chat.performComposerControl(.pause))
            XCTAssertFalse(chat.canSubmit)
            XCTAssertEqual(chat.composerAction, .pausing)
            await pause.value
            await chat.waitForPause()
            XCTAssertEqual(chat.composerAction, .resume)
            XCTAssertNil(chat.performComposerControl(.pause), "A stale pause command must never resume this chat")
            XCTAssertFalse(chat.canSubmit)
            XCTAssertNil(chat.performComposerControl(.resume), "A draft requires explicit confirmation to resume old plans")
            await chat.sendMessage()
            XCTAssertEqual(chat.draftMessage, "unsent")
            let messages = try await store.listMessages(ownerUserID: "alice", roomID: room.id)
            XCTAssertEqual(messages.map(\.id), [first.message.id])
            do {
                try await controller.resumeIdleRoomForSend(ownerUserID: "alice", roomID: room.id)
                XCTFail("A pending reply cannot be treated as idle")
            } catch is DirectRoomPausedError {}
            XCTAssertNil(chat.changePausedWork(.task("stale"), cancel: false))
            if revise {
                chat.draftMessage = "Preview only"
                try await submitPausedChangeWithReturn(chat)
                XCTAssertTrue(chat.draftMessage.isEmpty)
                let original = try await store.delivery(ownerUserID: "alice", deliveryID: XCTUnwrap(first.deliveries.first?.id))
                XCTAssertEqual(original?.status, .cancelled)
                let updated = try await store.listMessages(ownerUserID: "alice", roomID: room.id)
                XCTAssertEqual(updated.filter { $0.content == "Preview only" }.map(\.replyToMessageID), [first.message.id])
            } else {
                let resume = try XCTUnwrap(chat.performComposerControl(.resume, confirmed: true))
                await resume.value
                XCTAssertEqual(chat.draftMessage, "unsent")
            }
            XCTAssertTrue(chat.canSubmit)
            XCTAssertEqual(chat.executionState, .active)
        } catch {
            await host.stop()
            throw error
        }
        await host.stop()
    }

    private func submitPausedChangeWithReturn(_ chat: AgentDirectChatViewModel) async throws {
        let view = AgentDirectComposer(model: chat, draft: chat.composerState, tasks: [])
        let root = NSHostingView(rootView: view.frame(width: 390))
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: root.fittingSize),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = root
        defer { window.close() }
        for _ in 0..<3 {
            root.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(20))
        }
        func editor(in node: NSView) -> NSTextView? {
            if let text = node as? NSTextView { return text }
            for child in node.subviews {
                if let text = editor(in: child) { return text }
            }
            return nil
        }
        let field = try XCTUnwrap(editor(in: root))
        let key = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero,
            modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil,
            characters: "\r", charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36))
        field.keyDown(with: key)
        XCTAssertTrue(chat.changingPause)
        XCTAssertNil(chat.changePausedWork(.instruction, cancel: false))
        XCTAssertNil(chat.performComposerControl(.resume, confirmed: true))
        for _ in 0..<250 {
            if !chat.changingPause { return }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTFail("Timed out waiting for the change to finish")
    }

    func testUnchangedDirectChatDoesNotRepublishTimelineAndProfiles() async throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }
        let store = try await fixture.groupChatService.store()
        let agent = try await store.createAgent(
            ownerUserID: "alice", draft: .init(name: "Reload", rolePrompt: "Test only", modelConfigID: "model")
        )
        let room = try await store.openHumanAgentDirect(ownerUserID: "alice", agentID: agent.id)
        let chat = AgentDirectChatViewModel(
            ownerUserID: "alice", conversationID: room.id, service: fixture.groupChatService,
            scheduler: fixture.scheduler, builderService: fixture.builderService, projectsService: fixture.projectsService
        )
        await chat.load()
        var messageChanges = 0
        var profileChanges = 0
        let messages = chat.$messages.dropFirst().sink { _ in messageChanges += 1 }
        let agents = chat.$agents.dropFirst().sink { _ in profileChanges += 1 }
        await chat.load()
        XCTAssertEqual(messageChanges, 0)
        XCTAssertEqual(profileChanges, 0)
        _ = try await store.postMessage(ownerUserID: "alice", roomID: room.id, draft: .init(
            senderKind: .human, senderID: "alice", content: "new message"
        ))
        let refreshes = (0..<20).map { _ in
            Task { @MainActor in
                await chat.load()
                return chat.messages.last?.content
            }
        }
        for refresh in refreshes {
            let content = await refresh.value
            XCTAssertEqual(content, "new message")
        }
        XCTAssertEqual(messageChanges, 1)
        XCTAssertEqual(profileChanges, 0)
        await chat.load()
        XCTAssertEqual(messageChanges, 1)
        XCTAssertEqual(chat.messages.last?.content, "new message")
        withExtendedLifetime((messages, agents)) {}
    }

    func testComposerDraftDoesNotPublishTeamWorkspaceUpdates() throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }
        let viewModel = AgentGroupChatViewModel(
            projectID: "project-1",
            ownerUserID: "alice",
            service: fixture.groupChatService,
            scheduler: fixture.scheduler,
            builderService: fixture.builderService,
            projectsService: fixture.projectsService
        )
        var workspaceUpdateCount = 0
        var composerUpdateCount = 0
        let workspaceCancellable = viewModel.objectWillChange.sink {
            workspaceUpdateCount += 1
        }
        let composerCancellable = viewModel.composerState.objectWillChange.sink {
            composerUpdateCount += 1
        }

        for length in 1 ... 200 {
            viewModel.draftMessage = String(repeating: "x", count: length)
        }

        XCTAssertEqual(viewModel.composerState.draftMessage.count, 200)
        XCTAssertEqual(workspaceUpdateCount, 0)
        XCTAssertEqual(composerUpdateCount, 1)
        withExtendedLifetime((workspaceCancellable, composerCancellable)) {}
    }

    func testComposerDraftDoesNotPublishDirectTimelineUpdates() throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }
        let viewModel = AgentDirectChatViewModel(
            ownerUserID: "alice",
            conversationID: "conversation-1",
            service: fixture.groupChatService,
            scheduler: fixture.scheduler,
            builderService: fixture.builderService,
            projectsService: fixture.projectsService
        )
        var timelineUpdateCount = 0
        var composerUpdateCount = 0
        let timelineCancellable = viewModel.objectWillChange.sink {
            timelineUpdateCount += 1
        }
        let composerCancellable = viewModel.composerState.objectWillChange.sink {
            composerUpdateCount += 1
        }

        for length in 1 ... 200 {
            viewModel.draftMessage = String(repeating: "x", count: length)
        }

        XCTAssertEqual(viewModel.composerState.draftMessage.count, 200)
        XCTAssertEqual(timelineUpdateCount, 0)
        XCTAssertEqual(composerUpdateCount, 1)
        withExtendedLifetime((timelineCancellable, composerCancellable)) {}
    }

    func testVoiceSessionIsScopedAndUnavailableModelDoesNotConsumeTypedDraft() async throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }
        let store = try await fixture.groupChatService.store()
        let agent = try await store.createAgent(
            ownerUserID: "alice", draft: .init(name: "Voice", rolePrompt: "Test only", modelConfigID: "model")
        )
        let room = try await store.openHumanAgentDirect(ownerUserID: "alice", agentID: agent.id)
        let chat = AgentDirectChatViewModel(
            ownerUserID: "alice", conversationID: room.id, service: fixture.groupChatService,
            scheduler: fixture.scheduler, builderService: fixture.builderService, projectsService: fixture.projectsService
        )
        await chat.load()
        chat.draftMessage = "unsent draft"
        do {
            _ = try await chat.openVoiceSession(agent: "other", projects: [])
            XCTFail("Stale call reached the wrong agent")
        } catch VoiceError.changedProject {}
        do {
            _ = try await chat.openVoiceSession(agent: agent.id, projects: [])
            XCTFail("Missing model should not open a call")
        } catch ErrorPresentationDependencyError.unexpectedRequest {}
        XCTAssertEqual(chat.draftMessage, "unsent draft")
        let page = try await store.pageRecentMessages(ownerUserID: "alice", roomID: room.id)
        XCTAssertTrue(page.messages.isEmpty)
    }

    func testComposerDraftPublishesMentionAndSendPresentationChanges() {
        let state = AgentChatComposerState()
        var updateCount = 0
        let cancellable = state.objectWillChange.sink {
            updateCount += 1
        }

        state.draftMessage = "ordinary"
        state.draftMessage = "ordinary text"
        XCTAssertEqual(updateCount, 1, "ordinary typing should stay inside NSTextView")

        state.draftMessage = "@"
        state.draftMessage = "@知"
        state.draftMessage = "@知绘"
        state.draftMessage = "@知绘 "
        XCTAssertEqual(updateCount, 5, "mention suggestions must follow their active query")

        state.draftMessage = ""
        XCTAssertEqual(updateCount, 6, "clearing the draft must disable the send button")
        withExtendedLifetime(cancellable) {}
    }

    func testSchedulerIssueIgnoresAnotherConversation() {
        let result = LocalAgentGroupChatScheduler.DeliveryAttemptReceipt(
            deliveryID: "delivery-1",
            agentID: "agent-1",
            outcome: .suspended,
            detail: "另一个会话暂停"
        )

        let issue = AgentSchedulerIssueReducer.reconcile(
            current: nil,
            receipts: [result],
            roomIDByDeliveryID: ["delivery-1": "other-room"],
            roomID: "visible-room"
        )

        XCTAssertNil(issue)
    }

    func testSchedulerIssueClearsWhenSameDeliveryCompletes() throws {
        let suspended = LocalAgentGroupChatScheduler.DeliveryAttemptReceipt(
            deliveryID: "delivery-1",
            agentID: "agent-1",
            outcome: .suspended,
            detail: "暂时暂停"
        )
        let current = try XCTUnwrap(AgentSchedulerIssueReducer.reconcile(
            current: nil,
            receipts: [suspended],
            roomIDByDeliveryID: ["delivery-1": "visible-room"],
            roomID: "visible-room"
        ))
        let completed = LocalAgentGroupChatScheduler.DeliveryAttemptReceipt(
            deliveryID: "delivery-1",
            agentID: "agent-1",
            outcome: .completed,
            detail: nil
        )

        let issue = AgentSchedulerIssueReducer.reconcile(
            current: current,
            receipts: [completed],
            roomIDByDeliveryID: ["delivery-1": "visible-room"],
            roomID: "visible-room"
        )

        XCTAssertNil(issue)
    }

    func testWorkspaceRefreshDoesNotDismissRunActionError() async throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }
        let viewModel = AgentGroupChatWorkspaceViewModel(
            ownerUserID: "alice",
            service: fixture.groupChatService,
            scheduler: fixture.scheduler,
            builderService: fixture.builderService
        )
        viewModel.errorMessage = "运行历史或记忆范围不一致"

        await viewModel.load()

        XCTAssertEqual(viewModel.errorMessage, "运行历史或记忆范围不一致")
    }

    func testTeamRefreshDoesNotDismissRunActionError() async throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }
        let viewModel = AgentGroupChatViewModel(
            projectID: "project-1",
            ownerUserID: "alice",
            service: fixture.groupChatService,
            scheduler: fixture.scheduler,
            builderService: fixture.builderService,
            projectsService: fixture.projectsService
        )
        viewModel.errorMessage = "运行历史或记忆范围不一致"

        await viewModel.load()

        XCTAssertEqual(viewModel.errorMessage, "运行历史或记忆范围不一致")
    }

    func testDraftHandoffKeepsIdenticalNewTextMentionsAndLateFiles() async {
        let state = AgentChatComposerState()
        let first = ConversationAttachmentDraft(name: "a", mimeType: "text/plain", kind: .file, origin: .file, data: Data([1]))
        let second = ConversationAttachmentDraft(name: "b", mimeType: "text/plain", kind: .file, origin: .file, data: Data([2]))
        state.draftMessage = "同一段话"
        state.attachments = [first]
        state.selectedMentionAgentIDs = ["old"]
        let outgoing = state.takeSubmission(projects: ["a"])
        XCTAssertTrue(state.canRestore)
        state.draftMessage = outgoing.text
        state.selectedMentionAgentIDs = ["new"]
        await Task.yield()
        state.attachments.append(second)
        state.recover(outgoing, currentProjects: ["b"])
        XCTAssertEqual(state.draftMessage, outgoing.text)
        XCTAssertEqual(state.attachments, [second])
        XCTAssertEqual(state.selectedMentionAgentIDs, ["new"])
        XCTAssertNil(state.restoreNext())
        let newer = state.takeSubmission(projects: ["b"])
        XCTAssertEqual(state.restoreNext(), ["a"])
        XCTAssertEqual(state.attachments, [first])
        XCTAssertEqual(state.selectedMentionAgentIDs, ["old"])
        _ = state.takeSubmission(projects: ["a"])
        state.recover(newer, currentProjects: ["b"])
        XCTAssertEqual(state.attachments, [second])
        XCTAssertTrue(state.unsent.isEmpty)
    }

    func testPrivateAndGroupSendsNeverClearTheNextDraft() async throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }
        let store = try await fixture.groupChatService.store()
        let agent = try await store.createAgent(ownerUserID: "alice", draft: .init(
            name: "A", rolePrompt: "Test", modelConfigID: "model"
        ))
        let direct = try await store.openHumanAgentDirect(ownerUserID: "alice", agentID: agent.id)
        let group = try await store.createGroupChat(ownerUserID: "alice", name: "Group", agentIDs: [agent.id])
        let chat = AgentDirectChatViewModel(
            ownerUserID: "alice", conversationID: direct.id, service: fixture.groupChatService,
            scheduler: fixture.scheduler, builderService: fixture.builderService, projectsService: fixture.projectsService
        )
        let team = AgentGroupChatViewModel(
            projectID: group.projectID, ownerUserID: "alice", service: fixture.groupChatService,
            scheduler: fixture.scheduler, builderService: fixture.builderService, projectsService: fixture.projectsService
        )
        await chat.load()
        await team.load()
        let late = ConversationAttachmentDraft(name: "late", mimeType: "text/plain", kind: .file, origin: .file, data: Data([1]))
        // Enter the next draft as soon as submission starts, before the Store can reply.
        let directEdit = chat.$isSending.filter { $0 }.sink { _ in
            chat.draftMessage = "again"
            chat.attachments = [late]
        }
        let groupEdit = team.$isSending.filter { $0 }.sink { _ in
            team.draftMessage = "again"
            team.attachments = [late]
            team.selectMention(agentID: agent.id)
        }
        for content in [String(repeating: "x", count: 64_001), "again"] {
            chat.attachments = []
            team.attachments = []
            team.selectedMentionAgentIDs = []
            chat.draftMessage = content
            team.draftMessage = content
            await chat.sendMessage()
            await team.sendMessage()
            for draft in [chat.composerState, team.composerState] {
                XCTAssertEqual(draft.draftMessage, "again")
                XCTAssertEqual(draft.attachments, [late])
                XCTAssertEqual(draft.unsent.count, 1)
                XCTAssertEqual(draft.unsent.first?.text.count, 64_001)
            }
            XCTAssertEqual(team.selectedMentionAgentIDs, [agent.id])
        }
        await team.communicationSchedulerTask?.value
        for room in [direct, group] {
            let messages = try await store.listMessages(ownerUserID: "alice", roomID: room.id)
            XCTAssertEqual(messages.map(\.content), ["again"])
            XCTAssertTrue(messages.allSatisfy { $0.attachments?.isEmpty != false })
        }
        withExtendedLifetime((directEdit, groupEdit)) {}
    }

    func testRoomRefreshBridgesMultiplePagesWhileLoadingOlderMessages() async throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }
        let store = try await fixture.groupChatService.store()
        let agent = try await store.createAgent(ownerUserID: "alice", draft: .init(
            name: "A", rolePrompt: "Test", modelConfigID: "model"
        ))
        let direct = try await store.openHumanAgentDirect(ownerUserID: "alice", agentID: agent.id)
        let group = try await store.createGroupChat(ownerUserID: "alice", name: "G", agentIDs: [agent.id])
        let chat = AgentDirectChatViewModel(
            ownerUserID: "alice", conversationID: direct.id, service: fixture.groupChatService,
            scheduler: fixture.scheduler, builderService: fixture.builderService, projectsService: fixture.projectsService
        )
        let team = AgentGroupChatViewModel(
            projectID: group.projectID, ownerUserID: "alice", service: fixture.groupChatService,
            scheduler: fixture.scheduler, builderService: fixture.builderService, projectsService: fixture.projectsService
        )
        func post(_ room: ProjectAgentRoom, count: Int) async throws {
            for index in 0..<count {
                _ = try await store.postMessage(ownerUserID: "alice", roomID: room.id, draft: .init(
                    senderKind: .human, senderID: "alice", content: "line \(index)", selectedProjects: []
                ))
            }
        }
        try await post(direct, count: 23)
        try await post(group, count: 53)
        await chat.load()
        await team.load()
        XCTAssertEqual(chat.messages.count, 20)
        XCTAssertEqual(team.messages.count, 50)
        let replyTo = try XCTUnwrap(chat.messages.last?.id)
        _ = try await store.postMessage(ownerUserID: "alice", roomID: direct.id, draft: .init(
            senderKind: .agent, senderID: agent.id, content: "**Progress**", replyToMessageID: replyTo,
            sourceRunID: UUID().uuidString, causationID: "agent-direct-graph-" + String(repeating: "a", count: 64) + "-running-v1",
            selectedProjects: []
        ))
        try await post(direct, count: 47)
        try await post(group, count: 107)
        let refresh = Task { await chat.load(); await team.load() }
        let older = Task { await chat.loadOlderMessages(); await team.loadOlderMessages() }
        await refresh.value
        await older.value
        XCTAssertEqual(chat.messages.count, 70)
        XCTAssertFalse(chat.hasOlderMessages)
        XCTAssertEqual(team.messages.count, 160)
        XCTAssertFalse(team.hasOlderMessages)
        for (room, messages) in [(direct, chat.messages), (group, team.messages)] {
            let expected = try await store.pageRecentMessages(
                ownerUserID: "alice", roomID: room.id, limit: 500, excludingTaskReceipts: room.id == direct.id
            )
            XCTAssertEqual(messages.map(\.id), expected.messages.map(\.id))
        }
    }

    func testGroupMembershipRefreshesDirectoryAndRejectsAmbiguousMentions() async throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }
        let store = try await fixture.groupChatService.store()
        let original = try await store.createAgent(ownerUserID: "alice", draft: .init(
            name: "example", rolePrompt: "Test", modelConfigID: "model"
        ))
        let invitee = try await store.createAgent(ownerUserID: "alice", draft: .init(
            name: "成员", rolePrompt: "Test", modelConfigID: "model"
        ))
        let room = try await store.createGroupChat(ownerUserID: "alice", name: "G", agentIDs: [original.id])
        let workspace = AgentGroupChatWorkspaceViewModel(
            ownerUserID: "alice", service: fixture.groupChatService,
            scheduler: fixture.scheduler, builderService: fixture.builderService
        )
        let team = AgentGroupChatViewModel(
            projectID: room.projectID, ownerUserID: "alice", service: fixture.groupChatService,
            scheduler: fixture.scheduler, builderService: fixture.builderService, projectsService: fixture.projectsService
        )
        await workspace.activate()
        await team.load()
        XCTAssertEqual(team.agents.map(\.id), [original.id])
        let invited = await team.inviteAgent(agentID: invitee.id)
        XCTAssertTrue(invited, team.errorMessage ?? "")
        XCTAssertEqual(team.resolvedMentionAgentIDs(in: "发给 mail@example.com"), [])
        team.selectMention(agentID: original.id)
        XCTAssertEqual(team.resolvedMentionAgentIDs(in: "请：@成员，查收"), [original.id, invitee.id])
        team.availableModels = [.init(id: "model", name: "Model", provider: "test", modelName: "test")]
        func create() async -> Bool {
            await team.createAgentAndJoin(name: "example", avatarData: nil, role: "helper", responsibility: "",
                                          rolePrompt: "Test", modelConfigID: "model", thinkingLevel: nil)
        }
        let created = await create()
        XCTAssertTrue(created, team.errorMessage ?? "")
        team.selectedMentionAgentIDs = []
        XCTAssertNil(team.resolvedMentionAgentIDs(in: "@example"))
        team.selectMention(agentID: original.id)
        XCTAssertEqual(team.resolvedMentionAgentIDs(in: "@example"), [original.id])
        for _ in 0..<100 where workspace.agents.count < 3 {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(workspace.agents.count, 3)
        XCTAssertEqual(workspace.directory[invitee.id]?.teamIDs, [room.id])
        _ = try await store.archiveRoom(ownerUserID: "alice", roomID: room.id, nowUnixMs: room.createdAtUnixMs + 1000)
        let failed = await create()
        XCTAssertFalse(failed)
        let profiles = try await store.listAgents(ownerUserID: "alice", includeArchived: true)
        XCTAssertEqual(profiles.count, 3, "Failed membership must roll back profile creation")
    }

    func testSwitchAndRestartKeepScopedDraftsAndOnlyUncommittedSubmissions() async throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }
        let store = try await fixture.groupChatService.store()
        let root = fixture.groupChatService.composerDraftsURL
        let agent = try await store.createAgent(ownerUserID: "alice", draft: .init(
            name: "A", rolePrompt: "Test", modelConfigID: "model"))
        let direct = try await store.openHumanAgentDirect(ownerUserID: "alice", agentID: agent.id)
        let group = try await store.createGroupChat(ownerUserID: "alice", name: "Group", agentIDs: [agent.id])
        func makeGroup() -> AgentGroupChatViewModel {
            AgentGroupChatViewModel(projectID: group.projectID, ownerUserID: "alice", service: fixture.groupChatService,
                scheduler: fixture.scheduler, builderService: fixture.builderService, projectsService: fixture.projectsService)
        }
        let attachment = ConversationAttachmentDraft(name: "a", mimeType: "text/plain", kind: .file, origin: .file, data: Data([3]))
        var team: AgentGroupChatViewModel? = makeGroup()
        await team?.load()
        team?.selectedProjectIDs = ["p"]
        team?.draftMessage = "first"
        team?.attachments = [attachment]
        team?.selectMention(agentID: agent.id)
        let outgoing = try XCTUnwrap(team?.composerState.beginSubmission(projects: ["p"]))
        team?.draftMessage = "next"
        team?.composerState.recover(outgoing, currentProjects: ["p"])
        var switched: AgentGroupChatViewModel? = makeGroup()
        await switched?.load()
        XCTAssertTrue(team?.composerState === switched?.composerState)
        XCTAssertEqual(switched?.draftMessage, "next")
        XCTAssertTrue(AgentChatComposerState.hasPendingWrites)
        await AgentChatComposerState.flushAll()
        let path = AgentChatDraftStorage.directory(root: root, owner: "alice", room: group.id)
        let stored = try await AgentChatDraftStorage.shared.read(path)
        XCTAssertEqual(stored?.current?.text, "next")
        XCTAssertEqual(stored?.unsent.first?.attachments, [attachment])
        let other = await AgentChatComposerState.open(root: root, owner: "bob", room: group.id, projects: [], store: store)
        XCTAssertTrue(other.canRestore && other.unsent.isEmpty)
        team = nil
        switched = nil
        let restored = makeGroup()
        await restored.load()
        XCTAssertEqual(restored.draftMessage, "next")
        XCTAssertEqual(restored.selectedProjectIDs, ["p"])
        XCTAssertNil(restored.composerState.restoreNext())
        restored.draftMessage = ""
        XCTAssertEqual(restored.composerState.restoreNext(), ["p"])
        XCTAssertEqual(restored.draftMessage, "first")
        XCTAssertEqual(restored.selectedMentionAgentIDs, [agent.id])
        XCTAssertEqual(restored.attachments, [attachment])
        await restored.composerState.flush()
        try await AgentChatComposerState.discard(root: root, owner: "alice", room: group.id)
        XCTAssertFalse(FileManager.default.fileExists(atPath: path.path))

        // Simulate termination before and after the store commits the same human post.
        let directPath = AgentChatDraftStorage.directory(root: root, owner: "alice", room: direct.id)
        let pending = AgentChatComposerState.Submission(text: "hello", attachments: [], mentions: [], projects: [])
        for committed in [false, true] {
            if committed {
                _ = try await store.postMessage(ownerUserID: "alice", roomID: direct.id, draft: .init(
                    senderKind: .human, senderID: "alice", content: "hello", causationID: pending.causationID))
            }
            try await AgentChatDraftStorage.shared.save(.init(current: nil, pending: pending, unsent: []), to: directPath)
            let chat = AgentDirectChatViewModel(ownerUserID: "alice", conversationID: direct.id,
                service: fixture.groupChatService, scheduler: fixture.scheduler, builderService: fixture.builderService,
                projectsService: fixture.projectsService)
            await chat.load()
            XCTAssertTrue(chat.draftMessage.isEmpty)
            XCTAssertEqual(chat.composerState.unsent.map(\.text), committed ? [] : ["hello"])
            await chat.composerState.flush()
            try await AgentChatComposerState.discard(root: root, owner: "alice", room: direct.id)
        }
    }

    func testMissingCachedFileKeepsTextAndBlocksPartialSendAfterRestart() async throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }
        let store = try await fixture.groupChatService.store()
        let root = fixture.groupChatService.composerDraftsURL
        let path = AgentChatDraftStorage.directory(root: root, owner: "alice", room: "missing-file")
        let attachment = ConversationAttachmentDraft(name: "a", mimeType: "text/plain", kind: .file, origin: .file, data: Data([1]))
        let submission = AgentChatComposerState.Submission(text: "text", attachments: [attachment], mentions: [], projects: [])
        try await AgentChatDraftStorage.shared.save(.init(current: submission, pending: nil, unsent: []), to: path)
        let files = try FileManager.default.contentsOfDirectory(at: path, includingPropertiesForKeys: nil)
        let blob = try XCTUnwrap(files.first { $0.lastPathComponent != "draft.plist" })
        try FileManager.default.removeItem(at: blob)
        let composer = await AgentChatComposerState.open(root: root, owner: "alice", room: "missing-file",
                                                         projects: [], store: store)
        XCTAssertEqual(composer.draftMessage, "text")
        XCTAssertFalse(composer.readyForSubmission)
        XCTAssertNotNil(composer.attachmentError)
        composer.dismissImportError()
        XCTAssertTrue(composer.readyForSubmission)
        await composer.flush()
    }

    func testImportsBlockSendingAndRetryOnlyUnreadFiles() async throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }
        let store = try await fixture.groupChatService.store()
        let agent = try await store.createAgent(ownerUserID: "alice", draft: .init(
            name: "A", rolePrompt: "Test", modelConfigID: "model"))
        let group = try await store.createGroupChat(ownerUserID: "alice", name: "Group", agentIDs: [agent.id])
        let team = AgentGroupChatViewModel(projectID: group.projectID, ownerUserID: "alice", service: fixture.groupChatService,
            scheduler: fixture.scheduler, builderService: fixture.builderService, projectsService: fixture.projectsService)
        await team.load()
        let first = fixture.rootURL.appendingPathComponent("first.txt")
        let second = fixture.rootURL.appendingPathComponent("second.txt")
        try FileManager.default.createDirectory(at: fixture.rootURL, withIntermediateDirectories: true)
        try Data("first".utf8).write(to: first)
        team.draftMessage = "draft"
        let job = team.composerState.importFiles([first, second])
        XCTAssertTrue(team.composerState.isImporting)
        await team.sendMessage()
        XCTAssertEqual(team.draftMessage, "draft")
        await job?.value
        XCTAssertEqual(team.attachments.map(\.name), ["first.txt"])
        XCTAssertEqual(team.composerState.failedImports, [second])
        let path = AgentChatDraftStorage.directory(root: fixture.groupChatService.composerDraftsURL, owner: "alice", room: group.id)
        let snapshot = try await AgentChatDraftStorage.shared.read(path)
        XCTAssertEqual(snapshot?.current?.checkAttachments, true)
        await team.sendMessage()
        XCTAssertEqual(team.draftMessage, "draft")
        try Data("second".utf8).write(to: second)
        await team.composerState.retryImports()?.value
        XCTAssertEqual(team.attachments.map(\.name), ["first.txt", "second.txt"])
        XCTAssertTrue(team.composerState.readyForSubmission)
        await team.sendMessage()
        await team.communicationSchedulerTask?.value
        let messages = try await store.listMessages(ownerUserID: "alice", roomID: group.id)
        XCTAssertEqual(messages.count, 1)
        XCTAssertEqual(messages.first?.attachmentItems.count, 2)
        let directory = AgentChatDraftStorage.directory(root: fixture.groupChatService.composerDraftsURL,
                                                         owner: "alice", room: group.id)
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.path))
    }

    func testRemovingRecipientCannotTurnTargetedMessageIntoBroadcast() async throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }
        let store = try await fixture.groupChatService.store()
        func agent(_ name: String) async throws -> LocalAgentProfile {
            try await store.createAgent(ownerUserID: "alice", draft: .init(name: name, rolePrompt: "Role", modelConfigID: "m"))
        }
        let a = try await agent("产品")
        let b = try await agent("产品-经理")
        let group = try await store.createGroupChat(ownerUserID: "alice", name: "Group", agentIDs: [a.id, b.id])
        let team = AgentGroupChatViewModel(projectID: group.projectID, ownerUserID: "alice", service: fixture.groupChatService,
            scheduler: fixture.scheduler, builderService: fixture.builderService, projectsService: fixture.projectsService)
        await team.load()
        XCTAssertEqual(team.resolvedMentionAgentIDs(in: "@产品-经理 处理"), [b.id])
        team.draftMessage = "check"
        team.selectMention(agentID: b.id)
        _ = try await store.archiveAgent(ownerUserID: "alice", agentID: b.id, nowUnixMs: group.createdAtUnixMs + 100)
        await team.load()
        XCTAssertEqual(team.selectedMentionAgentIDs, [b.id])
        await team.sendMessage()
        XCTAssertNotNil(team.errorMessage)
        XCTAssertEqual(team.draftMessage, "check")
        let messages = try await store.listMessages(ownerUserID: "alice", roomID: group.id)
        XCTAssertTrue(messages.isEmpty)
        team.toggleMention(agentID: b.id)
        XCTAssertEqual(team.resolvedMentionAgentIDs(in: "check"), [])
        await team.composerState.flush()
    }

    func testIncrementalHistoryKeepsOrderTiesAndIncomingChanges() {
        func message(_ index: Int, _ content: String = "m") -> ProjectAgentMessage {
            .init(id: String(format: "%06d", index), ownerUserID: "alice", roomID: "room",
                  draft: .init(senderKind: .human, senderID: "alice", content: content),
                  rootMessageID: "root", createdAtUnixMs: Int64(index / 3))
        }
        let history = (100..<10_100).map { message($0) }
        let page = [message(10_080, "updated"), message(10_099), message(10_100)]
        let merged = AgentChatHistory.merge(history, with: page)
        XCTAssertEqual(merged.count, 10_001)
        XCTAssertEqual(merged[9_980].content, "updated")
        XCTAssertEqual(merged.last?.id, message(10_100).id)
        XCTAssertEqual(AgentChatHistory.merge(merged, with: [message(98), message(99)]).first, message(98))
        XCTAssertEqual(AgentChatHistory.merge(merged, with: [message(10_101)]).count, 10_002)
        XCTAssertEqual(AgentChatHistory.merge([message(2), message(4)], with: [message(1), message(3)]),
                       [message(1), message(2), message(3), message(4)])
    }

    private func makeFixture() throws -> Fixture {
        let rootURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("agent-error-presentation-\(UUID().uuidString)")
        let groupChatService = NativeAgentGroupChatService(
            databaseURL: rootURL.appendingPathComponent("group-chat.db")
        )
        let connector = try NativeLocalConnectorService(
            configuration: .init(
                gatewayBaseURL: URL(string: "https://error-presentation.invalid")!,
                stateURL: rootURL.appendingPathComponent("connector-state.json")
            ),
            ticketProvider: ErrorPresentationRejectingTicketProvider()
        )
        let projectsService = NativeLocalProjectsService(
            connector: connector,
            databaseURL: rootURL.appendingPathComponent("projects.db")
        )
        let services = ErrorPresentationRejectingAgentServices()
        return Fixture(
            rootURL: rootURL,
            groupChatService: groupChatService,
            projectsService: projectsService,
            scheduler: LocalAgentGroupChatScheduler(
                service: groupChatService,
                services: services
            ),
            builderService: LocalAgentBuilderService(
                groupChatService: groupChatService,
                projectsService: projectsService,
                connectorService: connector,
                agentServices: services
            )
        )
    }

    private struct Fixture {
        let rootURL: URL
        let groupChatService: NativeAgentGroupChatService
        let projectsService: NativeLocalProjectsService
        let scheduler: LocalAgentGroupChatScheduler
        let builderService: LocalAgentBuilderService
    }
}

private enum ErrorPresentationDependencyError: Error {
    case unexpectedRequest
}

private struct ErrorPresentationRejectingTicketProvider: LocalConnectorPairingTicketProviding {
    func issueLocalConnectorPairingTicket() async throws -> String {
        throw ErrorPresentationDependencyError.unexpectedRequest
    }
}

private struct ErrorPresentationRejectingAgentServices: AgentServiceProviding {
    func makeAgentModel(
        configID: String,
        policy: AgentRunPolicy
    ) async throws -> any AgentModelClient {
        throw ErrorPresentationDependencyError.unexpectedRequest
    }

    func makeAgentMemory(scope: AgentMemoryScope) async throws -> any AgentMemoryServicing {
        throw ErrorPresentationDependencyError.unexpectedRequest
    }
}
