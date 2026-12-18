import ChatOSCore
import ChatOSConnector
import Combine
import Foundation
import XCTest
@testable import ChatOSApp

extension ConversationSessionViewModelTests {
    func testTaskGraphAvailabilityCachesAreRemovedWithDiscardedTurns() async throws {
        let historyStore = ConversationHistoryStore()
        let optimistic = ConversationRemoteServiceStub.turn(revision: 0)
        let viewModel = ConversationSessionViewModel(
            sessionID: "session-1",
            initialTurns: [optimistic],
            historyStore: historyStore
        )

        try await waitUntil {
            viewModel.taskGraphAvailabilityCacheEntryCount == 1
        }
        await historyStore.discardOptimisticTurn(
            sessionID: "session-1",
            turnID: optimistic.id
        )
        await viewModel.refreshSnapshot()

        XCTAssertTrue(viewModel.turns.isEmpty)
        XCTAssertEqual(viewModel.taskGraphAvailabilityCacheEntryCount, 0)
    }

    func testPageGraphAvailabilityChangesWithoutRevisionOrGraphReads() async throws {
        var turn = ConversationRemoteServiceStub.turn(revision: 1)
        turn.messageTaskLookup = MessageTaskLookup(
            sessionID: turn.sessionID, turnID: turn.id, sourceUserMessageID: turn.userMessage.id
        )
        turn.hasStoredTaskGraph = false
        let service = DelayedMessageTaskGraphServiceStub()
        let model = ConversationSessionViewModel(
            sessionID: turn.sessionID, initialTurns: [turn], historyStore: ConversationHistoryStore(),
            messageTaskGraphService: service
        )
        try await waitUntil { model.taskGraphAvailabilityCacheEntryCount == 1 }
        XCTAssertFalse(model.hasTaskGraph(for: turn))
        turn.hasStoredTaskGraph = true
        model.resolveTaskGraphAvailability(for: turn)
        XCTAssertTrue(model.hasTaskGraph(for: turn))
        turn.isTaskGraphAvailable = false
        model.resolveTaskGraphAvailability(for: turn)
        XCTAssertFalse(model.hasTaskGraph(for: turn))
        let count = await service.requestCount()
        XCTAssertEqual(count, 0)
    }

    func testTaskActivityRechecksOnlyTheMissingTurnAtTheSameRevision() async throws {
        let history = TaskAvailabilityHistoryStub()
        let realtime = ConversationRealtimeServiceStub()
        let service = DelayedMessageTaskGraphServiceStub()
        let model = ConversationSessionViewModel(
            sessionID: "session-1", initialTurns: [], historyStore: ConversationHistoryStore(),
            remoteService: history, realtimeService: realtime, messageTaskGraphService: service
        )
        model.activate()
        defer { model.deactivate() }
        try await waitUntil {
            let subscribed = await realtime.hasSubscriber(sessionID: "session-1")
            return subscribed && model.turns.first?.hasStoredTaskGraph == false
        }
        let turn = try XCTUnwrap(model.turns.first)
        XCTAssertFalse(model.hasTaskGraph(for: turn))
        var signal = Self.reconcileSignal(id: "task-activity")
        signal.kind = .updated
        signal.taskGraphTurnIDs = ["turn-1", "not-loaded"]
        await realtime.yield(signal)
        try await waitUntil { model.hasTaskGraph(for: turn) }
        XCTAssertEqual(model.turns.first?.revision, turn.revision)
        let targets = await history.targets
        let probes = await service.requestCount()
        XCTAssertEqual(targets, [["turn-1"]])
        XCTAssertEqual(probes, 0)
    }

    func testPageGraphAvailabilitySupersedesEarlierLookup() async throws {
        var turn = ConversationRemoteServiceStub.turn(revision: 1)
        turn.messageTaskLookup = MessageTaskLookup(
            sessionID: turn.sessionID, turnID: turn.id, sourceUserMessageID: turn.userMessage.id
        )
        let service = DelayedMessageTaskGraphServiceStub()
        let model = ConversationSessionViewModel(
            sessionID: turn.sessionID, initialTurns: [turn], historyStore: ConversationHistoryStore(),
            messageTaskGraphService: service
        )
        try await waitUntil { await service.requestCount() == 1 }
        turn.hasStoredTaskGraph = false
        model.resolveTaskGraphAvailability(for: turn)
        XCTAssertTrue(model.taskGraphAvailabilityState.activeTokens.isEmpty)
        await service.resumeNextRequest()
        await Task.yield()
        XCTAssertFalse(model.hasTaskGraph(for: turn))
    }

    func testRuntimeUnavailableRejectsLateTaskGraphAvailabilityAndReadyRetries() async throws {
        var turn = ConversationRemoteServiceStub.turn(revision: 1)
        turn.messageTaskLookup = MessageTaskLookup(
            sessionID: turn.sessionID,
            turnID: turn.id,
            sourceUserMessageID: turn.userMessage.id
        )
        let graphService = DelayedMessageTaskGraphServiceStub()
        let viewModel = ConversationSessionViewModel(
            sessionID: "session-1",
            initialTurns: [turn],
            historyStore: ConversationHistoryStore(),
            messageTaskGraphService: graphService
        )
        try await waitUntil {
            await graphService.requestCount() == 1
        }

        viewModel.localAgentRuntimeDidBecomeUnavailable()
        await graphService.resumeNextRequest()
        try await Task.sleep(for: .milliseconds(30))

        XCTAssertFalse(viewModel.hasTaskGraph(for: turn))
        XCTAssertTrue(viewModel.taskGraphAvailabilityState.activeTokens.isEmpty)

        viewModel.localAgentRuntimeDidBecomeReady()
        try await waitUntil {
            await graphService.requestCount() == 2
        }
        await graphService.resumeNextRequest()
        try await waitUntil {
            viewModel.hasTaskGraph(for: turn)
        }

        XCTAssertTrue(viewModel.taskGraphAvailabilityState.activeTokens.isEmpty)
    }

    func testMainChatTaskCancellationUsesCallbackIdentityAndClearsBusyState() async throws {
        let service = TaskCancellationMessageTaskGraphServiceStub()
        var turn = ConversationRemoteServiceStub.turn(revision: 1)
        let reply = ConversationAssistantReply(
            message: ChatMessage(
                id: "task-reply",
                role: .assistant,
                text: "任务仍在执行",
                createdAt: Date(timeIntervalSince1970: 2)
            ),
            taskCallback: TaskExecutionCallbackReference(
                taskID: "task-running",
                runID: "run-running",
                status: "running",
                sourceSessionID: "source-session",
                sourceTurnID: "source-turn",
                sourceUserMessageID: "source-message"
            )
        )
        turn.assistantReplies = [reply]
        let viewModel = ConversationSessionViewModel(
            sessionID: turn.sessionID,
            initialTurns: [turn],
            historyStore: ConversationHistoryStore(),
            messageTaskGraphService: service
        )

        viewModel.cancelTask(for: turn, reply: reply)
        XCTAssertTrue(viewModel.isCancellingTask("task-running"))
        try await waitUntil { await service.cancelledTaskID() == "task-running" }
        try await waitUntil { !viewModel.isCancellingTask("task-running") }

        let cancelledMessageID = await service.cancelledMessageID()
        let cancelledLookup = await service.cancelledLookup()
        let cancellationReason = await service.cancellationReason()
        XCTAssertEqual(cancelledMessageID, turn.userMessage.id)
        XCTAssertEqual(cancelledLookup, MessageTaskLookup(
            sessionID: "source-session",
            turnID: "source-turn",
            sourceUserMessageID: "source-message"
        ))
        XCTAssertEqual(cancellationReason, "user requested cancellation from main chat")
        XCTAssertNil(viewModel.taskCancellationError)
    }

    func testMainChatTaskRecoveryRestartsCallbackTaskAndClearsBusyState() async throws {
        let service = TaskCancellationMessageTaskGraphServiceStub()
        var turn = ConversationRemoteServiceStub.turn(revision: 1)
        let reply = ConversationAssistantReply(
            message: ChatMessage(
                id: "task-reply",
                role: .assistant,
                text: "任务长时间没有进展",
                createdAt: Date(timeIntervalSince1970: 2)
            ),
            taskCallback: TaskExecutionCallbackReference(
                taskID: "task-running",
                runID: "run-running",
                status: "running",
                sourceSessionID: "source-session",
                sourceTurnID: "source-turn",
                sourceUserMessageID: "source-message"
            )
        )
        turn.assistantReplies = [reply]
        let viewModel = ConversationSessionViewModel(
            sessionID: turn.sessionID,
            initialTurns: [turn],
            historyStore: ConversationHistoryStore(),
            messageTaskGraphService: service
        )

        viewModel.recoverTask(for: turn, reply: reply)
        XCTAssertTrue(viewModel.isRecoveringTask("task-running"))
        try await waitUntil { await service.restartedTaskID() == "task-running" }
        try await waitUntil { !viewModel.isRecoveringTask("task-running") }

        let lookup = await service.restartedLookup()
        XCTAssertEqual(lookup, MessageTaskLookup(
            sessionID: "source-session",
            turnID: "source-turn",
            sourceUserMessageID: "source-message"
        ))
        XCTAssertNil(viewModel.taskRecoveryError)
    }

    func testDeactivateRejectsLateViewportMutationPresentation() async throws {
        let historyStore = DelayedViewportHistoryStore()
        await historyStore.seedUnreadTurn()
        let viewModel = ConversationSessionViewModel(
            sessionID: "session-1",
            initialTurns: [],
            historyStore: historyStore,
            localAgentRuntimeReady: false
        )
        try await waitUntil {
            viewModel.unreadNewerCount == 1
        }
        viewModel.activate()
        viewModel.markNewerContentRead()
        try await waitUntil {
            await historyStore.hasDelayedMarkRead()
        }

        viewModel.deactivate()
        await historyStore.resumeMarkRead()
        try await Task.sleep(for: .milliseconds(30))

        XCTAssertEqual(viewModel.unreadNewerCount, 1)
        XCTAssertTrue(viewModel.viewportMutationState.activeTokens.isEmpty)

        await viewModel.refreshSnapshot()
        XCTAssertEqual(viewModel.unreadNewerCount, 0)
    }

    func testDelayedViewportMutationDoesNotRetainConversation() async throws {
        let historyStore = DelayedViewportHistoryStore()
        await historyStore.seedUnreadTurn()
        var viewModel: ConversationSessionViewModel? = ConversationSessionViewModel(
            sessionID: "session-1",
            initialTurns: [],
            historyStore: historyStore,
            localAgentRuntimeReady: false
        )
        weak let weakViewModel = viewModel
        try await waitUntil {
            viewModel?.unreadNewerCount == 1
                && viewModel?.bootstrapState.activeToken == nil
        }
        viewModel?.activate()
        viewModel?.markNewerContentRead()
        try await waitUntil {
            await historyStore.hasDelayedMarkRead()
        }
        viewModel = nil

        XCTAssertNil(weakViewModel)

        await historyStore.resumeMarkRead()
        try await Task.sleep(for: .milliseconds(30))
        XCTAssertNil(weakViewModel)
    }

    func testDeactivateStopsRealtimeSubscription() async throws {
        let realtimeService = ConversationRealtimeServiceStub()
        let viewModel = ConversationSessionViewModel(
            sessionID: "session-1",
            initialTurns: [],
            historyStore: ConversationHistoryStore(),
            realtimeService: realtimeService
        )
        viewModel.activate()
        try await waitUntil {
            await realtimeService.hasSubscriber(sessionID: "session-1")
        }

        viewModel.deactivate()

        try await waitUntil {
            await realtimeService.wasTerminated(sessionID: "session-1")
        }
    }

    func testRealtimeSubscriptionDoesNotRetainConversation() async throws {
        let realtimeService = ConversationRealtimeServiceStub()
        var viewModel: ConversationSessionViewModel? = ConversationSessionViewModel(
            sessionID: "session-1",
            initialTurns: [],
            historyStore: ConversationHistoryStore(),
            realtimeService: realtimeService
        )
        weak let weakViewModel = viewModel
        viewModel?.activate()
        try await waitUntil {
            await realtimeService.hasSubscriber(sessionID: "session-1")
        }
        viewModel = nil

        XCTAssertNil(weakViewModel)
        try await waitUntil {
            await realtimeService.wasTerminated(sessionID: "session-1")
        }
    }

    func testDeactivateRejectsLateHistoryRefreshPresentation() async throws {
        let remoteService = ConversationRemoteServiceStub()
        await remoteService.setFetchDelay(milliseconds: 300)
        let viewModel = ConversationSessionViewModel(
            sessionID: "session-1",
            initialTurns: [],
            historyStore: ConversationHistoryStore(),
            remoteService: remoteService
        )
        viewModel.activate()
        try await waitUntil {
            await remoteService.requestCount() == 1
        }

        viewModel.deactivate()
        try await Task.sleep(for: .milliseconds(350))

        XCTAssertTrue(viewModel.turns.isEmpty)
        XCTAssertNil(viewModel.historyError)
        XCTAssertFalse(viewModel.isRefreshing)
    }

    func testDeactivateRejectsLateOlderHistoryPage() async throws {
        let remoteService = DelayedOlderConversationRemoteServiceStub()
        let viewModel = ConversationSessionViewModel(
            sessionID: "session-1",
            initialTurns: [],
            historyStore: ConversationHistoryStore(),
            remoteService: remoteService
        )
        viewModel.activate()
        try await waitUntil {
            viewModel.hasOlder && viewModel.turns.map(\.id) == ["turn-current"]
        }
        viewModel.loadOlder()
        try await waitUntil {
            await remoteService.hasDelayedOlderRequest()
        }

        viewModel.deactivate()
        await remoteService.resumeOlderRequest()
        try await Task.sleep(for: .milliseconds(30))

        XCTAssertEqual(viewModel.turns.map(\.id), ["turn-current"])
        XCTAssertFalse(viewModel.isLoadingOlder)
        XCTAssertNil(viewModel.historyError)
    }

    func testDelayedOlderHistoryPageDoesNotRetainConversation() async throws {
        let remoteService = DelayedOlderConversationRemoteServiceStub()
        var viewModel: ConversationSessionViewModel? = ConversationSessionViewModel(
            sessionID: "session-1",
            initialTurns: [],
            historyStore: ConversationHistoryStore(),
            remoteService: remoteService
        )
        weak let weakViewModel = viewModel
        viewModel?.activate()
        try await waitUntil {
            viewModel?.hasOlder == true
                && viewModel?.turns.map(\.id) == ["turn-current"]
        }
        viewModel?.loadOlder()
        try await waitUntil {
            await remoteService.hasDelayedOlderRequest()
        }
        viewModel = nil

        XCTAssertNil(weakViewModel)

        await remoteService.resumeOlderRequest()
        try await Task.sleep(for: .milliseconds(30))
        XCTAssertNil(weakViewModel)
    }

    func testStalePromptRefreshCannotOverwriteSubmittedPrompt() async throws {
        let promptService = DelayedAskUserPromptServiceStub()
        let viewModel = ConversationSessionViewModel(
            sessionID: "session-1",
            initialTurns: [],
            historyStore: ConversationHistoryStore(),
            askUserPromptService: promptService
        )

        try await waitUntil {
            viewModel.askUserPrompts.first?.status == .pending
        }
        let prompt = try XCTUnwrap(viewModel.askUserPrompts.first)
        let refreshTask = Task { await viewModel.refreshAskUserPrompts() }
        try await waitUntil {
            await promptService.hasDelayedFetch()
        }

        viewModel.submitAskUserPrompt(prompt, submission: .init())
        try await waitUntil {
            viewModel.askUserPrompts.first?.status == .ok
        }
        await promptService.resumeDelayedFetch()
        await refreshTask.value

        XCTAssertEqual(viewModel.askUserPrompts.first?.status, .ok)
    }

    func testAskUserSubmitIsExclusivePerPrompt() async throws {
        let promptService = DelayedAskUserPromptServiceStub()
        let viewModel = ConversationSessionViewModel(
            sessionID: "session-1",
            initialTurns: [],
            historyStore: ConversationHistoryStore(),
            askUserPromptService: promptService
        )
        try await waitUntil {
            viewModel.askUserPrompts.first?.status == .pending
        }
        let prompt = try XCTUnwrap(viewModel.askUserPrompts.first)
        await promptService.delayNextSubmit()

        viewModel.submitAskUserPrompt(prompt, submission: .init())
        viewModel.submitAskUserPrompt(prompt, submission: .init())
        try await waitUntil { await promptService.hasDelayedSubmit() }

        XCTAssertTrue(viewModel.isSubmitting(promptID: prompt.id))
        let submitCallCount = await promptService.submitCallCount()
        XCTAssertEqual(submitCallCount, 1)
        await promptService.resumeDelayedSubmit()
        try await waitUntil { !viewModel.isSubmitting(promptID: prompt.id) }
        XCTAssertEqual(viewModel.askUserPrompts.first?.status, .ok)
    }
}

private actor TaskAvailabilityHistoryStub: ConversationRemoteServicing {
    private(set) var targets: [[String]] = []

    func fetchHistory(_ query: ConversationHistoryQuery) async -> HistoryPage {
        if let ids = query.localTurnIDs { targets.append(ids) }
        var turn = ConversationRemoteServiceStub.turn(revision: 1)
        turn.messageTaskLookup = MessageTaskLookup(
            sessionID: turn.sessionID, turnID: turn.id, sourceUserMessageID: turn.userMessage.id
        )
        turn.hasStoredTaskGraph = query.localTurnIDs != nil
        return HistoryPage(
            turns: [turn], olderCursor: nil, hasOlder: false,
            snapshotRevision: 1, requestGeneration: query.requestGeneration
        )
    }

    func issueWebSocketTicket() async -> String { "ticket" }
}
