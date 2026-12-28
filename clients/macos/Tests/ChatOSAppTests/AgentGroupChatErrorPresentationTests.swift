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
