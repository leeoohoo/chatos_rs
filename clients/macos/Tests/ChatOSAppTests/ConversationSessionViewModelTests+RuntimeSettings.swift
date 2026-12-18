import ChatOSCore
import ChatOSConnector
import Foundation
import XCTest
@testable import ChatOSApp

extension ConversationSessionViewModelTests {
    func testRuntimeBecomingReadyReloadsModelsAfterInitialBootstrapFailure() async throws {
        let runtimeSettings = RecoveringRuntimeSettingsServiceStub()
        let viewModel = ConversationSessionViewModel(
            sessionID: "session-1",
            initialTurns: [],
            historyStore: ConversationHistoryStore(),
            localAgentRuntimeReady: false,
            runtimeSettingsService: runtimeSettings
        )

        try await Task.sleep(for: .milliseconds(50))
        XCTAssertNil(viewModel.runtimeSettingsError)
        XCTAssertTrue(viewModel.availableModels.isEmpty)

        viewModel.localAgentRuntimeDidBecomeReady()
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertNil(viewModel.runtimeSettingsError)

        await runtimeSettings.configure()
        viewModel.localAgentRuntimeDidBecomeReady()

        try await waitUntil {
            viewModel.runtimeSettingsError == nil
                && viewModel.availableModels.map(\.id) == ["model-1"]
                && viewModel.selectedModelID == "model-1"
        }
    }

    func testReadyRecoveryDoesNotDuplicateRuntimeLoadsWithDeferredBootstrap() async throws {
        let runtimeSettings = DelayedRuntimeSettingsServiceStub()
        let viewModel = ConversationSessionViewModel(
            sessionID: "session-1",
            initialTurns: [],
            historyStore: ConversationHistoryStore(),
            localAgentRuntimeReady: false,
            runtimeSettingsService: runtimeSettings
        )

        viewModel.localAgentRuntimeDidBecomeReady()
        try await waitUntil {
            await runtimeSettings.pendingRequestCount() >= 2
        }
        try await Task.sleep(for: .milliseconds(30))

        let pendingRequestCount = await runtimeSettings.pendingRequestCount()
        XCTAssertEqual(pendingRequestCount, 2)

        await runtimeSettings.resumeRequests()
        try await waitUntil {
            viewModel.availableModels.map(\.id) == ["model-1"]
                && viewModel.selectedModelID == "model-1"
        }
        XCTAssertNil(viewModel.bootstrapState.activeToken)
    }

    func testDelayedBootstrapRuntimeLoadDoesNotRetainConversation() async throws {
        let runtimeSettings = DelayedRuntimeSettingsServiceStub()
        var viewModel: ConversationSessionViewModel? = ConversationSessionViewModel(
            sessionID: "session-1",
            initialTurns: [],
            historyStore: ConversationHistoryStore(),
            runtimeSettingsService: runtimeSettings
        )
        weak let weakViewModel = viewModel
        try await waitUntil {
            await runtimeSettings.pendingRequestCount() >= 2
        }
        viewModel = nil

        XCTAssertNil(weakViewModel)

        await runtimeSettings.resumeRequests()
        try await Task.sleep(for: .milliseconds(30))
        XCTAssertNil(weakViewModel)
    }

    func testDelayedReadyRecoveryDoesNotRetainConversation() async throws {
        let runtimeSettings = DelayedRuntimeSettingsServiceStub()
        var viewModel: ConversationSessionViewModel? = ConversationSessionViewModel(
            sessionID: "session-1",
            initialTurns: [],
            historyStore: ConversationHistoryStore(),
            localAgentRuntimeReady: false,
            runtimeSettingsService: runtimeSettings
        )
        weak let weakViewModel = viewModel
        try await waitUntil {
            viewModel?.bootstrapState.activeToken == nil
        }

        viewModel?.localAgentRuntimeDidBecomeReady()
        try await waitUntil {
            await runtimeSettings.pendingRequestCount() >= 2
        }
        viewModel = nil

        XCTAssertNil(weakViewModel)

        await runtimeSettings.resumeRequests()
        try await Task.sleep(for: .milliseconds(30))
        XCTAssertNil(weakViewModel)
    }

    func testRuntimeUnavailableRejectsLateReadyRecovery() async throws {
        let remoteService = ConversationRemoteServiceStub()
        let runtimeSettings = DelayedRuntimeSettingsServiceStub()
        let viewModel = ConversationSessionViewModel(
            sessionID: "session-1",
            initialTurns: [],
            historyStore: ConversationHistoryStore(),
            localAgentRuntimeReady: false,
            remoteService: remoteService,
            runtimeSettingsService: runtimeSettings
        )
        viewModel.activate()
        viewModel.localAgentRuntimeDidBecomeReady()
        try await waitUntil {
            await runtimeSettings.pendingRequestCount() >= 2
        }
        XCTAssertNotNil(viewModel.runtimeSettingsLoadState.activeToken)

        viewModel.localAgentRuntimeDidBecomeUnavailable()
        XCTAssertNil(viewModel.runtimeSettingsLoadState.activeToken)
        await runtimeSettings.resumeRequests()
        try await Task.sleep(for: .milliseconds(300))

        let requestCount = await remoteService.requestCount()
        XCTAssertFalse(viewModel.isLocalAgentRuntimeReady)
        XCTAssertEqual(requestCount, 0)
        XCTAssertNil(viewModel.runtimeSettingsLoadState.activeToken)
    }

    func testNewReadyRecoveryRejectsOlderLateCompletion() async throws {
        let remoteService = ConversationRemoteServiceStub()
        let runtimeSettings = DelayedRuntimeSettingsServiceStub()
        let viewModel = ConversationSessionViewModel(
            sessionID: "session-1",
            initialTurns: [],
            historyStore: ConversationHistoryStore(),
            localAgentRuntimeReady: false,
            remoteService: remoteService,
            runtimeSettingsService: runtimeSettings
        )
        try await Task.sleep(for: .milliseconds(50))
        viewModel.activate()

        viewModel.localAgentRuntimeDidBecomeReady()
        try await waitUntil {
            await runtimeSettings.pendingRequestCount() >= 2
        }
        viewModel.localAgentRuntimeDidBecomeReady()
        try await waitUntil {
            await runtimeSettings.pendingRequestCount() >= 4
        }

        await runtimeSettings.resumeRequests()
        try await waitUntil {
            await remoteService.requestCount() == 1
        }
        try await Task.sleep(for: .milliseconds(50))

        let requestCount = await remoteService.requestCount()
        XCTAssertEqual(requestCount, 1)
        XCTAssertNil(viewModel.runtimeRecoveryState.activeToken)
    }

    func testNewRuntimeSettingsMutationRejectsOlderModelResponse() async throws {
        let runtimeSettings = RacingRuntimeSettingsServiceStub()
        let viewModel = ConversationSessionViewModel(
            sessionID: "session-1",
            initialTurns: [],
            historyStore: ConversationHistoryStore(),
            runtimeSettingsService: runtimeSettings
        )
        try await waitUntil {
            viewModel.availableModels.count == 3
                && viewModel.selectedModelID == "model-1"
        }

        viewModel.setSelectedModelID("model-2")
        try await waitUntil {
            await runtimeSettings.hasDelayedModelUpdate()
        }
        viewModel.setSelectedModelID("model-3")
        try await waitUntil {
            viewModel.selectedModelID == "model-3"
                && !viewModel.isUpdatingRuntimeSettings
        }
        await runtimeSettings.resumeDelayedModelUpdate()
        try await Task.sleep(for: .milliseconds(30))

        XCTAssertEqual(viewModel.selectedModelID, "model-3")
        XCTAssertNil(viewModel.runtimeSettingsError)
        XCTAssertFalse(viewModel.isUpdatingRuntimeSettings)
    }

    func testFailedSupersedingModelChangeRestoresConfirmedSelection() async throws {
        let service = RacingRuntimeSettingsServiceStub(failingModelID: "model-3")
        let session = ConversationSessionViewModel(
            sessionID: "session-1",
            initialTurns: [],
            historyStore: ConversationHistoryStore(),
            runtimeSettingsService: service
        )
        try await waitUntil { session.selectedModelID == "model-1" }
        session.setSelectedModelID("model-2")
        try await waitUntil { await service.hasDelayedModelUpdate() }
        session.setSelectedModelID("model-3")
        await service.resumeDelayedModelUpdate()
        try await waitUntil { !session.isUpdatingRuntimeSettings }

        XCTAssertEqual(session.selectedModelID, "model-1")
        XCTAssertNotNil(session.runtimeSettingsError)
    }

    func testDelayedRuntimeSettingsMutationDoesNotRetainConversation() async throws {
        let runtimeSettings = RacingRuntimeSettingsServiceStub()
        var viewModel: ConversationSessionViewModel? = ConversationSessionViewModel(
            sessionID: "session-1",
            initialTurns: [],
            historyStore: ConversationHistoryStore(),
            runtimeSettingsService: runtimeSettings
        )
        weak let weakViewModel = viewModel
        try await waitUntil {
            viewModel?.availableModels.count == 3
                && viewModel?.bootstrapState.activeToken == nil
        }

        viewModel?.setSelectedModelID("model-2")
        try await waitUntil {
            await runtimeSettings.hasDelayedModelUpdate()
        }
        viewModel = nil

        XCTAssertNil(weakViewModel)

        await runtimeSettings.resumeDelayedModelUpdate()
        try await Task.sleep(for: .milliseconds(30))
        XCTAssertNil(weakViewModel)
    }
}

private actor RecoveringRuntimeSettingsServiceStub: ConversationRuntimeSettingsServicing {
    private var isConfigured = false

    func configure() {
        isConfigured = true
    }

    func fetchSettings(sessionID _: String) throws -> ConversationRuntimeSettings {
        try requireConfigured()
        return ConversationRuntimeSettings(
            selectedModelID: "model-1",
            selectedModelName: "Local model",
            selectedThinkingLevel: "medium",
            remoteConnectionID: nil,
            reasoningEnabled: true
        )
    }

    func fetchAvailableModels() throws -> [ConversationModelOption] {
        try requireConfigured()
        return [ConversationModelOption(
            id: "model-1",
            displayName: "Local model",
            modelName: "local-model",
            provider: "openai",
            thinkingLevel: "medium",
            supportsReasoning: true,
            thinkingLevels: ["none", "medium"]
        )]
    }

    func updateModel(
        sessionID: String,
        modelID _: String
    ) throws -> ConversationRuntimeSettings {
        try fetchSettings(sessionID: sessionID)
    }

    func updateRemoteConnection(
        sessionID: String,
        connectionID _: String?
    ) throws -> ConversationRuntimeSettings {
        try fetchSettings(sessionID: sessionID)
    }

    func updateReasoning(
        sessionID: String,
        enabled _: Bool
    ) throws -> ConversationRuntimeSettings {
        try fetchSettings(sessionID: sessionID)
    }

    func updateReasoningLevel(
        sessionID: String,
        level _: String,
        enabled _: Bool
    ) throws -> ConversationRuntimeSettings {
        try fetchSettings(sessionID: sessionID)
    }

    private func requireConfigured() throws {
        guard isConfigured else {
            throw NativeLocalAgentConversationRuntimeSettingsError.notConfigured
        }
    }
}

private actor DelayedRuntimeSettingsServiceStub: ConversationRuntimeSettingsServicing {
    private var continuations: [CheckedContinuation<Void, Never>] = []
    private var isReleased = false

    func pendingRequestCount() -> Int { continuations.count }

    func resumeRequests() {
        isReleased = true
        let pending = continuations
        continuations.removeAll()
        pending.forEach { $0.resume() }
    }

    func fetchSettings(sessionID _: String) async -> ConversationRuntimeSettings {
        await waitUntilResumed()
        return ConversationRuntimeSettings(selectedModelID: "model-1")
    }

    func fetchAvailableModels() async -> [ConversationModelOption] {
        await waitUntilResumed()
        return [ConversationModelOption(
            id: "model-1",
            displayName: "Local model",
            modelName: "local-model"
        )]
    }

    func updateModel(
        sessionID _: String,
        modelID _: String
    ) async -> ConversationRuntimeSettings {
        ConversationRuntimeSettings(selectedModelID: "model-1")
    }

    func updateRemoteConnection(
        sessionID _: String,
        connectionID _: String?
    ) async -> ConversationRuntimeSettings {
        ConversationRuntimeSettings(selectedModelID: "model-1")
    }

    func updateReasoning(
        sessionID _: String,
        enabled _: Bool
    ) async -> ConversationRuntimeSettings {
        ConversationRuntimeSettings(selectedModelID: "model-1")
    }

    func updateReasoningLevel(
        sessionID _: String,
        level _: String,
        enabled _: Bool
    ) async -> ConversationRuntimeSettings {
        ConversationRuntimeSettings(selectedModelID: "model-1")
    }

    private func waitUntilResumed() async {
        guard !isReleased else { return }
        await withCheckedContinuation { continuation in
            continuations.append(continuation)
        }
    }
}

private actor RacingRuntimeSettingsServiceStub: ConversationRuntimeSettingsServicing {
    private var delayedModelContinuation: CheckedContinuation<Void, Never>?

    private let failingModelID: String?

    init(failingModelID: String? = nil) {
        self.failingModelID = failingModelID
    }

    func hasDelayedModelUpdate() -> Bool { delayedModelContinuation != nil }

    func resumeDelayedModelUpdate() {
        delayedModelContinuation?.resume()
        delayedModelContinuation = nil
    }

    func fetchSettings(sessionID _: String) -> ConversationRuntimeSettings {
        ConversationRuntimeSettings(selectedModelID: "model-1")
    }

    func fetchAvailableModels() -> [ConversationModelOption] {
        (1 ... 3).map { index in
            ConversationModelOption(
                id: "model-\(index)",
                displayName: "Model \(index)",
                modelName: "model-\(index)"
            )
        }
    }

    func updateModel(
        sessionID _: String,
        modelID: String
    ) async throws -> ConversationRuntimeSettings {
        if modelID == failingModelID { throw URLError(.badServerResponse) }
        if modelID == "model-2" {
            await withCheckedContinuation { continuation in
                delayedModelContinuation = continuation
            }
        }
        return ConversationRuntimeSettings(selectedModelID: modelID)
    }

    func updateRemoteConnection(
        sessionID _: String,
        connectionID: String?
    ) -> ConversationRuntimeSettings {
        ConversationRuntimeSettings(
            selectedModelID: "model-1",
            remoteConnectionID: connectionID
        )
    }

    func updateReasoning(
        sessionID _: String,
        enabled: Bool
    ) -> ConversationRuntimeSettings {
        ConversationRuntimeSettings(
            selectedModelID: "model-1",
            reasoningEnabled: enabled
        )
    }

    func updateReasoningLevel(
        sessionID _: String,
        level: String,
        enabled: Bool
    ) -> ConversationRuntimeSettings {
        ConversationRuntimeSettings(
            selectedModelID: "model-1",
            selectedThinkingLevel: level,
            reasoningEnabled: enabled
        )
    }
}
