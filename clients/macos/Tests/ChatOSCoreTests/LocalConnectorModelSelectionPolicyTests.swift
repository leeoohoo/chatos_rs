import ChatOSCore
import Testing

struct LocalConnectorModelSelectionPolicyTests {
    @Test
    func disabledOrCredentiallessModelsRemainUnavailable() {
        #expect(!LocalConnectorModelSelectionPolicy.permits(enabled: false, hasAPIKey: true))
        #expect(!LocalConnectorModelSelectionPolicy.permits(enabled: true, hasAPIKey: false))
    }

    @Test
    func legacyTaskFlagDoesNotAffectModelSelection() {
        let models = [model("general-only", taskEnabled: false), model("task", taskEnabled: true)]
        #expect(LocalConnectorModelSelectionPolicy.models(from: models)
            .map(\.id) == ["general-only", "task"])
    }

    @Test
    func agentModelsExcludeMediaEvenWhenVisionIsEnabled() {
        var chat = model("gpt-6-luna", taskEnabled: true)
        chat.supportsImages = true
        var image = model("gpt-image-2", taskEnabled: true)
        image.supportsImages = true
        let video = model("MiniMax-H3", taskEnabled: true)
        #expect(LocalConnectorModelSelectionPolicy.models(from: [chat, image, video])
            .map(\.id) == ["gpt-6-luna"])
    }

    private func model(_ id: String, taskEnabled: Bool) -> LocalConnectorModelConfig {
        .init(id: id, name: id, provider: "gpt", modelName: id,
              enabled: true, taskEnabled: taskEnabled, hasAPIKey: true,
              supportsImages: false, supportsReasoning: true)
    }
}
