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
    func testCancelledDirectAndGroupOpenSkipReadsAndCanReopen() async throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }
        let store = try await fixture.groupChatService.store()
        let agent = try await store.createAgent(ownerUserID: "alice", draft: .init(
            name: "Agent", rolePrompt: "Test", modelConfigID: "model"
        ))
        let room = try await store.openHumanAgentDirect(ownerUserID: "alice", agentID: agent.id)
        let group = try await store.createGroupChat(ownerUserID: "alice", name: "Test", agentIDs: [agent.id])
        let direct = AgentDirectChatViewModel(
            ownerUserID: "alice", conversationID: room.id, service: fixture.groupChatService,
            scheduler: fixture.scheduler, builderService: fixture.builderService, projectsService: fixture.projectsService
        )
        let team = AgentGroupChatViewModel(
            projectID: group.projectID, ownerUserID: "alice", service: fixture.groupChatService,
            scheduler: fixture.scheduler, builderService: fixture.builderService, projectsService: fixture.projectsService
        )
        #if DEBUG
        let before = await store.preparedStatementCountForTesting()
        #endif
        let cancelled = Task { @MainActor in
            await direct.activate()
            await team.activate()
        }
        cancelled.cancel()
        await cancelled.value
        #if DEBUG
        let after = await store.preparedStatementCountForTesting()
        XCTAssertEqual(before, after)
        #endif
        XCTAssertFalse(direct.hasCompletedInitialLoad)
        XCTAssertNil(team.room)
        XCTAssertNil(direct.errorMessage)
        XCTAssertNil(team.errorMessage)

        await direct.activate()
        direct.deactivate()
        await team.activate()
        team.deactivate()
        await direct.activate()
        XCTAssertEqual(direct.conversation?.id, room.id)
        XCTAssertEqual(team.room?.id, group.id)
        XCTAssertTrue(direct.hasCompletedInitialLoad)
        direct.deactivate()
    }

    func testClosingActivityStopsRefreshAndIgnoresOldTabDisappearance() async throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }
        let workspace = AgentGroupChatWorkspaceViewModel(
            ownerUserID: "alice", service: fixture.groupChatService,
            scheduler: fixture.scheduler, builderService: fixture.builderService
        )
        await workspace.selectAgent("a")
        workspace.closeActivity(for: "a")
        var updates = 0
        let observation = workspace.objectWillChange.sink { updates += 1 }
        await workspace.loadTriggerRuns()
        XCTAssertEqual(updates, 0)
        XCTAssertNil(workspace.selectedAgentID)
        await workspace.selectAgent("b")
        workspace.closeActivity(for: "a")
        XCTAssertEqual(workspace.selectedAgentID, "b")
        XCTAssertFalse(workspace.isLoadingTriggerRuns)
        XCTAssertNil(workspace.errorMessage)
        withExtendedLifetime(observation) {}
    }

    func testWorkspaceScopesActivityAndCatchesUpWhenReopened() async throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }
        let service = fixture.groupChatService
        let store = try await service.store()
        let first = try await store.createAgent(ownerUserID: "alice", draft: .init(
            name: "First", rolePrompt: "Test", modelConfigID: "model"
        ))
        let second = try await store.createAgent(ownerUserID: "alice", draft: .init(
            name: "Second", rolePrompt: "Test", modelConfigID: "model"
        ))
        let other = try await store.openHumanAgentDirect(ownerUserID: "alice", agentID: second.id)
        let workspace = AgentGroupChatWorkspaceViewModel(
            ownerUserID: "alice", service: service, scheduler: fixture.scheduler, builderService: fixture.builderService
        )
        await workspace.activate()
        defer { workspace.deactivate() }
        await workspace.selectAgent(first.id)
        var updates = 0
        let observation = workspace.objectWillChange.sink { updates += 1 }
        #if DEBUG
        let start = await store.preparedStatementCountForTesting()
        await workspace.load()
        let before = await store.preparedStatementCountForTesting()
        #endif
        let change = NativeAgentGroupChatChange(
            ownerUserID: "alice", roomID: other.id, agentID: second.id, kind: .roomUpdated
        )
        await service.publishChange(change)
        try await Task.sleep(for: .milliseconds(350))
        XCTAssertEqual(updates, 0)
        #if DEBUG
        let after = await store.preparedStatementCountForTesting()
        XCTAssertEqual(after - before, before - start, "Only the directory should be refreshed")
        #endif
        // An obsolete checkpoint must not sort and republish an unchanged list.
        await service.publishChange(.init(ownerUserID: "alice", roomID: other.id, runID: UUID(), kind: .runUpdated))
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(updates, 0)
        workspace.deactivate()
        let newAgent = try await store.createAgent(ownerUserID: "alice", draft: .init(
            name: "Created while away", rolePrompt: "Test", modelConfigID: "model"
        ))
        #if DEBUG
        let hidden = await store.preparedStatementCountForTesting()
        #endif
        await service.publishChange(change)
        try await Task.sleep(for: .milliseconds(300))
        #if DEBUG
        let stillHidden = await store.preparedStatementCountForTesting()
        XCTAssertEqual(hidden, stillHidden)
        #endif
        XCTAssertNil(workspace.selectedAgentID)
        XCTAssertFalse(workspace.agents.contains { $0.id == newAgent.id })
        await workspace.activate()
        XCTAssertTrue(workspace.agents.contains { $0.id == newAgent.id })
        XCTAssertNil(workspace.errorMessage)
        withExtendedLifetime(observation) {}
    }

    #if DEBUG
    func testRevisitingCachedHistoryImageSkipsPayloadRead() async throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }
        let store = try await fixture.groupChatService.store()
        let attachment = ProjectAgentMessageAttachment(id: "snapshot", name: "snapshot.png", mimeType: "image/png",
            size: 180, kind: .image, origin: .file, sha256: String(repeating: "a", count: 64))
        let context = try XCTUnwrap(CGContext(data: nil, width: 64, height: 64, bitsPerComponent: 8,
            bytesPerRow: 256, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        let thumbnail = AgentMessageAttachmentThumbnail(
            attachment: attachment, decoded: .init(image: try XCTUnwrap(context.makeImage()))
        )
        let cache = AgentHistoryThumbnailCache()
        let key = AgentHistoryThumbnailCache.Key(owner: "alice", room: "room", message: "old", identity: thumbnail.identity)
        cache.insert(thumbnail, for: key)
        var appearances = 0
        let row = AnyView(AgentMessageAttachmentChips(
            ownerUserID: "alice", roomID: "room", messageID: "old", creatorName: "Agent", isAgent: true,
            attachments: [attachment], thumbnailsByID: [:], historyThumbnails: cache, service: fixture.groupChatService
        ).onAppear { appearances += 1 })
        let hosting = NSHostingView(rootView: row)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 420),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let before = await store.preparedStatementCountForTesting()
        window.contentView = hosting
        hosting.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(60))
        hosting.rootView = AnyView(EmptyView())
        hosting.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(60))
        hosting.rootView = row
        hosting.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(550))
        let after = await store.preparedStatementCountForTesting()
        XCTAssertEqual(appearances, 2)
        XCTAssertEqual(after, before)
    }
    #endif

    func testLeavingDuringReadDoesNotRestartStaleWaitersOrBlockReopening() async throws {
        let loader = AgentChatSnapshotLoader()
        var resume: CheckedContinuation<Void, Never>?
        var reads = 0
        let first = Task {
            await loader.load {
                reads += 1
                await withCheckedContinuation { resume = $0 }
            }
        }
        for _ in 0..<100 where resume == nil { await Task.yield() }
        let suspended = try XCTUnwrap(resume)
        let waiter = Task { await loader.load { reads += 1 } }
        for _ in 0..<100 where !loader.reloadRequested { await Task.yield() }
        XCTAssertTrue(loader.reloadRequested)
        loader.cancel()
        let reopened = Task { await loader.load { reads += 1 } }
        suspended.resume()
        let completed = await [first.value, waiter.value, reopened.value]
        XCTAssertEqual(completed, [false, false, true])
        XCTAssertEqual(reads, 2)
        XCTAssertFalse(loader.isLoading)
    }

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

    func testDirectChatKeepsTeamNamesOnlyForPendingInvitations() async throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }
        let store = try await fixture.groupChatService.store()
        let proposer = try await store.createAgent(ownerUserID: "alice", draft: .init(
            name: "A", rolePrompt: "Test", modelConfigID: "model",
            permissionIDs: [LocalAgentPermission.staffHire, LocalAgentPermission.staffTerminate]
        ))
        let invitee = try await store.createAgent(ownerUserID: "alice", draft: .init(
            name: "B", rolePrompt: "Test", modelConfigID: "model"
        ))
        let room = try await store.openHumanAgentDirect(ownerUserID: "alice", agentID: proposer.id)
        let team = try await store.createGroupChat(ownerUserID: "alice", name: "Target", agentIDs: [proposer.id])
        _ = try await store.createGroupChat(ownerUserID: "alice", name: "Other", agentIDs: [proposer.id])
        let message = try await store.postMessage(ownerUserID: "alice", roomID: room.id, draft: .init(
            senderKind: .human, senderID: "alice", content: "Invite B"
        ))
        let now = message.message.createdAtUnixMs
        let delivery = try await store.claimNextDelivery(ownerUserID: "alice", agentID: proposer.id, nowUnixMs: now + 1)
        let proposal = try await store.createMembershipProposal(
            ownerUserID: "alice", sourceRoomID: room.id, proposerAgentID: proposer.id,
            sourceDeliveryID: XCTUnwrap(delivery?.id), requestKey: "invite",
            draft: .init(targetTeamRoomID: team.id, targetAgentID: invitee.id, role: "Member"), nowUnixMs: now + 2
        )
        let chat = AgentDirectChatViewModel(
            ownerUserID: "alice", conversationID: room.id, service: fixture.groupChatService,
            scheduler: fixture.scheduler, builderService: fixture.builderService, projectsService: fixture.projectsService
        )
        await chat.load()
        for _ in 0..<100 where chat.pendingMembershipProposals.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(chat.teams.map(\.id), [team.id])
        XCTAssertEqual(chat.teamsByID[team.id]?.draft.name, "Target")
        _ = try await store.rejectMembershipProposal(
            ownerUserID: "alice", sourceRoomID: room.id, proposalID: proposal.id, nowUnixMs: now + 3
        )
        await chat.load()
        for _ in 0..<100 where !chat.pendingMembershipProposals.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(chat.teams.isEmpty)
        XCTAssertNil(chat.errorMessage)
    }

    func testUnchangedDirectoryRefreshDoesNotInvalidateChat() async throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }
        let workspace = AgentGroupChatWorkspaceViewModel(
            ownerUserID: "alice", service: fixture.groupChatService,
            scheduler: fixture.scheduler, builderService: fixture.builderService
        )
        await workspace.load()
        XCTAssertTrue(workspace.hasLoadedInitialSnapshot)
        var changes = 0
        let observation = workspace.objectWillChange.sink { changes += 1 }
        await workspace.load()
        XCTAssertEqual(changes, 0)
        withExtendedLifetime(observation) {}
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

    func testReportedTokenUsageIncludesCachedInputOnlyOnce() {
        XCTAssertEqual(AgentRunUsagePresentation.label(nil, modelCalls: 1), "未返回用量")
        XCTAssertEqual(AgentRunUsagePresentation.label(.init(), modelCalls: 1), "未返回用量")
        let usage = AgentUsage(inputTokens: 120, cachedTokens: 80, outputTokens: 10, requests: 2)
        XCTAssertEqual(AgentRunUsagePresentation.label(usage, modelCalls: 2), "130 · 输入 120（含缓存 80） · 输出 10")
        XCTAssertTrue(AgentRunUsagePresentation.label(usage, modelCalls: 3).contains("仅 2 次"))
    }

    func testConcurrentFailuresAreIndependentAndScopedToCurrentRoom() async throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }
        let store = try await fixture.groupChatService.store()
        let agent = try await store.createAgent(ownerUserID: "alice", draft: .init(name: "A", rolePrompt: "R", modelConfigID: "m"))
        let room = try await store.createGroupChat(ownerUserID: "alice", name: "G", agentIDs: [agent.id])
        let team = AgentGroupChatViewModel(projectID: room.projectID, ownerUserID: "alice", service: fixture.groupChatService,
            scheduler: fixture.scheduler, builderService: fixture.builderService, projectsService: fixture.projectsService)
        await team.load()
        typealias Receipt = LocalAgentGroupChatScheduler.DeliveryAttemptReceipt
        let failure = Receipt(deliveryID: "a", agentID: "first", outcome: .failed, detail: "failed")
        let suspended = Receipt(deliveryID: "b", agentID: "second", outcome: .suspended, detail: "paused")
        let other = Receipt(deliveryID: "c", agentID: "third", outcome: .failed, detail: "other")
        let mapping = ["a": room.id, "b": room.id, "c": "elsewhere"]
        team.applySchedulerResults([failure, failure, other, suspended], roomIDByDeliveryID: mapping, roomID: room.id)
        XCTAssertEqual(team.schedulerIssues.map(\.deliveryID), ["a", "b"])
        team.dismissSchedulerIssue(.init(suspended))
        XCTAssertEqual(team.schedulerIssues, [.init(failure)])
        team.applySchedulerResults([suspended], roomIDByDeliveryID: mapping, roomID: room.id)
        XCTAssertEqual(team.schedulerIssues, [.init(failure)], "A duplicate report must not reopen a dismissed issue")
        let newFailure = Receipt(deliveryID: "b", agentID: "second", outcome: .failed, detail: "new")
        team.applySchedulerResults([newFailure, .init(deliveryID: "a", agentID: "first", outcome: .completed, detail: nil)],
                                   roomIDByDeliveryID: mapping, roomID: room.id)
        XCTAssertEqual(team.schedulerIssues, [.init(newFailure)])
        await team.load()
        XCTAssertTrue(team.schedulerIssues.isEmpty)
    }

    func testSchedulerIssueIgnoresAnotherConversation() {
        let result = LocalAgentGroupChatScheduler.DeliveryAttemptReceipt(
            deliveryID: "delivery-1",
            agentID: "agent-1",
            outcome: .suspended,
            detail: "另一个会话暂停"
        )

        var reducer = AgentSchedulerIssueReducer()
        let issue = reducer.reconcile(
            current: [],
            receipts: [result],
            roomIDByDeliveryID: ["delivery-1": "other-room"],
            roomID: "visible-room"
        )

        XCTAssertTrue(issue.isEmpty)
    }

    func testSchedulerIssueClearsWhenSameDeliveryCompletes() throws {
        let suspended = LocalAgentGroupChatScheduler.DeliveryAttemptReceipt(
            deliveryID: "delivery-1",
            agentID: "agent-1",
            outcome: .suspended,
            detail: "暂时暂停"
        )
        var reducer = AgentSchedulerIssueReducer()
        let current = reducer.reconcile(
            current: [],
            receipts: [suspended],
            roomIDByDeliveryID: ["delivery-1": "visible-room"],
            roomID: "visible-room"
        )
        XCTAssertEqual(current.count, 1)
        let completed = LocalAgentGroupChatScheduler.DeliveryAttemptReceipt(
            deliveryID: "delivery-1",
            agentID: "agent-1",
            outcome: .completed,
            detail: nil
        )

        let issue = reducer.reconcile(
            current: current,
            receipts: [completed],
            roomIDByDeliveryID: ["delivery-1": "visible-room"],
            roomID: "visible-room"
        )

        XCTAssertTrue(issue.isEmpty)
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

    func testBoundedTimelinePagesBothWaysAndKeepsReaderPosition() async throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }
        let store = try await fixture.groupChatService.store()
        let agent = try await store.createAgent(ownerUserID: "alice", draft: .init(name: "A", rolePrompt: "R", modelConfigID: "m"))
        let room = try await store.openHumanAgentDirect(ownerUserID: "alice", agentID: agent.id)
        let chat = AgentDirectChatViewModel(ownerUserID: "alice", conversationID: room.id,
            service: fixture.groupChatService, scheduler: fixture.scheduler,
            builderService: fixture.builderService, projectsService: fixture.projectsService)
        let limit = AgentChatHistory.maximumMessages
        func post(_ index: Int) async throws {
            _ = try await store.postMessage(ownerUserID: "alice", roomID: room.id, draft: .init(
                senderKind: .human, senderID: "alice", content: "line \(index)", selectedProjects: []
            ))
        }
        try await post(0)
        await chat.load()
        let start = try XCTUnwrap(chat.messages.first)
        for index in 1...limit { try await post(index) }
        // This envelope falls across a forward page boundary.
        _ = try await store.postMessage(ownerUserID: "alice", roomID: room.id, draft: .init(
            senderKind: .agent, senderID: agent.id, content: "**Progress**", replyToMessageID: start.id,
            sourceRunID: UUID().uuidString, causationID: "agent-direct-graph-" + String(repeating: "a", count: 64) + "-running-v1",
            selectedProjects: []
        ))
        for index in (limit + 1)...(limit + 24) { try await post(index) }
        let bounded = try await store.recentTimelinePage(ownerUserID: "alice", roomID: room.id, through: start,
            limit: 20, excludingTaskReceipts: true, maximumMessages: 37)
        XCTAssertEqual(bounded.messages.count, 37)
        XCTAssertEqual(bounded.nextCursorMessageID, bounded.messages.first?.id)
        XCTAssertTrue(bounded.hasMore)
        let all = try await store.pageRecentMessages(ownerUserID: "alice", roomID: room.id, limit: 500,
                                                     excludingTaskReceipts: true).messages
        await chat.load()
        XCTAssertEqual(chat.messages, Array(all.suffix(limit)))
        XCTAssertTrue(chat.hasOlderMessages)
        XCTAssertFalse(chat.hasNewerMessages)
        let anchor = await chat.loadOlderMessages()
        XCTAssertEqual(anchor, all[25].id)
        XCTAssertEqual(chat.messages, Array(all.dropFirst(5).prefix(limit)))
        await chat.loadOlderMessages()
        XCTAssertFalse(chat.hasOlderMessages)
        XCTAssertTrue(chat.hasNewerMessages)
        XCTAssertEqual(chat.messages, Array(all.prefix(limit)))
        let cancelled = Task {
            await chat.loadNewerMessages()
            await chat.returnToLatest()
        }
        cancelled.cancel()
        await cancelled.value
        XCTAssertEqual(chat.messages, Array(all.prefix(limit)))
        XCTAssertEqual(chat.scrollToLatestRequest, 0)
        XCTAssertFalse(chat.isLoadingHistory)
        XCTAssertNil(chat.errorMessage)
        try await post(limit + 25)
        await chat.load()
        XCTAssertEqual(chat.messages, Array(all.prefix(limit)), "A detached window cannot splice in a nonadjacent page")
        await chat.loadNewerMessages()
        XCTAssertEqual(chat.messages, Array(all.dropFirst(20).prefix(limit)))
        await chat.loadNewerMessages()
        XCTAssertFalse(chat.hasNewerMessages)
        XCTAssertEqual(chat.messages.last?.content, "line \(limit + 25)")
        XCTAssertEqual(chat.messages.count, limit)
        // A send can finish while an older page is still loading its previews.
        chat.isLoadingHistory = true
        try await post(limit + 26)
        await chat.returnToLatest()
        XCTAssertFalse(chat.isLoadingHistory)
        XCTAssertFalse(chat.hasNewerMessages)
        XCTAssertEqual(chat.messages.last?.content, "line \(limit + 26)")
        let reading = chat.messages
        chat.readingHistory = true
        try await post(limit + 27)
        await chat.load()
        XCTAssertEqual(chat.messages, reading)
        XCTAssertTrue(chat.hasNewerMessages)
        await chat.returnToLatest()
        XCTAssertFalse(chat.hasNewerMessages)
        XCTAssertTrue(chat.hasOlderMessages)
        XCTAssertEqual(chat.messages.last?.content, "line \(limit + 27)")
        XCTAssertEqual(chat.scrollToLatestRequest, 2)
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

    func testUnsentQueueReleasesOnlySavedAttachmentsAndCanRestoreDeferredFiles() async throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }
        let store = try await fixture.groupChatService.store()
        let root = fixture.groupChatService.composerDraftsURL
        let path = AgentChatDraftStorage.directory(root: root, owner: "alice", room: "full")
        let composer = await AgentChatComposerState.open(root: root, owner: "alice", room: "full", projects: [], store: store)
        composer.draftMessage = "newer"
        let limit = AgentChatDraftStorage.maximumCount
        for index in 0...limit {
            let attachment = ConversationAttachmentDraft(name: "a", mimeType: "text/plain", kind: .file, origin: .file,
                                                         data: Data([UInt8(index)]))
            composer.recover(.init(text: "draft \(index)", attachments: [attachment], mentions: [], projects: []),
                             currentProjects: [])
        }
        await composer.flush()
        XCTAssertEqual(composer.unsent.count, limit)
        XCTAssertEqual(composer.unsentCount, limit + 1)
        let disk = try await AgentChatDraftStorage.shared.read(path)
        XCTAssertEqual(disk?.unsent.count, limit)
        XCTAssertEqual(disk?.deferred.count, 1)
        XCTAssertFalse(composer.reservesEditor)
        let pending = composer.beginSubmission(projects: [])
        XCTAssertTrue(composer.reservesEditor)
        composer.recover(pending, currentProjects: [])
        XCTAssertFalse(composer.reservesEditor)
        XCTAssertEqual(composer.draftMessage, "newer")
        for index in 0...limit {
            composer.draftMessage = ""
            composer.attachments = []
            let projects = await composer.restoreAvailable()
            XCTAssertEqual(projects, [])
            XCTAssertEqual(composer.draftMessage, "draft \(index)")
            XCTAssertEqual(composer.attachments.first?.data, Data([UInt8(index)]))
            await composer.flush()
        }
        XCTAssertEqual(composer.unsentCount, 0)
    }

    func testLegacyFailedFilesAreBudgetedBeforeDecodingAndSurviveResave() async throws {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: path) }
        let data = Data(repeating: 7, count: AgentChatDraftStorage.maximumBytes / 2)
        let file = ConversationAttachmentDraft(name: "a", mimeType: "application/octet-stream", kind: .file, origin: .file, data: data)
        let old = AgentChatComposerState.Submission(text: "one", attachments: [file], mentions: [], projects: [])
        let next = AgentChatComposerState.Submission(text: "two", attachments: [file], mentions: [], projects: [])
        let storage = AgentChatDraftStorage.shared
        try await storage.save(.init(current: nil, pending: nil, unsent: [old, next]), to: path)
        let read = try await storage.read(path)
        let snapshot = try XCTUnwrap(read)
        XCTAssertEqual(snapshot.unsent.map(\.id), [old.id])
        XCTAssertEqual(snapshot.deferred.map(\.id), [next.id])
        try await storage.save(.init(current: nil, pending: nil, unsent: [], deferred: snapshot.deferred), to: path)
        let restored = try await storage.read(path)
        XCTAssertEqual(restored?.unsent.first?.id, next.id)
        XCTAssertEqual(restored?.unsent.first?.attachments.first?.data, data)
    }

    func testQueuedBytesLimitReservesEditorOnlyWhileSending() {
        let composer = AgentChatComposerState()
        let data = Data(repeating: 1, count: AgentChatDraftStorage.maximumBytes / 2)
        let file = ConversationAttachmentDraft(name: "a", mimeType: "text/plain", kind: .file, origin: .file, data: data)
        composer.draftMessage = "next"
        composer.recover(.init(text: "first", attachments: [file], mentions: [], projects: []), currentProjects: [])
        composer.attachments = [file]
        let pending = composer.beginSubmission(projects: [])
        XCTAssertTrue(composer.reservesEditor)
        composer.recover(pending, currentProjects: [])
        XCTAssertFalse(composer.reservesEditor)
        XCTAssertEqual(composer.unsent.count, 1)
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

    func testTypedRecipientCannotFallBackToPrefixOrReplacementAfterRestart() async throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }
        let store = try await fixture.groupChatService.store()
        func agent(_ name: String) async throws -> LocalAgentProfile {
            try await store.createAgent(ownerUserID: "alice", draft: .init(name: name, rolePrompt: "Role", modelConfigID: "m"))
        }
        let short = try await agent("产品")
        let original = try await agent("产品-经理")
        let group = try await store.createGroupChat(ownerUserID: "alice", name: "G", agentIDs: [short.id, original.id])
        func makeTeam() -> AgentGroupChatViewModel {
            AgentGroupChatViewModel(projectID: group.projectID, ownerUserID: "alice", service: fixture.groupChatService,
                scheduler: fixture.scheduler, builderService: fixture.builderService, projectsService: fixture.projectsService)
        }
        let text = "@产品-经理 请核对报价"
        var first: AgentGroupChatViewModel? = makeTeam()
        await first?.load()
        first?.draftMessage = text
        await first?.composerState.flush()
        first = nil
        _ = try await store.archiveAgent(ownerUserID: "alice", agentID: original.id, nowUnixMs: group.createdAtUnixMs + 100)
        let team = makeTeam()
        await team.load()
        XCTAssertEqual(team.composerState.typedTargets["产品-经理"], [original.id])
        await team.sendMessage()
        XCTAssertNotNil(team.errorMessage)
        XCTAssertEqual(team.draftMessage, text)
        let replacement = try await agent("产品-经理")
        let invited = await team.inviteAgent(agentID: replacement.id)
        XCTAssertTrue(invited)
        XCTAssertNil(team.resolvedMentionAgentIDs(in: text))
        let messages = try await store.listMessages(ownerUserID: "alice", roomID: group.id)
        XCTAssertTrue(messages.isEmpty)
        team.draftMessage = ""
        team.draftMessage = text
        XCTAssertEqual(team.resolvedMentionAgentIDs(in: text), [replacement.id])
        await team.composerState.flush()
    }

    func testRosterChangeFreezesTypedNamesIncludingSpaces() {
        let composer = AgentChatComposerState()
        composer.updateRoster(["alex": ["short"], "alex chen": ["original"]])
        composer.draftMessage = "@Alex Chen 核对"
        composer.updateRoster(["alex": ["short"]])
        XCTAssertEqual(composer.typedTargets, ["alex chen": ["original"]])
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
