import ChatOSModelCapabilities
@testable import ChatOSConnector
import ChatOSCore
import Foundation
import Testing

struct DeviceModelTests {
    @Test func oldModelBudgetsAreNotProviderMetadata() throws {
        for model in ["gpt-6.1-sol", "gpt-6-luna", "custom"] {
            let data = Data("""
                {"model":"\(model)","contextWindowTokens":32768,"outputReserveTokens":4096}
                """.utf8)
            let old = try JSONDecoder().decode(DeviceModelParameters.self, from: data)
            #expect(old == DeviceModelParameters(model: model))
            let encoded = try JSONEncoder().encode(old)
            #expect(try JSONDecoder().decode([String: String].self, from: encoded) == ["model": model])
        }
    }

    @Test func deviceArgumentsExcludeMemoryServerCredentials() {
        let url = URL(fileURLWithPath: "/tmp/unused")
        let config = NativeLocalAgentHostConfiguration(
            executableURL: url, databaseURL: url, memorySourceID: "chatos"
        )
        let args = ManagedLocalAgentHostProcess.arguments(
            configuration: config, database: url, ownerUserID: "owner", summaryModel: "device-id"
        )
        #expect(args.contains("--memory-local"))
        #expect(args.contains("--memory-summary-model"))
        #expect(!args.contains("--memory-base-url"))
        let env = ManagedLocalAgentHostProcess.safeEnvironment(credentialEnvironment: [
            "CHATOS_MEMORY_ACCESS_TOKEN": "never",
            "CHATOS_LOCAL_AGENT_MODEL_DEVICE_ID": "example",
        ])
        #expect(env["CHATOS_MEMORY_ACCESS_TOKEN"] == nil)
        #expect(env["CHATOS_LOCAL_AGENT_MODEL_DEVICE_ID"] == "example")
    }

    @Test func minimalDraftAutomaticallyResolvesTemplatesAndCapabilities() throws {
        #expect(ModelPromptTemplate.all.map(\.id) == ["gpt", "deepseek", "kimi", "glm", "claude", "gemini"])
        for (key, expected) in [("anthropic_messages", "claude"), ("gemini_generate_content", "gemini"),
                                ("auto_responses", "gpt"), ("deepseek_responses", "deepseek"),
                                ("kimi_responses", "kimi"), ("glm_responses", "glm")] {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: root) }
            let store = DeviceModelStore(owner: "prompt-test", file: root.appendingPathComponent("models.json"),
                                         credentials: .init(rootURL: root))
            var draft = LocalConnectorModelProviderDraft(
                name: "Example", baseURL: "https://example.org/v1", apiKey: "synthetic-key"
            )
            let discovery = DiscoveredModels(provider: key, baseURL: draft.baseURL, models: [
                .init(model: "demo", reportedMaxOutputTokens: 12_345)
            ])
            try store.save(id: nil, draft: draft, discovery: discovery)
            let item = try #require(store.read().providers.first)
            defer { try? store.delete(item.id) }
            #expect(item.promptVendor == expected)
            #expect(item.enabled && item.supportsImages && item.supportsReasoning)
            func snapshot(_ vendor: String) throws -> LocalAgentModelConfigSnapshot {
                let config = try #require(store.read().payload().required.first)
                #expect(config.promptVendor == vendor)
                #expect(config.contextWindowTokens == 0)
                #expect(config.outputReserveTokens == 0)
                #expect(config.maxOutputTokens == (key == "anthropic_messages" ? 12_345 : nil))
                #expect(config.responsesCompactionThreshold == nil)
                let result = NativeLocalConnectorService.deviceModelSnapshot(
                    config, ownerUserID: store.owner, variable: "TEST_KEY", retries: 5, baseURL: item.baseURL,
                    modelCapabilityRevision: "device-v2-0", contextWindowTokens: 0, outputReserveTokens: 0,
                    protocolOverheadEstimatorID: "responses-json-v1"
                )
                #expect(result.instructions?.isEmpty == false)
                #expect(result.instructions == ModelPromptTemplate.resolve(vendor, provider: key)?.instructions)
                #expect(result.provider == key)
                #expect(try store.resolve(id: config.id).apiKey == "synthetic-key")
                return result
            }
            let first = try snapshot(expected)
            draft.apiKey = ""
            draft.name = "Renamed"
            try store.save(id: item.id, draft: draft, discovery: discovery)
            #expect(try store.read().providers.first?.promptVendor == expected)
            let updated = try snapshot(expected)
            #expect(first.modelConfigRef == updated.modelConfigRef)
            #expect(first.modelConfigRevision == updated.modelConfigRevision)
            #expect(first.instructions == updated.instructions)
        }
    }

    @Test func failedCatalogWritePreservesProviderAndCredential() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let directory = root.appendingPathComponent("catalog")
        let store = DeviceModelStore(
            owner: "delete-test", file: directory.appendingPathComponent("models.json"),
            credentials: .init(rootURL: root)
        )
        let draft = LocalConnectorModelProviderDraft(
            name: "Example", baseURL: "https://example.org/v1", apiKey: "synthetic-key"
        )
        try store.save(id: nil, draft: draft, discovery: .init(
            provider: "chat_compatible", baseURL: draft.baseURL, models: [.init(model: "demo")]
        ))
        let item = try #require(store.read().providers.first)
        defer { try? store.delete(item.id) }
        let ref = DeviceModelCatalog.reference(item)
        do {
            try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: directory.path)
            defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path) }
            #expect(throws: (any Error).self) { try store.delete(item.id) }
        }
        #expect(try store.read().providers.first?.id == item.id)
        #expect(try store.credentials.loadWithoutUserInteraction(ownerUserID: store.owner, modelConfigRef: ref) == draft.apiKey)
        try store.delete(item.id)
        #expect(try store.read().providers.isEmpty)
        #expect(try store.credentials.loadWithoutUserInteraction(ownerUserID: store.owner, modelConfigRef: ref) == nil)
    }

    @Test func deviceCredentialIsBoundToLocalModelAndEndpoint() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = DeviceModelStore(
            owner: "device-test", file: root.appendingPathComponent("models.json"),
            credentials: .init(rootURL: root)
        )
        var draft = LocalConnectorModelProviderDraft(
            name: "Example", baseURL: "https://example.org/v1", apiKey: "test-model-secret"
        )
        let discovery = DiscoveredModels(provider: "chat_compatible", baseURL: draft.baseURL, models: [
            .init(model: "gpt-image-2"),
            .init(model: "MiniMax-H3"),
            .init(model: "my-model", reportedInputTokens: 16000, reportedMaxOutputTokens: 2000),
            .init(model: "second", reportedInputTokens: 4_000_000, reportedMaxOutputTokens: 4096),
        ])
        try store.save(id: nil, draft: draft, discovery: discovery)
        var legacy = try store.read()
        legacy.providers[0].supportsImages = false
        legacy.providers[0].supportsReasoning = false
        legacy.providers[0].promptVendor = "kimi"
        try store.write(legacy)
        let catalog = try store.read()
        let item = try #require(catalog.providers.first)
        #expect(item.supportsImages && item.supportsReasoning)
        #expect(item.promptVendor == "kimi")
        defer { try? store.delete(item.id) }
        let all = try catalog.payload().required
        let chatModels = all.filter(\.isSelectableForChat)
        let model = try #require(chatModels.first)
        #expect(all.count == 4)
        #expect(chatModels.map(\.model) == ["my-model", "second"])
        for media in all.prefix(2) {
            let resolved = try store.resolve(id: media.id)
            #expect(resolved.model == media.model)
            #expect(resolved.apiKey == draft.apiKey)
        }
        #expect(catalog.settings.memorySummaryModelConfigID == model.id)
        #expect(try store.credentials.loadWithoutUserInteraction(ownerUserID: store.owner, modelConfigRef: model.id) == draft.apiKey)
        #expect(model.apiKey == nil)
        #expect(model.supportsImages == true && model.supportsReasoning == true)
        #expect(model.taskThinkingLevel == nil)
        #expect(model.provider == "auto_responses" && model.supportsResponses == true)
        #expect(item.provider == "chat_compatible")
        for (host, expected) in [("api.openai.com", "openai_responses"), ("api.deepseek.com", "deepseek_responses"),
                                 ("api.moonshot.cn", "kimi_responses"), ("open.bigmodel.cn", "glm_responses"),
                                 ("api.moonshot.cn.example.org", "auto_responses")] {
            var old = item
            old.baseURL = "https://\(host)/v1"
            #expect(DeviceModelCatalog.inferenceProvider(old) == expected)
        }
        #expect(model.hasAPIKey == true)
        #expect(model.contextWindowTokens == 16000)
        #expect(model.outputReserveTokens == 0)
        #expect(model.maxOutputTokens == nil)
        #expect(model.responsesCompactionThreshold == nil)
        #expect(try !String(contentsOf: store.file, encoding: .utf8).contains(draft.apiKey))
        draft.apiKey = ""
        draft.baseURL = "https://another.example/v1"
        let changed = DiscoveredModels(provider: "chat_compatible", baseURL: draft.baseURL, models: discovery.models)
        #expect(throws: (any Error).self) { try store.save(id: item.id, draft: draft, discovery: changed) }
        draft.baseURL = item.baseURL
        draft.clearAPIKey = true
        try store.save(id: item.id, draft: draft, discovery: nil)
        #expect(throws: (any Error).self) { try store.resolve(id: all[0].id) }
        #expect(try store.credentials.loadWithoutUserInteraction(ownerUserID: store.owner, modelConfigRef: model.id) == nil)
        #expect(try store.read().providers.first?.hasAPIKey == false)
    }
}
