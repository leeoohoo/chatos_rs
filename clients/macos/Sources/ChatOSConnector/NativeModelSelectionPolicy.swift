import ChatOSCore
import ChatOSModelCapabilities

extension GatewayModelConfigDTO {
    var isSelectableForChat: Bool {
        ModelWorkload.forModel(model) == .chat && LocalConnectorModelSelectionPolicy.permits(
            enabled: enabled != false, hasAPIKey: hasAPIKey != false
        )
    }
}
