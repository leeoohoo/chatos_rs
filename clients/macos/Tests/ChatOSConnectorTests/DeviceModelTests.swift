@testable import ChatOSConnector
import ChatOSCore
import Foundation
import Testing

struct DeviceModelTests {
    @Test func deviceArgumentsExcludeMemoryServerCredentials() {
        let url = URL(fileURLWithPath: "/tmp/unused")
        let config = NativeLocalAgentHostConfiguration(
            executableURL: url, databaseURL: url, deviceMemory: true, memorySourceID: "chatos"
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
        ], deviceMemory: true)
        #expect(env["CHATOS_MEMORY_ACCESS_TOKEN"] == nil)
        #expect(env["CHATOS_LOCAL_AGENT_MODEL_DEVICE_ID"] == "example")
    }

    @Test func deviceCredentialIsBoundToLocalModelAndEndpoint() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = DeviceModelStore(
            owner: "device-test", file: root.appendingPathComponent("models.json"),
            credentials: .init(rootURL: root)
        )
        var draft = LocalConnectorModelProviderDraft(
            name: "Example", promptVendor: "gpt", baseURL: "https://example.org/v1",
            apiKey: "test-model-secret", provider: "chat_compatible",
            enabled: true, supportsImages: false, supportsReasoning: false
        )
        let discovery = DiscoveredModels(provider: "chat_compatible", baseURL: draft.baseURL, models: [
            .init(model: "my-model", contextWindowTokens: 16000, outputReserveTokens: 2000),
            .init(model: "second", contextWindowTokens: 32768, outputReserveTokens: 4096),
        ])
        try store.save(id: nil, draft: draft, discovery: discovery)
        let catalog = try store.read()
        let item = try #require(catalog.providers.first)
        defer { try? store.delete(item.id) }
        let model = try #require(try catalog.payload().required.first)
        #expect(try catalog.payload().required.count == 2)
        #expect(catalog.settings.memorySummaryModelConfigID == model.id)
        #expect(try store.credentials.loadWithoutUserInteraction(ownerUserID: store.owner, modelConfigRef: model.id) == draft.apiKey)
        #expect(model.apiKey == nil)
        #expect(model.hasAPIKey == true)
        #expect(model.responsesCompactionThreshold == 14000)
        #expect(try !String(contentsOf: store.file, encoding: .utf8).contains(draft.apiKey))
        draft.apiKey = ""
        draft.baseURL = "https://another.example/v1"
        let changed = DiscoveredModels(provider: "chat_compatible", baseURL: draft.baseURL, models: discovery.models)
        #expect(throws: (any Error).self) { try store.save(id: item.id, draft: draft, discovery: changed) }
        draft.baseURL = item.baseURL
        draft.clearAPIKey = true
        try store.save(id: item.id, draft: draft, discovery: nil)
        #expect(try store.credentials.loadWithoutUserInteraction(ownerUserID: store.owner, modelConfigRef: model.id) == nil)
        #expect(try store.read().providers.first?.hasAPIKey == false)
    }
}
