import ChatOSModelCapabilities

public enum LocalConnectorModelSelectionPolicy {
    public static func permits(enabled: Bool, hasAPIKey: Bool) -> Bool {
        enabled && hasAPIKey
    }

    public static func models(from models: [LocalConnectorModelConfig]) -> [LocalConnectorModelConfig] {
        models.filter {
            ModelWorkload.forModel($0.modelName) == .chat
                && permits(enabled: $0.enabled, hasAPIKey: $0.hasAPIKey)
        }
    }
}
