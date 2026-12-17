import ChatOSCore
import ChatOSConnector
import ChatOSMediaWorkerClient
import Foundation

typealias ConversationRuntimeSettingsLoadRequest = (
    token: ConversationRuntimeSettingsLoadToken,
    task: Task<(ConversationRuntimeSettings, [ConversationModelOption]), Error>
)

private func awaitRuntimeSettingsLoad(
    _ task: Task<(ConversationRuntimeSettings, [ConversationModelOption]), Error>
) async -> Result<(ConversationRuntimeSettings, [ConversationModelOption]), Error> {
    do {
        let value = try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            task.cancel()
        }
        try Task.checkCancellation()
        return .success(value)
    } catch {
        return .failure(error)
    }
}

func awaitRuntimeSettingsLoadRequest(
    _ request: ConversationRuntimeSettingsLoadRequest?
) async -> Result<(ConversationRuntimeSettings, [ConversationModelOption]), Error>? {
    guard let request else { return nil }
    return await awaitRuntimeSettingsLoad(request.task)
}

@MainActor
final class ConversationComposerState: ObservableObject {
    @Published var isSending = false
    @Published var draft = ""
    @Published var attachments: [ConversationAttachmentDraft] = []
    @Published var attachmentError: String?
    @Published var selectedCapability: ConversationExplicitCapabilitySelection? {
        didSet {
            if oldValue != selectedCapability { pluginDesignSelection = nil }
        }
    }
    var pluginDesignSelection: PluginDesignSelection?
}

@MainActor
final class ConversationTimelineObservationState: ObservableObject {
    private(set) var revision = 0

    func invalidate() {
        objectWillChange.send()
        revision &+= 1
    }
}
