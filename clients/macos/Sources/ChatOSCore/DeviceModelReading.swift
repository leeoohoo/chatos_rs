import Foundation

/// In-memory access only. No serialization or persistence of resolved credentials.
public struct DeviceModelConnection: Sendable {
    public let model: String
    public let provider: String
    public let baseURL: String
    public let apiKey: String
    public let revision: String
    public let contextWindowTokens: Int
    public let outputReserveTokens: Int
    public let supportsImages: Bool
    public let taskThinkingLevel: String?
    public let maxOutputTokens: Int?

    public init(model: String, provider: String, baseURL: String, apiKey: String, revision: String,
                contextWindowTokens: Int, outputReserveTokens: Int, supportsImages: Bool,
                taskThinkingLevel: String? = nil, maxOutputTokens: Int? = nil) {
        self.model = model
        self.provider = provider
        self.baseURL = baseURL
        self.apiKey = apiKey
        self.revision = revision
        self.contextWindowTokens = contextWindowTokens
        self.outputReserveTokens = outputReserveTokens
        self.supportsImages = supportsImages
        self.taskThinkingLevel = taskThinkingLevel
        self.maxOutputTokens = maxOutputTokens
    }
}

public protocol DeviceModelReading: Sendable {
    func availableModels() async throws -> [MediaGenerationModel]
    func resolveModel(id: String) async throws -> DeviceModelConnection
}
