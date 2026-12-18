import ChatOSCore
import ChatOSModelCapabilities
import ChatOSAgentRuntime
import Foundation

/// Uses the user's configured relay and secret; no separate story-model credentials.
public struct ChatOSStoryPlanningService: StoryPlanningServicing, AgentServiceProviding, MediaStudioTextGenerating {
    private let client: ChatOSAPIClient
    private let transport: any HTTPTransport
    private let workerModelTransportEnabled: Bool
    private let deviceModels: (any DeviceModelReading)?
    public typealias DeviceMemoryFactory = @Sendable (AgentMemoryScope) throws -> any AgentMemoryServicing
    private let deviceMemory: DeviceMemoryFactory?

    public init(client: ChatOSAPIClient, transport: any HTTPTransport = URLSessionHTTPTransport(),
                deviceModels: (any DeviceModelReading)? = nil, deviceMemory: DeviceMemoryFactory? = nil) {
        self.deviceModels = deviceModels
        self.deviceMemory = deviceMemory
        self.client = client
        self.transport = transport
        self.workerModelTransportEnabled = transport is URLSessionHTTPTransport
    }

    public func makeAgentMemory(scope: AgentMemoryScope) async throws -> any AgentMemoryServicing {
        if DeviceMemoryMode.enabled {
            guard let deviceMemory else { throw AgentContextError.unavailable }
            return try deviceMemory(scope)
        }
        return try await ChatOSMemoryEngineService(client: client, scope: scope)
    }

    public func makeAgentModel(configID: String, policy: AgentRunPolicy) async throws -> any AgentModelClient {
        try await makeAgentModel(configID: configID, policy: policy, thinkingLevel: nil)
    }

    public func makeAgentModel(
        configID: String,
        policy: AgentRunPolicy,
        thinkingLevel: String?
    ) async throws -> any AgentModelClient {
        try policy.validate()
        let session = try await client.currentAuthenticationSessionID()
        let config = try await loadModelConfig(
            id: configID,
            expectedAuthenticationSessionID: session
        )
        guard config.enabled, ModelWorkload.forModel(config.model) == .chat, let key = config.apiKey, !key.isEmpty,
              let raw = config.baseURL,
              let url = URL(string: raw.trimmingCharacters(in: .whitespacesAndNewlines)) else {
            throw AgentRuntimeError.modelConfigurationUnavailable
        }
        let send: AgentResponsesModelClient.Transport = { request in
            guard let url = request.url else { throw ChatOSAPIError.invalidEndpoint }
            let response = try await transport.send(.init(url: url, method: "POST", headers: request.allHTTPHeaderFields ?? [:],
                body: request.httpBody, timeoutInterval: request.timeoutInterval,
                maximumResponseBytes: 2 * 1_024 * 1_024))
            return (response.body, response.statusCode)
        }
        let stream: AgentResponsesModelClient.StreamTransport = { request in
            guard let url = request.url else { throw ChatOSAPIError.invalidEndpoint }
            let response = try await transport.stream(.init(url: url, method: "POST",
                headers: request.allHTTPHeaderFields ?? [:], body: request.httpBody,
                timeoutInterval: request.timeoutInterval))
            return .init(statusCode: response.statusCode, headers: response.headers, body: response.body)
        }
        let resolvedThinking = thinkingLevel ?? config.taskThinkingLevel
        let capability = try AgentModelCapabilitySnapshot(
            revision: config.modelCapabilityRevision ?? "",
            contextWindowTokens: config.contextWindowTokens ?? 0,
            outputReserveTokens: config.outputReserveTokens ?? 0,
            protocolOverheadEstimatorID: config.protocolOverheadEstimatorID ?? "",
            tokenizerID: config.tokenizerID
        )
        guard config.maxOutputTokens.map({ $0 > 0 && $0 <= capability.outputReserveTokens }) ?? true else {
            throw AgentRuntimeError.modelConfigurationUnavailable
        }
        let maximumOutputTokens = config.maxOutputTokens ?? capability.outputReserveTokens
        let promptCacheKey = "story-agent:\(configID):\(resolvedThinking ?? "default")"
        let model: any AgentModelClient = try AgentResponsesModelClient(
            baseURL: url, model: config.model, apiKey: key,
            thinking: resolvedThinking,
            maximumOutputTokens: maximumOutputTokens,
            promptCacheKey: promptCacheKey,
            compactionThreshold: capability.contextWindowTokens - capability.outputReserveTokens,
            capabilitySnapshot: capability,
            provider: config.provider,
            transport: send, streamTransport: stream
        )
        let workerTransportConfiguration: AgentWorkerModelTransportConfiguration? = if workerModelTransportEnabled {
            try .responses(.init(
                baseURL: url,
                model: config.model,
                apiKey: key,
                thinking: resolvedThinking,
                maximumOutputTokens: maximumOutputTokens,
                temperature: nil,
                promptCacheKey: promptCacheKey,
                compactionThreshold: capability.contextWindowTokens - capability.outputReserveTokens,
                provider: config.provider, capability: capability
            ))
        } else {
            nil
        }
        return StorySessionBoundModel(
            model: model,
            client: client,
            session: session,
            memoryCapabilitySnapshot: capability,
            workerTransportConfiguration: workerTransportConfiguration
        )
    }

    public func plan(_ request: StoryPlanningRequest) async throws -> Data {
        let config = try await loadModelConfig(id: request.modelConfigID)
        guard config.enabled, ModelWorkload.forModel(config.model) == .chat, let key = config.apiKey, !key.isEmpty,
              let raw = config.baseURL, let url = URL(string: raw.trimmingCharacters(in: .whitespacesAndNewlines)),
              ["http", "https"].contains(url.scheme?.lowercased() ?? ""), url.host != nil,
              url.user == nil, url.password == nil else {
            throw AgentRuntimeError.modelConfigurationUnavailable
        }
        let send: AgentResponsesModelClient.Transport = { urlRequest in
            guard let requestURL = urlRequest.url else { throw ChatOSAPIError.invalidEndpoint }
            let response = try await transport.send(.init(
                url: requestURL, method: "POST", headers: urlRequest.allHTTPHeaderFields ?? [:],
                body: urlRequest.httpBody, timeoutInterval: urlRequest.timeoutInterval,
                maximumResponseBytes: 2 * 1_024 * 1_024
            ))
            return (response.body, response.statusCode)
        }
        let model = try AgentResponsesModelClient(
            baseURL: url, model: config.model, apiKey: key,
            promptCacheKey: "story-plan:\(request.modelConfigID)",
            capabilitySnapshot: try config.capabilityIfPublished(), provider: config.provider, transport: send
        )
        let response = try await model.complete(
            messages: [
                .init(role: .system, content: request.systemPrompt),
                .init(role: .user, content: request.context),
            ],
            tools: [.init(
                name: request.toolName, description: "保存当前规划步骤的结构化结果",
                schema: request.schema, effect: .terminal
            )],
            timeout: 180
        )
        guard response.toolCalls.count == 1,
              response.toolCalls[0].name == request.toolName,
              let data = response.toolCalls[0].arguments.data(using: .utf8),
              (try? JSONSerialization.jsonObject(with: data)) is [String: Any] else { throw StoryError.invalidPlan }
        return data
    }

    public func generateText(_ request: MediaStudioTextGenerationRequest) async throws -> String {
        let session = try await client.currentAuthenticationSessionID()
        let config = try await loadModelConfig(
            id: request.modelConfigID,
            expectedAuthenticationSessionID: session
        )
        guard config.enabled,
              ModelWorkload.forModel(config.model) == .chat,
              request.images.isEmpty || config.supportsImages == true,
              let key = config.apiKey, !key.isEmpty,
              let raw = config.baseURL,
              let url = URL(string: raw.trimmingCharacters(in: .whitespacesAndNewlines)),
              ["http", "https"].contains(url.scheme?.lowercased() ?? ""),
              url.host != nil, url.user == nil, url.password == nil else {
            throw AgentRuntimeError.modelConfigurationUnavailable
        }
        let attachments = try request.images.map { image in
            guard let fileURL = image.fileURL else { throw AgentRuntimeError.invalidAttachment }
            return AgentMessageAttachment(
                name: image.name,
                mimeType: image.mimeType,
                kind: .image,
                localFileURL: fileURL
            )
        }
        let send: AgentResponsesModelClient.Transport = { urlRequest in
            guard let requestURL = urlRequest.url else { throw ChatOSAPIError.invalidEndpoint }
            let response = try await transport.send(.init(
                url: requestURL,
                method: "POST",
                headers: urlRequest.allHTTPHeaderFields ?? [:],
                body: urlRequest.httpBody,
                timeoutInterval: urlRequest.timeoutInterval,
                maximumResponseBytes: 2 * 1_024 * 1_024
            ))
            return (response.body, response.statusCode)
        }
        let capability = try AgentModelCapabilitySnapshot(
            revision: config.modelCapabilityRevision ?? "",
            contextWindowTokens: config.contextWindowTokens ?? 0,
            outputReserveTokens: config.outputReserveTokens ?? 0,
            protocolOverheadEstimatorID: config.protocolOverheadEstimatorID ?? "",
            tokenizerID: config.tokenizerID
        )
        guard config.maxOutputTokens.map({ $0 > 0 && $0 <= capability.outputReserveTokens }) ?? true else {
            throw AgentRuntimeError.modelConfigurationUnavailable
        }
        let model = try AgentResponsesModelClient(
            baseURL: url,
            model: config.model,
            apiKey: key,
            thinking: config.taskThinkingLevel,
            maximumOutputTokens: config.maxOutputTokens ?? capability.outputReserveTokens,
            promptCacheKey: "media-workflow:\(request.modelConfigID):\(config.taskThinkingLevel ?? "default")",
            capabilitySnapshot: capability, provider: config.provider, transport: send
        )
        let response = try await model.complete(
            messages: [
                .init(role: .system, content: Self.mediaWorkflowSystemPrompt),
                .init(role: .user, content: request.prompt, attachments: attachments),
            ],
            tools: [],
            timeout: 180
        )
        guard try await client.currentAuthenticationSessionID() == session else {
            throw ChatOSAPIError.unauthorized
        }
        let output = response.content.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !output.isEmpty else { throw AgentRuntimeError.invalidResponse }
        return output
    }

    private static let mediaWorkflowSystemPrompt = """
    你是 Chat OS 的 AI 创作工作流文本节点。理解并完整执行当前节点要求，结合提供的当前工作文本和附件给出准确回应。

    语言必须跟随用户最近一条有实际语义的消息；用户明确指定语言、格式或篇幅时优先遵循。只依据提供的内容，不臆造未提供或不可见的信息。回答直接、清晰，并给出节点要求所需的完整结果。
    """

    private func loadModelConfig(
        id: String,
        expectedAuthenticationSessionID: UUID? = nil
    ) async throws -> Config {
        if DeviceMemoryMode.enabled {
            guard let deviceModels else { throw AgentRuntimeError.modelConfigurationUnavailable }
            let session = try await client.currentAuthenticationSessionID()
            if let expectedAuthenticationSessionID, session != expectedAuthenticationSessionID {
                throw ChatOSAPIError.unauthorized
            }
            let local = try await deviceModels.resolveModel(id: id)
            guard try await client.currentAuthenticationSessionID() == session else { throw ChatOSAPIError.unauthorized }
            return Config(enabled: true, model: local.model, provider: local.provider, apiKey: local.apiKey,
                          baseURL: local.baseURL, modelCapabilityRevision: local.revision,
                          contextWindowTokens: local.contextWindowTokens, outputReserveTokens: local.outputReserveTokens,
                          protocolOverheadEstimatorID: "responses-json-v1", supportsImages: local.supportsImages)
        }
        do {
            return try await client.request(
                "/model-configs/\(id.urlPathEncoded)?include_secret=true",
                service: .userService,
                expectedAuthenticationSessionID: expectedAuthenticationSessionID
            )
        } catch ChatOSAPIError.server(let statusCode, _) where statusCode == 404 {
            throw AgentRuntimeError.modelConfigurationUnavailable
        } catch ChatOSAPIError.serverDetail(let statusCode, _, _, _) where statusCode == 404 {
            throw AgentRuntimeError.modelConfigurationUnavailable
        }
    }
}

private struct StorySessionBoundModel: AgentModelClient {
    let model: any AgentModelClient
    let client: ChatOSAPIClient
    let session: UUID
    let memoryCapabilitySnapshot: AgentModelCapabilitySnapshot?
    let workerTransportConfiguration: AgentWorkerModelTransportConfiguration?
    var usesServerSideCompaction: Bool { model.usesServerSideCompaction }
    var usesRuntimeCompaction: Bool { model.usesRuntimeCompaction }

    func validateWorkerTransportAuthorization() async throws {
        guard try await client.currentAuthenticationSessionID() == session else {
            throw ChatOSAPIError.unauthorized
        }
        try Task.checkCancellation()
    }

    func complete(messages: [AgentMessage], tools: [AgentToolDefinition], timeout: TimeInterval) async throws -> AgentMessage {
        try await validateWorkerTransportAuthorization()
        let response = try await model.complete(messages: messages, tools: tools, timeout: timeout)
        try await validateWorkerTransportAuthorization()
        return response
    }

    func stream(messages: [AgentMessage], tools: [AgentToolDefinition], timeout: TimeInterval,
                onEvent: @escaping @Sendable (AgentModelStreamEvent) async -> Void) async throws -> AgentMessage {
        try await validateWorkerTransportAuthorization()
        let response = try await model.stream(messages: messages, tools: tools, timeout: timeout, onEvent: onEvent)
        try await validateWorkerTransportAuthorization()
        return response
    }
}

private struct Config: Decodable {
    func capabilityIfPublished() throws -> AgentModelCapabilitySnapshot? {
        guard let revision = modelCapabilityRevision, let window = contextWindowTokens,
              let reserve = outputReserveTokens, let estimator = protocolOverheadEstimatorID else { return nil }
        return try AgentModelCapabilitySnapshot(revision: revision, contextWindowTokens: window,
            outputReserveTokens: reserve, protocolOverheadEstimatorID: estimator, tokenizerID: tokenizerID)
    }
    var enabled: Bool
    var model: String
    var provider: String?
    var apiKey: String?
    var baseURL: String?
    var taskThinkingLevel: String?
    var maxOutputTokens: Int?
    var modelCapabilityRevision: String?
    var contextWindowTokens: Int?
    var outputReserveTokens: Int?
    var protocolOverheadEstimatorID: String?
    var tokenizerID: String?
    var supportsImages: Bool?
    enum CodingKeys: String, CodingKey {
        case enabled, model, provider
        case apiKey = "api_key"
        case baseURL = "base_url"
        case taskThinkingLevel = "task_thinking_level"
        case maxOutputTokens = "max_output_tokens"
        case modelCapabilityRevision = "model_capability_revision"
        case contextWindowTokens = "context_window_tokens"
        case outputReserveTokens = "output_reserve_tokens"
        case protocolOverheadEstimatorID = "protocol_overhead_estimator_id"
        case tokenizerID = "tokenizer_id"
        case supportsImages = "supports_images"
    }
}
