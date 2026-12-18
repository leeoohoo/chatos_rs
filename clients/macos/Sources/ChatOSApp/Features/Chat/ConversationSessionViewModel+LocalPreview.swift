import ChatOSCore
import Foundation

extension ConversationSessionViewModel {
    func showLocalPreview() {
        guard historySource == .initial, initialHistoryReadFailed,
              localPreviewTask == nil, let historyUseCase,
              isLocalAgentRuntimeReady, let activation = activationState.activeSession else { return }
        let generation = nextHistoryRequestGeneration()
        isLoadingLocalPreview = true
        localPreviewTask = Task { [weak self, sessionID] in
            let result: Result<ConversationHistorySnapshot, Error>
            do {
                result = .success(try await historyUseCase.loadLocalPreview(
                    sessionID: sessionID, requestGeneration: generation
                ))
            } catch {
                result = .failure(error)
            }
            guard !Task.isCancelled, let self, activationState.accepts(activation) else { return }
            localPreviewTask = nil
            isLoadingLocalPreview = false
            guard historySource != .transcript else { return }
            switch result {
            case let .success(snapshot):
                applyHistorySnapshot(snapshot)
            case let .failure(error):
                historyError = error.localizedDescription
            }
        }
    }

    func cancelLocalPreview() {
        localPreviewTask?.cancel()
        localPreviewTask = nil
        isLoadingLocalPreview = false
    }
}
