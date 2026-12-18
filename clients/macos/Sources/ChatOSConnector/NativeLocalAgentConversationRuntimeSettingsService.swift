import ChatOSCore
import ChatOSModelCapabilities
import Foundation

public struct NativeLocalAgentConversationRuntimeSelection: Sendable, Equatable {
    public let settings: LocalAgentConversationRuntimeSettings
    public let modelSnapshot: LocalAgentModelConfigSnapshot
}

public actor NativeLocalAgentConversationRuntimeSettingsService:
    ConversationRuntimeSettingsServicing
{
    private struct Context: Sendable {
        let ownerUserID: String
        let modelSnapshots: [LocalAgentModelConfigSnapshot]
        let modelOptions: [ConversationModelOption]
        let defaultConversationModelConfigRef: String
    }

    private let client: NativeLocalAgentConversationRuntimeSettingsClient
    private let controlPlane: NativeLocalAgentControlPlaneClient
    private var context: Context?

    public init(host: any LocalAgentHostClientServicing) {
        client = NativeLocalAgentConversationRuntimeSettingsClient(host: host)
        controlPlane = NativeLocalAgentControlPlaneClient(host: host)
    }

    public func configure(
        ownerUserID: String,
        bootstrap: NativeLocalAgentBootstrapResult
    ) throws {
        guard !bootstrap.modelSnapshots.isEmpty,
              bootstrap.modelOptions.count == bootstrap.modelSnapshots.count,
              bootstrap.modelSnapshots.contains(where: {
                  $0.modelConfigRef == bootstrap.defaultConversationModelConfigRef
              }),
              bootstrap.modelSnapshots.allSatisfy({ $0.ownerUserID == ownerUserID }),
              bootstrap.modelOptions.allSatisfy({ option in
                  bootstrap.modelSnapshots.contains(where: { $0.modelConfigRef == option.id })
              }) else {
            throw NativeLocalAgentConversationRuntimeSettingsError.notConfigured
        }
        context = .init(
            ownerUserID: ownerUserID,
            modelSnapshots: bootstrap.modelSnapshots,
            modelOptions: bootstrap.modelOptions,
            defaultConversationModelConfigRef: bootstrap.defaultConversationModelConfigRef
        )
    }

    public func reset() {
        context = nil
    }

    public func fetchSettings(sessionID: String) async throws -> ConversationRuntimeSettings {
        let stored = try await storedOrDefault(sessionID: sessionID)
        do {
            return try domainSettings(from: await reconcileModelReasoning(stored))
        } catch NativeLocalAgentConversationRuntimeSettingsError.staleModelRevision {
            // Keep the picker available even when no safe replacement exists.
            // resolveSelection still rejects a send until a model has been selected.
            return .init(remoteConnectionID: stored.remoteConnectionID)
        }
    }

    public func fetchAvailableModels() async throws -> [ConversationModelOption] {
        try requireContext().modelOptions
    }

    public func updateModel(
        sessionID: String,
        modelID: String
    ) async throws -> ConversationRuntimeSettings {
        let context = try requireContext()
        guard let snapshot = context.modelSnapshots.first(where: {
            $0.modelConfigRef == modelID
        }) else {
            throw NativeLocalAgentConversationRuntimeSettingsError.unknownModel
        }
        let current = try await storedOrDefault(sessionID: sessionID)
        guard current.ownerUserID == context.ownerUserID,
              try requireContext().modelSnapshots.contains(snapshot) else {
            throw NativeLocalAgentConversationRuntimeSettingsError.notConfigured
        }
        let level = defaultLevel(for: snapshot)
        return try domainSettings(from: await put(
            current: current,
            snapshot: snapshot,
            selectedThinkingLevel: level,
            remoteConnectionID: current.remoteConnectionID,
            reasoningEnabled: level != "none"
        ))
    }

    public func updateRemoteConnection(
        sessionID: String,
        connectionID: String?
    ) async throws -> ConversationRuntimeSettings {
        let current = try await ensureSettings(sessionID: sessionID)
        let snapshot = try snapshot(for: current)
        return try domainSettings(from: await put(
            current: current,
            snapshot: snapshot,
            selectedThinkingLevel: current.selectedThinkingLevel,
            remoteConnectionID: connectionID,
            reasoningEnabled: current.reasoningEnabled
        ))
    }

    public func updateReasoning(
        sessionID: String,
        enabled: Bool
    ) async throws -> ConversationRuntimeSettings {
        let current = try await ensureSettings(sessionID: sessionID)
        let snapshot = try snapshot(for: current)
        let option = try option(for: snapshot.modelConfigRef)
        let level = enabled
            ? enabledLevel(current: current, snapshot: snapshot, option: option)
            : "none"
        return try domainSettings(from: await put(
            current: current,
            snapshot: snapshot,
            selectedThinkingLevel: level,
            remoteConnectionID: current.remoteConnectionID,
            reasoningEnabled: enabled && level != "none"
        ))
    }

    public func updateReasoningLevel(
        sessionID: String,
        level: String,
        enabled: Bool
    ) async throws -> ConversationRuntimeSettings {
        let current = try await ensureSettings(sessionID: sessionID)
        let snapshot = try snapshot(for: current)
        let option = try option(for: snapshot.modelConfigRef)
        let normalized = normalizedThinkingLevel(level, snapshot: snapshot)
        guard option.thinkingLevels.contains(normalized),
              enabled == (normalized != "none") else {
            throw NativeLocalAgentConversationRuntimeSettingsError.unsupportedThinkingLevel
        }
        return try domainSettings(from: await put(
            current: current,
            snapshot: snapshot,
            selectedThinkingLevel: normalized,
            remoteConnectionID: current.remoteConnectionID,
            reasoningEnabled: enabled
        ))
    }

    public func resolveSelection(
        sessionID: String
    ) async throws -> NativeLocalAgentConversationRuntimeSelection {
        let settings = try await ensureSettings(sessionID: sessionID)
        return .init(settings: settings, modelSnapshot: try snapshot(for: settings))
    }

    private func ensureSettings(
        sessionID: String
    ) async throws -> LocalAgentConversationRuntimeSettings {
        try await reconcileModelReasoning(storedOrDefault(sessionID: sessionID))
    }

    private func storedOrDefault(
        sessionID: String
    ) async throws -> LocalAgentConversationRuntimeSettings {
        let context = try requireContext()
        do {
            let stored = try await client.get(
                ownerUserID: context.ownerUserID,
                conversationID: sessionID
            )
            guard stored.ownerUserID == context.ownerUserID, stored.conversationID == sessionID,
                  try requireContext().ownerUserID == context.ownerUserID else {
                throw NativeLocalAgentConversationRuntimeSettingsError.notConfigured
            }
            return stored
        } catch let error as NativeLocalAgentHostError {
            guard case let .hostError(code, _, _) = error, code == "not_found" else {
                throw error
            }
        }
        guard let snapshot = context.modelSnapshots.first(where: {
            $0.modelConfigRef == context.defaultConversationModelConfigRef
        }) else {
            throw NativeLocalAgentConversationRuntimeSettingsError.notConfigured
        }
        let level = defaultLevel(for: snapshot)
        do {
            return try await client.put(.init(
                ownerUserID: context.ownerUserID,
                conversationID: sessionID,
                selectedModelConfigRef: snapshot.modelConfigRef,
                selectedModelConfigRevision: snapshot.modelConfigRevision,
                selectedThinkingLevel: level,
                remoteConnectionID: nil,
                reasoningEnabled: level != "none",
                expectedVersion: nil
            ))
        } catch let error as NativeLocalAgentHostError {
            guard case let .hostError(code, _, _) = error, code == "conflict" else {
                throw error
            }
            return try await client.get(
                ownerUserID: context.ownerUserID,
                conversationID: sessionID
            )
        }
    }

    private func put(
        current: LocalAgentConversationRuntimeSettings,
        snapshot: LocalAgentModelConfigSnapshot,
        selectedThinkingLevel: String?,
        remoteConnectionID: String?,
        reasoningEnabled: Bool
    ) async throws -> LocalAgentConversationRuntimeSettings {
        let capability = ModelReasoningCapabilities.forModel(snapshot.model)
        let level = capability.map { $0.normalized(selectedThinkingLevel) ?? $0.defaultLevel }
            ?? selectedThinkingLevel
        return try await client.put(.init(
            ownerUserID: current.ownerUserID,
            conversationID: current.conversationID,
            selectedModelConfigRef: snapshot.modelConfigRef,
            selectedModelConfigRevision: snapshot.modelConfigRevision,
            selectedThinkingLevel: level,
            remoteConnectionID: remoteConnectionID,
            reasoningEnabled: capability != nil || reasoningEnabled,
            expectedVersion: current.version
        ))
    }

    private func activeModel(
        _ stored: LocalAgentConversationRuntimeSettings
    ) async throws -> LocalAgentModelConfigSnapshot {
        let context = try requireContext()
        guard stored.ownerUserID == context.ownerUserID else {
            throw NativeLocalAgentConversationRuntimeSettingsError.notConfigured
        }
        if let snapshot = context.modelSnapshots.first(where: {
            $0.modelConfigRef == stored.selectedModelConfigRef
        }) { return snapshot }
        // A pre-upgrade selection has a different ID. Only rebind to the same
        // account, endpoint and model. Never route history to another provider.
        guard !stored.selectedModelConfigRef.hasPrefix("device-") else {
            throw NativeLocalAgentConversationRuntimeSettingsError.staleModelRevision
        }
        let previous: LocalAgentModelConfigSnapshot
        do {
            previous = try await controlPlane.model(
                ownerUserID: stored.ownerUserID,
                modelConfigRef: stored.selectedModelConfigRef,
                modelConfigRevision: stored.selectedModelConfigRevision
            )
        } catch NativeLocalAgentHostError.hostError(code: "not_found", message: _, retryable: _) {
            throw NativeLocalAgentConversationRuntimeSettingsError.staleModelRevision
        }
        let active = try requireContext()
        guard active.ownerUserID == stored.ownerUserID, previous.ownerUserID == stored.ownerUserID,
              previous.modelConfigRef == stored.selectedModelConfigRef,
              previous.modelConfigRevision == stored.selectedModelConfigRevision else {
            throw NativeLocalAgentConversationRuntimeSettingsError.notConfigured
        }
        let matches = active.modelSnapshots.filter {
            $0.modelConfigRef.hasPrefix("device-") && $0.model == previous.model
                && $0.baseURL.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
                    == previous.baseURL.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        }
        guard matches.count == 1, let match = matches.first else {
            throw NativeLocalAgentConversationRuntimeSettingsError.staleModelRevision
        }
        return match
    }

    private func reconcileModelReasoning(
        _ stored: LocalAgentConversationRuntimeSettings
    ) async throws -> LocalAgentConversationRuntimeSettings {
        let snapshot = try await activeModel(stored)
        let revisionChanged = snapshot.modelConfigRef != stored.selectedModelConfigRef
            || snapshot.modelConfigRevision != stored.selectedModelConfigRevision
        guard let capability = ModelReasoningCapabilities.forModel(snapshot.model) else {
            guard revisionChanged else { return stored }
            return try await put(
                current: stored,
                snapshot: snapshot,
                selectedThinkingLevel: stored.selectedThinkingLevel,
                remoteConnectionID: stored.remoteConnectionID,
                reasoningEnabled: stored.reasoningEnabled
            )
        }
        let level = capability.normalized(stored.reasoningEnabled ? stored.selectedThinkingLevel : "none")
            ?? capability.defaultLevel
        guard revisionChanged || stored.selectedThinkingLevel != level || !stored.reasoningEnabled else {
            return stored
        }
        return try await put(current: stored, snapshot: snapshot, selectedThinkingLevel: level,
                             remoteConnectionID: stored.remoteConnectionID, reasoningEnabled: true)
    }

    private func snapshot(
        for settings: LocalAgentConversationRuntimeSettings
    ) throws -> LocalAgentModelConfigSnapshot {
        let context = try requireContext()
        guard let snapshot = context.modelSnapshots.first(where: {
            $0.modelConfigRef == settings.selectedModelConfigRef
                && $0.modelConfigRevision == settings.selectedModelConfigRevision
        }) else {
            throw NativeLocalAgentConversationRuntimeSettingsError.staleModelRevision
        }
        return snapshot
    }

    private func option(for modelID: String) throws -> ConversationModelOption {
        guard let option = try requireContext().modelOptions.first(where: { $0.id == modelID }) else {
            throw NativeLocalAgentConversationRuntimeSettingsError.unknownModel
        }
        return option
    }

    private func enabledLevel(
        current: LocalAgentConversationRuntimeSettings,
        snapshot: LocalAgentModelConfigSnapshot,
        option: ConversationModelOption
    ) -> String {
        if let selected = current.selectedThinkingLevel {
            let level = normalizedThinkingLevel(selected, snapshot: snapshot)
            if level != "none", option.thinkingLevels.contains(level) {
                return level
            }
        }
        let configured = defaultLevel(for: snapshot)
        if configured != "none", option.thinkingLevels.contains(configured) {
            return configured
        }
        if option.thinkingLevels.contains("auto") { return "auto" }
        if option.thinkingLevels.contains("medium") { return "medium" }
        return option.thinkingLevels.first(where: { $0 != "none" }) ?? "none"
    }

    private func defaultLevel(for snapshot: LocalAgentModelConfigSnapshot) -> String {
        if let capability = ModelReasoningCapabilities.forModel(snapshot.model) {
            return capability.normalized(snapshot.thinkingLevel) ?? capability.defaultLevel
        }
        guard let level = snapshot.thinkingLevel else { return "none" }
        return normalizedThinkingLevel(level, snapshot: snapshot)
    }

    private func normalizedThinkingLevel(_ level: String, snapshot: LocalAgentModelConfigSnapshot) -> String {
        if let capability = ModelReasoningCapabilities.forModel(snapshot.model) {
            return capability.normalized(level) ?? level
        }
        let level = level.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let provider = snapshot.provider.trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased().replacingOccurrences(of: "-", with: "_")
        switch level {
        case "off", "disabled", "none":
            return "none"
        case "max", "xhigh":
            return ["deepseek", "deepseek_chat", "deepseek_responses"].contains(provider) ? "max" : "xhigh"
        case "minimal" where provider == "openai_compatible" || provider == "compatible":
            return "low"
        default:
            return level
        }
    }

    private func domainSettings(
        from settings: LocalAgentConversationRuntimeSettings
    ) throws -> ConversationRuntimeSettings {
        let snapshot = try snapshot(for: settings)
        return .init(
            selectedModelID: settings.selectedModelConfigRef,
            selectedModelName: try option(for: snapshot.modelConfigRef).displayName,
            selectedThinkingLevel: settings.selectedThinkingLevel,
            remoteConnectionID: settings.remoteConnectionID,
            reasoningEnabled: settings.reasoningEnabled
        )
    }

    private func requireContext() throws -> Context {
        guard let context else {
            throw NativeLocalAgentConversationRuntimeSettingsError.notConfigured
        }
        return context
    }
}

public enum NativeLocalAgentConversationRuntimeSettingsError: LocalizedError {
    case notConfigured
    case unknownModel
    case staleModelRevision
    case unsupportedThinkingLevel

    public var errorDescription: String? {
        switch self {
        case .notConfigured:
            "Local Agent conversation settings are not configured."
        case .unknownModel:
            "The selected model is unavailable."
        case .staleModelRevision:
            "原模型已不可用，请在输入框上方重新选择模型。"
        case .unsupportedThinkingLevel:
            "The selected reasoning level is not supported by this model."
        }
    }
}
