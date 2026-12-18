import ChatOSCore
import ChatOSConnector
import ChatOSMediaWorkerClient
import Foundation

extension ConversationSessionViewModel {
    func markNewerContentRead() {
        guard let activation = activationState.activeSession else { return }
        let kind = ConversationViewportMutationKind.markNewerContentRead
        viewportMutationTasks[kind]?.cancel()
        let token = viewportMutationState.begin(kind)
        let viewportUseCase = viewportUseCase
        let sessionID = sessionID
        viewportMutationTasks[kind] = Task { [weak self] in
            let snapshot = await viewportUseCase.markNewerContentRead(
                sessionID: sessionID
            )
            guard !Task.isCancelled,
                  let self,
                  self.activationState.accepts(activation),
                  self.viewportMutationState.accepts(token) else { return }
            self.applyHistorySnapshot(snapshot)
            self.finishViewportMutation(token)
        }
    }

    func focusAfterRefreshingAskUserPrompts(
        turnID: String?,
        promptID: String?,
        taskID: String?,
        runID: String?
    ) {
        focusAfterPromptRefreshTask?.cancel()
        let token = focusRefreshState.begin()
        guard promptID != nil,
              let promptRequest = beginAskUserPromptRefresh() else {
            focus(turnID: turnID, promptID: promptID, taskID: taskID, runID: runID)
            finishFocusRefresh(token)
            return
        }

        focusAfterPromptRefreshTask = Task { [weak self] in
            let result = await awaitAskUserPromptRefresh(promptRequest.task)
            guard !Task.isCancelled,
                  let self,
                  self.focusRefreshState.accepts(token) else { return }
            self.finishAskUserPromptRefresh(result, token: promptRequest.token)
            guard self.focusRefreshState.accepts(token) else { return }
            self.focus(
                turnID: turnID,
                promptID: promptID,
                taskID: taskID,
                runID: runID
            )
            self.finishFocusRefresh(token)
        }
    }

    private func finishFocusRefresh(_ token: ConversationFocusRefreshToken) {
        guard focusRefreshState.finish(token) else { return }
        focusAfterPromptRefreshTask = nil
    }

    func setTimelinePinnedToBottom(_ isPinned: Bool) {
        guard let activation = activationState.activeSession else { return }
        let kind = ConversationViewportMutationKind.timelineAnchor
        let latestTurnID = turns.last?.id
        viewportMutationTasks[kind]?.cancel()
        let token = viewportMutationState.begin(kind)
        let viewportUseCase = viewportUseCase
        let sessionID = sessionID
        viewportMutationTasks[kind] = Task { [weak self] in
            let snapshot = await viewportUseCase.updateTimelineAnchor(
                sessionID: sessionID,
                latestTurnID: latestTurnID,
                isPinnedToBottom: isPinned
            )
            guard !Task.isCancelled,
                  let self,
                  self.activationState.accepts(activation),
                  self.viewportMutationState.accepts(token) else { return }
            self.applyHistorySnapshot(snapshot)
            self.finishViewportMutation(token)
        }
    }

    private func finishViewportMutation(_ token: ConversationViewportMutationToken) {
        guard viewportMutationState.finish(token) else { return }
        viewportMutationTasks[token.kind] = nil
    }

    func cancelViewportMutations() {
        viewportMutationState.reset()
        viewportMutationTasks.values.forEach { $0.cancel() }
        viewportMutationTasks.removeAll()
    }
}
