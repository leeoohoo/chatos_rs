import ChatOSCore
import Foundation

extension NativeLocalConnectorService {
    public func fetchModelCatalog(refresh: Bool) async throws -> LocalConnectorModelCatalog {
        let response = try deviceModels().read().payload()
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
                commandApprovalModelConfigID: settings?.commandApprovalModelConfigID,
                commandApprovalThinkingLevel: settings?.commandApprovalThinkingLevel
            )
        )
    }

    public func fetchModelProviders() async throws -> [LocalConnectorModelProvider] {
        return try deviceModels().read().providers
    }

    public func createModelProvider(_ draft: LocalConnectorModelProviderDraft) async throws {
        try await saveDeviceProvider(nil, draft)
        localApprovalAgentRuntime = nil
        invalidateModelCatalog()
    }

    public func updateModelProvider(id: String, draft: LocalConnectorModelProviderDraft) async throws {
        try await saveDeviceProvider(id, draft)
        localApprovalAgentRuntime = nil
        invalidateModelCatalog()
    }

    public func refreshModelProvider(id: String) async throws {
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
    }

    public func deleteModelProvider(id: String) async throws {
        try deviceModels().delete(id)
        localApprovalAgentRuntime = nil
        invalidateModelCatalog()
    }

    public func updateModelSettings(_ settings: LocalConnectorModelSettings) async throws {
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
    }

    func invalidateModelCatalog() {
        modelCatalogGeneration &+= 1
    }
}

struct NativeModelCatalogPayload: Sendable {
    let required: [GatewayModelConfigDTO]
    let optional: GatewayModelSettingsDTO?
}
