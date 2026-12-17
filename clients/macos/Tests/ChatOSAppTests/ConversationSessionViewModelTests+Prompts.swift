import ChatOSCore
import ChatOSConnector
import Combine
import Foundation
import XCTest
@testable import ChatOSApp

extension ConversationSessionViewModelTests {
    func testExternalPromptResolutionReplacesPendingPrompt() async throws {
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
        var resolvedPrompt = try XCTUnwrap(viewModel.askUserPrompts.first)
        resolvedPrompt.status = .ok

        viewModel.applyExternalAskUserPromptResolution(resolvedPrompt)

        XCTAssertEqual(viewModel.askUserPrompts.first?.status, .ok)
    }

    func testExternalPromptResolutionRejectsStaleRefresh() async throws {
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
        let refreshTask = Task { await viewModel.refreshAskUserPrompts() }
        try await waitUntil {
            await promptService.hasDelayedFetch()
        }
        var resolvedPrompt = try XCTUnwrap(viewModel.askUserPrompts.first)
        resolvedPrompt.status = .canceled

        viewModel.applyExternalAskUserPromptResolution(resolvedPrompt)
        await promptService.resumeDelayedFetch()
        await refreshTask.value

        XCTAssertEqual(viewModel.askUserPrompts.first?.status, .canceled)
    }

    func testFailedAskUserSubmitRecoveryDoesNotRetainConversation() async throws {
        let promptService = DelayedAskUserPromptServiceStub()
        var viewModel: ConversationSessionViewModel? = ConversationSessionViewModel(
            sessionID: "session-1",
            initialTurns: [],
            historyStore: ConversationHistoryStore(),
            askUserPromptService: promptService
        )
        weak let weakViewModel = viewModel
        try await waitUntil {
            viewModel?.askUserPrompts.first?.status == .pending
                && viewModel?.bootstrapState.activeToken == nil
        }
        let prompt = try XCTUnwrap(viewModel?.askUserPrompts.first)
        await promptService.failNextSubmit()

        viewModel?.submitAskUserPrompt(prompt, submission: .init())
        try await waitUntil {
            await promptService.hasDelayedFetch()
        }
        XCTAssertNotNil(viewModel?.askUserPromptErrors[prompt.id])
        XCTAssertEqual(viewModel?.isSubmitting(promptID: prompt.id), true)
        viewModel = nil

        XCTAssertNil(weakViewModel)

        await promptService.resumeDelayedFetch()
        try await Task.sleep(for: .milliseconds(30))
        XCTAssertNil(weakViewModel)
    }

    func testFailedAskUserCancelRecoveryDoesNotRetainConversation() async throws {
        let promptService = DelayedAskUserPromptServiceStub()
        var viewModel: ConversationSessionViewModel? = ConversationSessionViewModel(
            sessionID: "session-1",
            initialTurns: [],
            historyStore: ConversationHistoryStore(),
            askUserPromptService: promptService
        )
        weak let weakViewModel = viewModel
        try await waitUntil {
            viewModel?.askUserPrompts.first?.status == .pending
                && viewModel?.bootstrapState.activeToken == nil
        }
        let prompt = try XCTUnwrap(viewModel?.askUserPrompts.first)
        await promptService.failNextCancel()

        viewModel?.cancelAskUserPrompt(prompt)
        try await waitUntil {
            await promptService.hasDelayedFetch()
        }
        XCTAssertNotNil(viewModel?.askUserPromptErrors[prompt.id])
        XCTAssertEqual(viewModel?.isSubmitting(promptID: prompt.id), true)
        viewModel = nil

        XCTAssertNil(weakViewModel)

        await promptService.resumeDelayedFetch()
        try await Task.sleep(for: .milliseconds(30))
        XCTAssertNil(weakViewModel)
    }

    func testRuntimeUnavailableRejectsLateAskUserAction() async throws {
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
        try await waitUntil { await promptService.hasDelayedSubmit() }

        viewModel.localAgentRuntimeDidBecomeUnavailable()
        XCTAssertFalse(viewModel.isSubmitting(promptID: prompt.id))
        XCTAssertTrue(viewModel.askUserPromptErrors.isEmpty)
        await promptService.resumeDelayedSubmit()
        try await Task.sleep(for: .milliseconds(30))

        XCTAssertEqual(viewModel.askUserPrompts.first?.status, .pending)
        XCTAssertFalse(viewModel.isSubmitting(promptID: prompt.id))
        XCTAssertTrue(viewModel.askUserPromptErrors.isEmpty)
    }

    func testPromptFocusWaitsForPromptRefreshBeforeNavigating() async throws {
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

        viewModel.focusAfterRefreshingAskUserPrompts(
            turnID: "turn-1",
            promptID: "prompt-1",
            taskID: "task-1",
            runID: "run-1"
        )
        try await waitUntil {
            await promptService.hasDelayedFetch()
        }
        XCTAssertNil(viewModel.focusRequest)

        await promptService.resumeDelayedFetch()
        try await waitUntil {
            viewModel.focusRequest?.promptID == "prompt-1"
        }

        XCTAssertEqual(viewModel.focusRequest?.turnID, "turn-1")
        XCTAssertEqual(viewModel.focusRequest?.promptID, "prompt-1")
        XCTAssertEqual(viewModel.focusRequest?.taskID, "task-1")
        XCTAssertEqual(viewModel.focusRequest?.runID, "run-1")
    }

    func testDelayedPromptFocusRefreshDoesNotRetainConversation() async throws {
        let promptService = DelayedAskUserPromptServiceStub()
        var viewModel: ConversationSessionViewModel? = ConversationSessionViewModel(
            sessionID: "session-1",
            initialTurns: [],
            historyStore: ConversationHistoryStore(),
            askUserPromptService: promptService
        )
        weak let weakViewModel = viewModel
        try await waitUntil {
            viewModel?.askUserPrompts.first?.status == .pending
                && viewModel?.bootstrapState.activeToken == nil
        }

        viewModel?.focusAfterRefreshingAskUserPrompts(
            turnID: "turn-1",
            promptID: "prompt-1",
            taskID: "task-1",
            runID: "run-1"
        )
        try await waitUntil {
            await promptService.hasDelayedFetch()
        }
        viewModel = nil

        XCTAssertNil(weakViewModel)

        await promptService.resumeDelayedFetch()
        try await Task.sleep(for: .milliseconds(30))
        XCTAssertNil(weakViewModel)
    }

    func testNewFocusRequestRejectsDelayedPromptFocus() async throws {
        let promptService = DelayedAskUserPromptServiceStub()
        let viewModel = ConversationSessionViewModel(
            sessionID: "session-1",
            initialTurns: [],
            historyStore: ConversationHistoryStore(),
            askUserPromptService: promptService
        )
        try await waitUntil {
            viewModel.askUserPrompts.first?.status == .pending
                && viewModel.bootstrapState.activeToken == nil
        }

        viewModel.focusAfterRefreshingAskUserPrompts(
            turnID: "turn-old",
            promptID: "prompt-1",
            taskID: nil,
            runID: nil
        )
        try await waitUntil {
            await promptService.hasDelayedFetch()
        }
        viewModel.focusAfterRefreshingAskUserPrompts(
            turnID: "turn-new",
            promptID: nil,
            taskID: "task-new",
            runID: nil
        )

        XCTAssertEqual(viewModel.focusRequest?.turnID, "turn-new")
        XCTAssertEqual(viewModel.focusRequest?.taskID, "task-new")

        await promptService.resumeDelayedFetch()
        try await Task.sleep(for: .milliseconds(30))

        XCTAssertEqual(viewModel.focusRequest?.turnID, "turn-new")
        XCTAssertEqual(viewModel.focusRequest?.taskID, "task-new")
    }

    func testActivateRefreshesAskUserPromptsMissedWhileConversationWasInactive() async throws {
        let promptService = DelayedAskUserPromptServiceStub()
        let viewModel = ConversationSessionViewModel(
            sessionID: "session-1",
            initialTurns: [],
            historyStore: ConversationHistoryStore(),
            askUserPromptService: promptService
        )
        try await waitUntil {
            await promptService.fetchCallCount() == 1
        }

        viewModel.activate()

        try await waitUntil {
            await promptService.hasDelayedFetch()
        }
        let fetchCallCount = await promptService.fetchCallCount()
        XCTAssertEqual(fetchCallCount, 2)
        await promptService.resumeDelayedFetch()
        try await waitUntil {
            viewModel.askUserPrompts.first?.status == .pending
        }
    }

    func testDeactivateRejectsLateActivationPromptRefresh() async throws {
        let promptService = DelayedAskUserPromptServiceStub()
        let viewModel = ConversationSessionViewModel(
            sessionID: "session-1",
            initialTurns: [],
            historyStore: ConversationHistoryStore(),
            askUserPromptService: promptService
        )
        try await waitUntil {
            await promptService.fetchCallCount() == 1
                && viewModel.askUserPrompts.first?.status == .pending
        }
        viewModel.askUserPrompts = []

        viewModel.activate()
        try await waitUntil {
            await promptService.hasDelayedFetch()
        }
        viewModel.deactivate()
        await promptService.resumeDelayedFetch()
        try await Task.sleep(for: .milliseconds(30))

        XCTAssertTrue(viewModel.askUserPrompts.isEmpty)
        XCTAssertNil(viewModel.askUserPromptLifecycleState.activeRefreshToken)
    }

    func testDelayedActivationPromptRefreshDoesNotRetainConversation() async throws {
        let promptService = DelayedAskUserPromptServiceStub()
        var viewModel: ConversationSessionViewModel? = ConversationSessionViewModel(
            sessionID: "session-1",
            initialTurns: [],
            historyStore: ConversationHistoryStore(),
            askUserPromptService: promptService
        )
        weak let weakViewModel = viewModel
        try await waitUntil {
            await promptService.fetchCallCount() == 1
                && viewModel?.bootstrapState.activeToken == nil
        }

        viewModel?.activate()
        try await waitUntil {
            await promptService.hasDelayedFetch()
        }
        viewModel = nil

        XCTAssertNil(weakViewModel)

        await promptService.resumeDelayedFetch()
        try await Task.sleep(for: .milliseconds(30))
        XCTAssertNil(weakViewModel)
    }

    static func reconcileSignal(id: String) -> ConversationRealtimeSignal {
        ConversationRealtimeSignal(
            eventID: id,
            eventSequence: 0,
            sessionID: "session-1",
            turnID: nil,
            kind: .reconcile,
            eventName: "conversation.reconcile",
            timestamp: "2026-09-03T08:00:00Z"
        )
    }

    func waitUntil(
        timeoutIterations: Int = 100,
        condition: @escaping @MainActor () async -> Bool
    ) async throws {
        for _ in 0..<timeoutIterations {
            if await condition() { return }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTFail("Timed out waiting for asynchronous conversation state")
    }
}
