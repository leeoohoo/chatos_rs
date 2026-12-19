import ChatOSCore
import ChatOSModelCapabilities
import CryptoKit
import Foundation

struct DeviceModelParameters: Codable, Sendable, Equatable {
    let model: String
    // Earlier versions synthesized contextWindowTokens/outputReserveTokens.
    // Only these new, source-specific fields are authoritative.
    var reportedInputTokens: Int?
    var reportedMaxOutputTokens: Int?
}

struct DiscoveredModels: Decodable, Sendable {
    let provider: String
    let baseURL: String
    let models: [DeviceModelParameters]

    static func fetch(provider: String, baseURL: String, key: String) async throws -> Self {
        let configured = ProcessInfo.processInfo.environment["CHATOS_LOCAL_AGENT_HOST_PATH"]
            .flatMap { $0.hasPrefix("/") ? URL(fileURLWithPath: $0) : nil }
        guard let host = configured ?? Bundle.main.url(forAuxiliaryExecutable: "chatos_local_agent_host") else {
            throw DeviceModelCatalog.invalid("找不到本机模型运行时。")
        }
        let process = Process()
        let input = Pipe(), output = Pipe()
        process.executableURL = host
        process.arguments = ["--device-models-stdio"]
        process.environment = ManagedLocalAgentHostProcess.safeEnvironment(credentialEnvironment: [:])
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        let payload = try JSONEncoder().encode(["provider": provider, "base_url": baseURL, "api_key": key])
        try Task.checkCancellation()
        try process.run()
        defer { if process.isRunning { process.terminate() } }
        return try await withTaskCancellationHandler {
            let data = try await Task.detached {
                try input.fileHandleForWriting.write(contentsOf: payload)
                try input.fileHandleForWriting.close()
                return try output.fileHandleForReading.readToEnd() ?? Data()
            }.value
            try Task.checkCancellation()
            guard let list = try? JSONDecoder().decode(Self.self, from: data), !list.models.isEmpty else {
                throw DeviceModelCatalog.invalid("无法直接读取模型列表，请检查地址和密钥。原配置已保留。")
            }
            return list
        } onCancel: {
            if process.isRunning { process.terminate() }
        }
    }
}

/// Only non-secret metadata is Codable. A change of endpoint or protocol
/// allocates a different credential reference, including for historical runs.
struct DeviceModelCatalog: Codable {
    var models: [String: [DeviceModelParameters]] = [:]
    var providers: [LocalConnectorModelProvider] = []
    var settings = LocalConnectorModelSettings(
        modelRequestMaxRetries: 5, commandApprovalModelConfigID: nil, commandApprovalThinkingLevel: nil
    )

    static func invalid(_ message: String) -> NativeConnectorError {
        .server(status: 400, message: message)
    }

    static func digest(_ string: String) -> String {
        SHA256.hash(data: Data(string.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    // The original key remains bound to the credential, including after upgrading a legacy catalog.
    static func inferenceProvider(_ item: LocalConnectorModelProvider) -> String {
        switch item.provider {
        case "chat_compatible", "responses_compatible", "openai_compatible":
            switch URL(string: item.baseURL)?.host?.lowercased() {
            case "api.openai.com": return "openai_responses"
            case "api.deepseek.com": return "deepseek_responses"
            case "api.moonshot.cn", "api.moonshot.ai": return "kimi_responses"
            case "open.bigmodel.cn", "api.z.ai": return "glm_responses"
            default: return "auto_responses"
            }
        case "deepseek_chat": return "deepseek_responses"
        case "kimi_chat": return "kimi_responses"
        case "glm_chat": return "glm_responses"
        default: return item.provider
        }
    }

    static func reference(_ item: LocalConnectorModelProvider) -> String {
        let identity = [item.id, item.provider, item.baseURL]
        return "device-" + digest(identity.joined(separator: "\u{0}"))
    }

    static func modelID(_ item: LocalConnectorModelProvider, _ name: String) -> String {
        reference(item) + "." + digest(name)
    }

    static func validate(_ item: LocalConnectorModelProvider) throws {
        guard let url = URL(string: item.baseURL), let host = url.host, !host.isEmpty,
              url.scheme == "https" || (url.scheme == "http" && ["localhost", "127.0.0.1", "[::1]"].contains(host)),
              url.user == nil, url.password == nil, url.query == nil, url.fragment == nil,
              !item.baseURL.contains("\\") else {
            throw invalid("本机模型仅允许 HTTPS 或本机回环地址，不能包含凭据、查询参数或片段。")
        }
    }

    func payload() throws -> NativeModelCatalogPayload {
        var configs: [GatewayModelConfigDTO] = []
        for item in providers {
            try Self.validate(item)
            let protocolKey = Self.inferenceProvider(item)
            let template = ModelPromptTemplate.resolve(item.promptVendor, provider: protocolKey)?.id
                ?? item.promptVendor
            for params in models[item.id] ?? [] {
                guard params.reportedInputTokens.map({ $0 > 0 }) ?? true,
                      params.reportedMaxOutputTokens.map({ $0 > 0 }) ?? true else {
                    throw Self.invalid("本机模型目录损坏，请刷新。")
                }
                // Zero means unknown in the numeric Host snapshot, never an API limit.
                let input = params.reportedInputTokens ?? 0
                let requiredOutput = protocolKey == "anthropic_messages" ? params.reportedMaxOutputTokens : nil
                configs.append(GatewayModelConfigDTO(
                    id: Self.modelID(item, params.model), sourceProviderID: item.id,
                    name: item.name + " · " + params.model, provider: protocolKey, promptVendor: template,
                    model: params.model, baseURL: item.baseURL,
                    maxOutputTokens: requiredOutput,
                    modelCapabilityRevision: "device-v2-\(input)",
                    contextWindowTokens: input, outputReserveTokens: 0,
                    protocolOverheadEstimatorID: "responses-json-v1",
                    responsesCompactionThreshold: nil,
                    enabled: item.enabled, taskEnabled: item.enabled, hasAPIKey: item.hasAPIKey,
                    supportsImages: true, supportsReasoning: true,
                    supportsResponses: item.supportsResponses || ["auto_responses", "deepseek_responses", "kimi_responses", "glm_responses", "openai_responses"].contains(protocolKey)
                ))
            }
        }
        return .init(required: configs, optional: .init(
            modelRequestMaxRetries: settings.modelRequestMaxRetries,
            memorySummaryModelConfigID: settings.memorySummaryModelConfigID,
            memorySummaryThinkingLevel: settings.memorySummaryThinkingLevel,
            commandApprovalModelConfigID: settings.commandApprovalModelConfigID,
            commandApprovalThinkingLevel: settings.commandApprovalThinkingLevel
        ))
    }

    func permits(_ snapshot: LocalAgentModelConfigSnapshot) -> Bool {
        providers.contains {
            $0.enabled && $0.hasAPIKey && Self.modelID($0, snapshot.model) == snapshot.modelConfigRef
                && Self.inferenceProvider($0) == snapshot.provider && $0.baseURL == snapshot.baseURL
                && ModelWorkload.forModel(snapshot.model) == .chat
                && models[$0.id]?.contains(where: { $0.model == snapshot.model }) == true
        }
    }

    func summaryEnvironment(_ snapshots: [LocalAgentModelConfigSnapshot]) -> [String: String] {
        guard let id = settings.memorySummaryModelConfigID,
              let snapshot = snapshots.first(where: { $0.modelConfigRef == id && permits($0) })
        else { return [:] }
        var result = [
            "CHATOS_DEVICE_SUMMARY_MODEL": id,
            "CHATOS_DEVICE_SUMMARY_REVISION": snapshot.modelConfigRevision,
        ]
        if let level = settings.memorySummaryThinkingLevel, !level.isEmpty {
            result["CHATOS_DEVICE_SUMMARY_THINKING"] = level
        }
        return result
    }

    mutating func dropInvalidDefaults() {
        let live = Set(providers.filter { $0.enabled && $0.hasAPIKey }.flatMap { p in
            (models[p.id] ?? []).filter { ModelWorkload.forModel($0.model) == .chat }
                .map { Self.modelID(p, $0.model) }
        })
        if !live.contains(settings.memorySummaryModelConfigID ?? "") {
            settings.memorySummaryModelConfigID = nil
            settings.memorySummaryThinkingLevel = nil
        }
        if !live.contains(settings.commandApprovalModelConfigID ?? "") {
            settings.commandApprovalModelConfigID = nil
            settings.commandApprovalThinkingLevel = nil
        }
    }
}

struct DeviceModelStore {
    let owner: String
    let file: URL
    let credentials: NativeLocalAgentModelCredentialStore

    func read() throws -> DeviceModelCatalog {
        guard FileManager.default.fileExists(atPath: file.path) else { return DeviceModelCatalog() }
        var catalog = try JSONDecoder().decode(DeviceModelCatalog.self, from: Data(contentsOf: file))
        for i in catalog.providers.indices {
            let item = catalog.providers[i]
            try DeviceModelCatalog.validate(item)
            // Older catalogs persisted the now-retired capability checkboxes.
            catalog.providers[i].supportsImages = true
            catalog.providers[i].supportsReasoning = true
            if item.hasAPIKey {
                catalog.providers[i].hasAPIKey = try credentials.loadWithoutUserInteraction(
                    ownerUserID: owner, modelConfigRef: DeviceModelCatalog.reference(item)
                ) != nil
            }
        }
        return catalog
    }

    func write(_ catalog: DeviceModelCatalog) throws {
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(catalog).write(to: file, options: .atomic)
    }

    func save(id: String?, draft: LocalConnectorModelProviderDraft, discovery: DiscoveredModels?) throws {
        var catalog = try read()
        let previous = catalog.providers.first { $0.id == id }
        guard id == nil || previous != nil, previous != nil || catalog.providers.count < 60 else {
            throw DeviceModelCatalog.invalid("本机模型不存在或数量已达上限。")
        }
        let sameEndpoint = previous?.baseURL == draft.baseURL
        let provider = discovery?.provider ?? (sameEndpoint ? previous?.provider : nil) ?? "auto"
        let template = ModelPromptTemplate.resolve(sameEndpoint ? previous?.promptVendor : nil, provider: provider)
            ?? ModelPromptTemplate.resolve(nil, provider: provider)
        let key = draft.apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        let item = LocalConnectorModelProvider(
            id: id ?? UUID().uuidString, name: draft.name,
            provider: provider, promptVendor: template?.id ?? "auto", baseURL: discovery?.baseURL ?? draft.baseURL,
            hasAPIKey: !draft.clearAPIKey && (!key.isEmpty || previous?.hasAPIKey == true),
            enabled: previous?.enabled ?? true, supportsImages: true, supportsReasoning: true,
            supportsResponses: ["auto_responses", "responses_compatible", "deepseek_responses", "kimi_responses", "glm_responses", "openai_responses", "gpt"].contains(provider),
            lastSyncStatus: nil, lastSyncError: nil, importedModelCount: discovery?.models.count ?? previous?.importedModelCount ?? 0
        )
        try DeviceModelCatalog.validate(item)
        let ref = DeviceModelCatalog.reference(item)
        let old = previous.map(DeviceModelCatalog.reference)
        guard (old == ref || !key.isEmpty), !(draft.clearAPIKey && !key.isEmpty) else {
            throw DeviceModelCatalog.invalid("新增连接或更换地址时请重新输入 API Key。")
        }
        let firstChat = !catalog.models.values.joined().contains { ModelWorkload.forModel($0.model) == .chat }
        if let discovery {
            catalog.models[item.id] = discovery.models
        } else if !draft.clearAPIKey || ref != old {
            throw DeviceModelCatalog.invalid("请先刷新模型目录。")
        }
        if let index = catalog.providers.firstIndex(where: { $0.id == id }) {
            catalog.providers[index] = item
        } else {
            catalog.providers.append(item)
        }
        if firstChat {
            catalog.settings.memorySummaryModelConfigID = try catalog.payload().required.first(where: \.isSelectableForChat)?.id
        }
        catalog.dropInvalidDefaults()
        let original = try credentials.loadWithoutUserInteraction(ownerUserID: owner, modelConfigRef: ref)
        if !key.isEmpty {
            try credentials.saveWithoutUserInteraction(key, ownerUserID: owner, modelConfigRef: ref)
        }
        do { try write(catalog) } catch {
            if !key.isEmpty {
                if let original {
                    try credentials.saveWithoutUserInteraction(original, ownerUserID: owner, modelConfigRef: ref)
                } else {
                    try credentials.delete(ownerUserID: owner, modelConfigRef: ref)
                }
            }
            throw error
        }
        if let old, old != ref || draft.clearAPIKey {
            try credentials.delete(ownerUserID: owner, modelConfigRef: old)
        }
    }

    func delete(_ id: String) throws {
        let original = try read()
        guard let item = original.providers.first(where: { $0.id == id }) else { return }
        var catalog = original
        catalog.models[id] = nil
        catalog.providers.removeAll { $0.id == id }
        catalog.dropInvalidDefaults()
        try write(catalog)
        do {
            try credentials.delete(ownerUserID: owner, modelConfigRef: DeviceModelCatalog.reference(item))
        } catch {
            // Keep the provider available for retry if the vault is locked.
            try write(original)
            throw error
        }
    }
}

extension NativeLocalConnectorService {
    func saveDeviceProvider(_ id: String?, _ draft: LocalConnectorModelProviderDraft, refresh: Bool = false) async throws {
        let store = try deviceModels()
        let catalog = try store.read()
        let previous = catalog.providers.first { $0.id == id }
        let generation = modelCatalogGeneration
        var key = draft.apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        var discovery: DiscoveredModels?
        let sameEndpoint = previous?.baseURL == draft.baseURL
        if let previous, !refresh, !draft.clearAPIKey, key.isEmpty, sameEndpoint,
           let models = catalog.models[previous.id], !models.isEmpty {
            // A name edit is local. Explicit refresh still rediscovers models.
            discovery = DiscoveredModels(provider: previous.provider, baseURL: previous.baseURL, models: models)
        } else if !draft.clearAPIKey {
            if key.isEmpty {
                guard let previous, sameEndpoint,
                      let existing = try store.credentials.loadWithoutUserInteraction(
                        ownerUserID: store.owner, modelConfigRef: DeviceModelCatalog.reference(previous)
                      ) else { throw DeviceModelCatalog.invalid("新增连接或更换地址时请重新输入 API Key。") }
                key = existing
            }
            let protocolKey = sameEndpoint ? previous?.provider : nil
            discovery = try await DiscoveredModels.fetch(provider: protocolKey ?? "auto", baseURL: draft.baseURL, key: key)
        }
        guard state.user?.id == store.owner, generation == modelCatalogGeneration else { throw CancellationError() }
        try store.save(id: id, draft: draft, discovery: discovery)
    }

    func deviceModels(owner: String? = nil) throws -> DeviceModelStore {
        guard let user = owner ?? state.user?.id, !user.isEmpty else { throw NativeConnectorError.notPaired }
        let file = configuration.stateURL.deletingLastPathComponent()
            .appendingPathComponent("DeviceModels", isDirectory: true)
            .appendingPathComponent(DeviceModelCatalog.digest(user) + ".json")
        return DeviceModelStore(owner: user, file: file, credentials: localAgentModelCredentialStore)
    }
}

/// The connector retains its scout services. A weak reference avoids keeping
/// the account and its credential reader alive after the app releases them.
@MainActor
public final class NativeDeviceModelReader: DeviceModelReading {
    public weak var connector: NativeLocalConnectorService?
    public init() {}

    public func availableModels() async throws -> [MediaGenerationModel] {
        guard let connector else { throw NativeConnectorError.notPaired }
        let catalog = try await connector.fetchModelCatalog(refresh: false)
        return catalog.items.filter { $0.enabled && $0.hasAPIKey }.map {
            .init(id: $0.id, name: $0.name, provider: $0.provider, modelName: $0.modelName,
                  enabled: $0.enabled, taskEnabled: $0.taskEnabled, hasAPIKey: true, supportsImages: $0.supportsImages)
        }
    }

    public func resolveModel(id: String) async throws -> DeviceModelConnection {
        guard let connector else { throw NativeConnectorError.notPaired }
        return try await connector.resolveDeviceModel(id: id)
    }
}

extension NativeLocalConnectorService {
    fileprivate func resolveDeviceModel(id: String) throws -> DeviceModelConnection {
        try deviceModels().resolve(id: id)
    }
}

extension DeviceModelStore {
    func resolve(id: String) throws -> DeviceModelConnection {
        // Each consumer validates its workload before making a provider request.
        guard let item = try read().payload().required.first(where: {
            $0.id == id && $0.enabled == true && $0.hasAPIKey == true
        }),
              let url = item.baseURL, let revision = item.modelCapabilityRevision,
              let window = item.contextWindowTokens, let reserve = item.outputReserveTokens,
              let secret = try credentials.loadWithoutUserInteraction(
                ownerUserID: owner, modelConfigRef: NativeLocalAgentModelCredentialStore.credentialID(id)
              ), !secret.isEmpty else {
            throw DeviceModelCatalog.invalid("请选择已启用的本机模型。")
        }
        return DeviceModelConnection(model: item.model, provider: item.provider, baseURL: url, apiKey: secret,
            revision: revision, contextWindowTokens: window, outputReserveTokens: reserve,
            supportsImages: item.supportsImages ?? false, taskThinkingLevel: item.taskThinkingLevel,
            maxOutputTokens: item.maxOutputTokens)
    }
}
