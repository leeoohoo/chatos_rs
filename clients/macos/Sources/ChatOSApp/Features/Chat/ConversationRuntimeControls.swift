import ChatOSCore
import ChatOSConnector
import Foundation
import Observation

/// A session's model, reasoning and remote connection controls change
/// independently of its message history and draft.
@MainActor
@Observable
final class ConversationRuntimeControls {
    private let sessionID: String
    private let runtimeSettingsUseCase: ConversationRuntimeSettingsUseCase?
    @ObservationIgnored private(set) var runtimeSettingsLoadState = ConversationRuntimeSettingsLoadState()
    @ObservationIgnored private var runtimeSettingsMutationTask: Task<Void, Never>?
    @ObservationIgnored private var runtimeSettingsMutationState = ConversationRuntimeSettingsMutationState()
    @ObservationIgnored private var confirmedSettings = ConversationRuntimeSettings()
    var runtimeSettingsError: String?
    private(set) var isUpdatingRuntimeSettings = false
    private(set) var availableModels: [ConversationModelOption] = []
    private(set) var selectedModelID: String?
    private(set) var selectedRemoteConnectionID: String?
    private(set) var selectedThinkingLevel: String?
    private(set) var reasoningEnabled = false

    init(sessionID: String, service: (any ConversationRuntimeSettingsServicing)?) {
        self.sessionID = sessionID
        runtimeSettingsUseCase = service.map { ConversationRuntimeSettingsUseCase(service: $0) }
    }

    deinit {
        runtimeSettingsMutationTask?.cancel()
    }

    func stop() {
        runtimeSettingsLoadState.reset()
        runtimeSettingsMutationState.reset()
        runtimeSettingsMutationTask?.cancel()
        runtimeSettingsMutationTask = nil
        if isUpdatingRuntimeSettings { applyRuntimeSettings(confirmedSettings) }
        isUpdatingRuntimeSettings = false
    }

    var selectedModelOption: ConversationModelOption? {
        guard let selectedModelID else { return availableModels.first }
        return availableModels.first(where: { $0.id == selectedModelID })
            ?? availableModels.first
    }

    var reasoningLevels: [String] {
        guard let selectedModelOption, selectedModelOption.supportsReasoning else { return [] }
        return selectedModelOption.thinkingLevels
    }

    var effectiveReasoningLevel: String {
        guard reasoningEnabled else { return "none" }
        if let selectedThinkingLevel, reasoningLevels.contains(selectedThinkingLevel) {
            return selectedThinkingLevel
        }
        return enabledReasoningLevel
    }

    var defaultReasoningLevel: String {
        if let configured = selectedModelOption?.thinkingLevel,
           reasoningLevels.contains(configured) {
            return configured
        }
        if reasoningLevels.contains("auto") { return "auto" }
        if reasoningLevels.contains("medium") { return "medium" }
        return reasoningLevels.first(where: { $0 != "none" }) ?? "none"
    }

    private var enabledReasoningLevel: String {
        if defaultReasoningLevel != "none" { return defaultReasoningLevel }
        if reasoningLevels.contains("auto") { return "auto" }
        if reasoningLevels.contains("medium") { return "medium" }
        return reasoningLevels.first(where: { $0 != "none" }) ?? "none"
    }

    func setSelectedModelID(_ modelID: String) {
        guard availableModels.contains(where: { $0.id == modelID }),
              selectedModelID != modelID else { return }
        mutate {
            selectedModelID = modelID
        } operation: { service, sessionID in
            try await service.selectModel(sessionID: sessionID, modelID: modelID)
        }
    }

    func setReasoningEnabled(_ enabled: Bool) {
        setReasoningLevel(enabled ? enabledReasoningLevel : "none")
    }

    func resetReasoningLevel() {
        setReasoningLevel(defaultReasoningLevel)
    }

    func setReasoningLevel(_ level: String) {
        let enabled = level != "none"
        guard reasoningLevels.contains(level),
              selectedThinkingLevel != level || reasoningEnabled != enabled else { return }
        mutate {
            selectedThinkingLevel = level
            reasoningEnabled = enabled
        } operation: { service, sessionID in
            try await service.selectReasoningLevel(sessionID: sessionID, level: level, enabled: enabled)
        }
    }

    func setRemoteConnectionID(_ connectionID: String?) {
        guard selectedRemoteConnectionID != connectionID else { return }
        mutate {
            selectedRemoteConnectionID = connectionID
        } operation: { service, sessionID in
            try await service.selectRemoteConnection(sessionID: sessionID, connectionID: connectionID)
        }
    }

    private func mutate(
        _ optimisticUpdate: () -> Void,
        operation: @escaping @Sendable (ConversationRuntimeSettingsUseCase, String) async throws -> ConversationRuntimeSettings
    ) {
        guard let runtimeSettingsUseCase else { return }
        runtimeSettingsLoadState.reset()
        runtimeSettingsMutationTask?.cancel()
        let token = runtimeSettingsMutationState.begin()
        isUpdatingRuntimeSettings = true
        runtimeSettingsError = nil
        optimisticUpdate()

        let sessionID = sessionID
        runtimeSettingsMutationTask = Task { [weak self] in
            let result: Result<ConversationRuntimeSettings, Error>
            do {
                try Task.checkCancellation()
                result = .success(try await operation(runtimeSettingsUseCase, sessionID))
            } catch {
                result = .failure(error)
            }
            guard let self, self.runtimeSettingsMutationState.finish(token) else { return }
            switch result {
            case .success(let settings):
                self.applyRuntimeSettings(settings)
            case .failure(let error):
                // A superseded edit may still be visible but was never confirmed.
                self.applyRuntimeSettings(self.confirmedSettings)
                self.runtimeSettingsError = error.localizedDescription
            }
            self.runtimeSettingsMutationTask = nil
            self.isUpdatingRuntimeSettings = false
        }
    }

    func beginLoad() -> ConversationRuntimeSettingsLoadRequest? {
        guard let runtimeSettingsUseCase, !isUpdatingRuntimeSettings else { return nil }
        let token = runtimeSettingsLoadState.begin()
        let sessionID = sessionID
        let task = Task {
            let snapshot = try await runtimeSettingsUseCase.load(sessionID: sessionID)
            return (snapshot.settings, snapshot.availableModels)
        }
        return (token, task)
    }

    func finishLoad(
        _ result: Result<(ConversationRuntimeSettings, [ConversationModelOption]), Error>,
        token: ConversationRuntimeSettingsLoadToken,
        presentErrors: Bool
    ) {
        switch result {
        case let .success((resolvedSettings, resolvedModels)):
            guard runtimeSettingsLoadState.accepts(token) else { return }
            availableModels = resolvedModels
            applyRuntimeSettings(resolvedSettings)
            runtimeSettingsError = nil
        case let .failure(error):
            guard runtimeSettingsLoadState.accepts(token) else { return }
            if let runtimeError = error as? NativeLocalAgentConversationRuntimeSettingsError,
               case .notConfigured = runtimeError {
                runtimeSettingsError = nil
            } else if presentErrors {
                runtimeSettingsError = error.localizedDescription
            }
        }
        _ = runtimeSettingsLoadState.finish(token)
    }

    private func applyRuntimeSettings(_ settings: ConversationRuntimeSettings) {
        confirmedSettings = settings
        if let requestedID = settings.selectedModelID,
           availableModels.contains(where: { $0.id == requestedID }) {
            selectedModelID = requestedID
        } else {
            selectedModelID = availableModels.first?.id
        }
        selectedRemoteConnectionID = settings.remoteConnectionID
        selectedThinkingLevel = settings.selectedThinkingLevel
        reasoningEnabled = settings.reasoningEnabled
    }
}
