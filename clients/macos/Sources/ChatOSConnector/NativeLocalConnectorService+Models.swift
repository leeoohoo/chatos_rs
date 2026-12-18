import ChatOSCore
import Foundation

extension NativeLocalConnectorService {
    private static var modelCatalogCacheTTL: TimeInterval { 5 }

    public func fetchModelCatalog(refresh: Bool) async throws -> LocalConnectorModelCatalog {
        let response = try await modelCatalogPayload(forceRefresh: refresh)
        let configs = response.required
        let settings = response.optional
        return .init(
            items: configs.map {
                .init(
                    id: $0.id,
                    sourceProviderID: $0.sourceProviderID,
                    name: $0.name,
                    provider: $0.provider,
                    promptVendor: $0.promptVendor,
                    baseURL: $0.baseURL ?? "",
                    modelName: $0.model,
                    taskUsageScenario: $0.taskUsageScenario,
                    taskThinkingLevel: $0.taskThinkingLevel,
                    temperature: $0.temperature,
                    maxOutputTokens: $0.maxOutputTokens,
                    enabled: $0.enabled ?? true,
                    taskEnabled: $0.taskEnabled ?? ($0.enabled ?? true),
                    hasAPIKey: $0.hasAPIKey ?? true,
                    supportsImages: $0.supportsImages ?? false,
                    supportsReasoning: $0.supportsReasoning ?? false,
                    supportsResponses: $0.supportsResponses ?? false
                )
            },
            settings: .init(
                modelRequestMaxRetries: settings?.modelRequestMaxRetries ?? 5,
                memorySummaryModelConfigID: settings?.memorySummaryModelConfigID,
                memorySummaryThinkingLevel: settings?.memorySummaryThinkingLevel,
                commandApprovalModelConfigID: DeviceMemoryMode.enabled ? settings?.commandApprovalModelConfigID : state.commandApprovalModelConfigID,
                commandApprovalThinkingLevel: DeviceMemoryMode.enabled ? settings?.commandApprovalThinkingLevel : state.commandApprovalThinkingLevel
            )
        )
    }

    public func fetchModelProviders() async throws -> [LocalConnectorModelProvider] {
        if DeviceMemoryMode.enabled {
            return try deviceModels().read().providers
        }
        let token = try requireAccessToken()
        return try await gateway.modelProviders(token: token).map(Self.mapModelProvider)
    }

    public func createModelProvider(_ draft: LocalConnectorModelProviderDraft) async throws {
        guard DeviceMemoryMode.enabled == DeviceMemoryMode.next else {
            throw DeviceModelCatalog.invalid("请重启后再配置模型。")
        }
        if DeviceMemoryMode.enabled {
            try await saveDeviceProvider(nil, draft)
            localApprovalAgentRuntime = nil
            invalidateModelCatalog()
            return
        }
        let token = try requireAccessToken()
        _ = try await gateway.createModelProvider(token: token, draft: draft)
        invalidateModelCatalog()
    }

    public func updateModelProvider(id: String, draft: LocalConnectorModelProviderDraft) async throws {
        guard DeviceMemoryMode.enabled == DeviceMemoryMode.next else {
            throw DeviceModelCatalog.invalid("请重启后再配置模型。")
        }
        if DeviceMemoryMode.enabled {
            try await saveDeviceProvider(id, draft)
            localApprovalAgentRuntime = nil
            invalidateModelCatalog()
            return
        }
        let token = try requireAccessToken()
        _ = try await gateway.updateModelProvider(token: token, id: id, draft: draft)
        invalidateModelCatalog()
    }

    public func refreshModelProvider(id: String) async throws {
        if DeviceMemoryMode.enabled {
            guard let item = try deviceModels().read().providers.first(where: { $0.id == id }) else {
                throw DeviceModelCatalog.invalid("本机连接不存在。")
            }
            try await saveDeviceProvider(id, .init(
                name: item.name, promptVendor: item.promptVendor, baseURL: item.baseURL,
                apiKey: "", provider: item.provider, enabled: item.enabled,
                supportsImages: item.supportsImages, supportsReasoning: item.supportsReasoning
            ))
            localApprovalAgentRuntime = nil
            invalidateModelCatalog()
            return
        }
        let token = try requireAccessToken()
        _ = try await gateway.refreshModelProvider(token: token, id: id)
        invalidateModelCatalog()
    }

    public func deleteModelProvider(id: String) async throws {
        if DeviceMemoryMode.enabled {
            try deviceModels().delete(id)
            localApprovalAgentRuntime = nil
            invalidateModelCatalog()
            return
        }
        let token = try requireAccessToken()
        try await gateway.deleteModelProvider(token: token, id: id)
        invalidateModelCatalog()
        if let selected = state.commandApprovalModelConfigID {
            let models = try await gateway.modelConfigs(token: token)
            if !models.contains(where: { $0.id == selected }) {
                state.commandApprovalModelConfigID = nil
                state.commandApprovalThinkingLevel = nil
                try stateStore.save(state)
            }
        }
    }

    public func updateModelSettings(_ settings: LocalConnectorModelSettings) async throws {
        if DeviceMemoryMode.enabled {
            let store = try deviceModels()
            var catalog = try store.read()
            let available = Set(try catalog.payload().required.filter(\.isSelectableForChat).map(\.id))
            for id in [settings.memorySummaryModelConfigID, settings.commandApprovalModelConfigID].compactMap({ $0 }) {
                guard available.contains(id) else { throw DeviceModelCatalog.invalid("请选择已启用的本机模型。") }
            }
            catalog.settings = settings
            try store.write(catalog)
            localApprovalAgentRuntime = nil
            invalidateModelCatalog()
            return
        }
        let token = try requireAccessToken()
        if let approvalID = settings.commandApprovalModelConfigID?.trimmedNonEmpty {
            let model = try await gateway.modelConfig(token: token, id: approvalID, includeSecret: false)
            guard model.isSelectableForChat,
                  model.hasAPIKey ?? false else {
                throw NativeConnectorError.server(
                    status: 409,
                    message: "本机审批 Agent 必须使用已启用且配置了密钥的模型。"
                )
            }
            state.commandApprovalModelConfigID = approvalID
            state.commandApprovalThinkingLevel = settings.commandApprovalThinkingLevel?.trimmedNonEmpty
        } else {
            state.commandApprovalModelConfigID = nil
            state.commandApprovalThinkingLevel = nil
        }
        _ = try await gateway.updateModelSettings(token: token, settings: settings)
        try stateStore.save(state)
        invalidateModelCatalog()
    }

    func modelCatalogPayload(
        forceRefresh: Bool
    ) async throws -> NativeModelCatalogPayload {
        try Task.checkCancellation()
        if DeviceMemoryMode.enabled { return try deviceModels().read().payload() }
        let now = Date()
        if !forceRefresh,
           let cache = modelCatalogCache,
           Self.modelCatalogCacheIsUsable(
               cacheGeneration: cache.generation,
               currentGeneration: modelCatalogGeneration,
               expiresAt: cache.expiresAt,
               now: now
           ) {
            return cache.value
        }

        if let refresh = modelCatalogRefresh,
           refresh.generation == modelCatalogGeneration {
            do {
                let response = try await refresh.task.value
                return try finalizeModelCatalogRefresh(
                    response,
                    generation: refresh.generation
                )
            } catch {
                if modelCatalogRefresh?.generation == refresh.generation {
                    modelCatalogRefresh = nil
                }
                guard Self.modelCatalogRefreshIsCurrent(
                    expectedGeneration: refresh.generation,
                    currentGeneration: modelCatalogGeneration,
                    isCancelled: Task.isCancelled
                ) else {
                    throw CancellationError()
                }
                throw error
            }
        }

        if forceRefresh {
            modelCatalogGeneration &+= 1
        }
        let generation = modelCatalogGeneration
        let token = try requireAccessToken()
        let gateway = gateway
        let task = Task {
            let response = try await NativeRequiredOptionalParallelLoader.load {
                try await gateway.modelConfigs(token: token)
            } optional: {
                try await gateway.modelSettings(token: token)
            }
            return NativeModelCatalogPayload(
                required: response.required,
                optional: response.optional
            )
        }
        modelCatalogRefresh = .init(generation: generation, task: task)
        do {
            let response = try await task.value
            return try finalizeModelCatalogRefresh(response, generation: generation)
        } catch {
            if modelCatalogRefresh?.generation == generation {
                modelCatalogRefresh = nil
            }
            guard Self.modelCatalogRefreshIsCurrent(
                expectedGeneration: generation,
                currentGeneration: modelCatalogGeneration,
                isCancelled: Task.isCancelled
            ) else {
                throw CancellationError()
            }
            throw error
        }
    }

    func invalidateModelCatalog() {
        modelCatalogGeneration &+= 1
        modelCatalogRefresh?.task.cancel()
        modelCatalogRefresh = nil
        modelCatalogCache = nil
    }

    private func finalizeModelCatalogRefresh(
        _ response: NativeModelCatalogPayload,
        generation: Int
    ) throws -> NativeModelCatalogPayload {
        guard Self.modelCatalogRefreshIsCurrent(
            expectedGeneration: generation,
            currentGeneration: modelCatalogGeneration,
            isCancelled: Task.isCancelled
        ) else {
            throw CancellationError()
        }
        let now = Date()
        if let cache = modelCatalogCache,
           Self.modelCatalogCacheIsUsable(
               cacheGeneration: cache.generation,
               currentGeneration: generation,
               expiresAt: cache.expiresAt,
               now: now
           ) {
            if modelCatalogRefresh?.generation == generation {
                modelCatalogRefresh = nil
            }
            return cache.value
        }
        modelCatalogCache = .init(
            generation: generation,
            value: response,
            expiresAt: now.addingTimeInterval(Self.modelCatalogCacheTTL)
        )
        if modelCatalogRefresh?.generation == generation {
            modelCatalogRefresh = nil
        }
        return response
    }

    static func modelCatalogCacheIsUsable(
        cacheGeneration: Int,
        currentGeneration: Int,
        expiresAt: Date,
        now: Date
    ) -> Bool {
        cacheGeneration == currentGeneration && expiresAt > now
    }

    static func modelCatalogRefreshIsCurrent(
        expectedGeneration: Int,
        currentGeneration: Int,
        isCancelled: Bool
    ) -> Bool {
        !isCancelled && expectedGeneration == currentGeneration
    }

    private static func mapModelProvider(_ provider: GatewayModelProviderDTO) -> LocalConnectorModelProvider {
        .init(
            id: provider.id,
            name: provider.name,
            provider: provider.provider,
            promptVendor: provider.promptVendor ?? provider.provider,
            baseURL: provider.baseURL ?? "",
            hasAPIKey: provider.hasAPIKey ?? false,
            enabled: provider.enabled ?? true,
            supportsImages: provider.supportsImages ?? false,
            supportsReasoning: provider.supportsReasoning ?? false,
            supportsResponses: provider.supportsResponses ?? false,
            lastSyncStatus: provider.lastSyncStatus,
            lastSyncError: provider.lastSyncError,
            importedModelCount: provider.importedModelCount ?? 0
        )
    }
}

struct NativeModelCatalogPayload: Sendable {
    let required: [GatewayModelConfigDTO]
    let optional: GatewayModelSettingsDTO?
}

struct NativeModelCatalogCache: Sendable {
    let generation: Int
    let value: NativeModelCatalogPayload
    let expiresAt: Date
}

struct NativeModelCatalogRefresh: Sendable {
    let generation: Int
    let task: Task<NativeModelCatalogPayload, Error>
}

private extension String {
    var trimmedNonEmpty: String? {
        let value = trimmingCharacters(in: .whitespacesAndNewlines)
        return value.isEmpty ? nil : value
    }
}
