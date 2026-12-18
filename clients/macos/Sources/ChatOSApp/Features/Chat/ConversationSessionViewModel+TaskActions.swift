import ChatOSCore
import ChatOSConnector
import ChatOSMediaWorkerClient
import Foundation

extension ConversationSessionViewModel {
    func makeTurnProcessViewModel(
        for turn: ConversationTurn
    ) -> TurnProcessViewModel? {
        turnProcessService.map {
            TurnProcessViewModel(turn: turn, service: $0)
        }
    }

    func makeMessageTaskWorkspaceViewModel(
        for turn: ConversationTurn,
        initialTaskID: String?,
        initialRunID: String?
    ) -> MessageTaskWorkspaceViewModel? {
        messageTaskGraphService.map {
            MessageTaskWorkspaceViewModel(
                turn: turn,
                graphService: $0,
                realtimeService: realtimeService,
                initialTaskID: initialTaskID,
                initialRunID: initialRunID
            )
        }
    }

    func isCancellingTask(_ taskID: String) -> Bool {
        cancellingTaskIDs.contains(taskID)
    }

    func isRecoveringTask(_ taskID: String) -> Bool {
        recoveringTaskIDs.contains(taskID)
    }

    func cancelTask(for turn: ConversationTurn, reply: ConversationAssistantReply) {
        guard let callback = reply.taskCallback,
              let messageTaskGraphUseCase,
              !cancellingTaskIDs.contains(callback.taskID) else { return }
        let fallbackLookup = turn.resolvedMessageTaskLookup
        let lookup = MessageTaskLookup(
            sessionID: callback.sourceSessionID ?? fallbackLookup.sessionID,
            turnID: callback.sourceTurnID ?? fallbackLookup.turnID,
            sourceUserMessageID: callback.sourceUserMessageID
                ?? fallbackLookup.sourceUserMessageID
        )
        let taskID = callback.taskID
        setTaskCancelling(taskID, true)
        taskCancellationError = nil
        taskCancellationTasks[taskID] = Task { [weak self] in
            do {
                try await messageTaskGraphUseCase.cancelTask(
                    messageID: turn.userMessage.id,
                    taskID: taskID,
                    lookup: lookup,
                    reason: "user requested cancellation from main chat"
                )
                guard !Task.isCancelled, let self else { return }
                self.refreshLatest()
            } catch {
                guard !Task.isCancelled, let self else { return }
                self.taskCancellationError = error.localizedDescription
            }
            guard let self else { return }
            self.setTaskCancelling(taskID, false)
            self.taskCancellationTasks[taskID] = nil
        }
    }

    func recoverTask(for turn: ConversationTurn, reply: ConversationAssistantReply) {
        guard let callback = reply.taskCallback,
              let messageTaskGraphUseCase,
              !recoveringTaskIDs.contains(callback.taskID),
              !cancellingTaskIDs.contains(callback.taskID) else { return }
        let fallbackLookup = turn.resolvedMessageTaskLookup
        let lookup = MessageTaskLookup(
            sessionID: callback.sourceSessionID ?? fallbackLookup.sessionID,
            turnID: callback.sourceTurnID ?? fallbackLookup.turnID,
            sourceUserMessageID: callback.sourceUserMessageID
                ?? fallbackLookup.sourceUserMessageID
        )
        let taskID = callback.taskID
        setTaskRecovering(taskID, true)
        taskRecoveryError = nil
        taskRecoveryTasks[taskID] = Task { [weak self] in
            do {
                try await messageTaskGraphUseCase.restartTask(
                    messageID: turn.userMessage.id,
                    taskID: taskID,
                    lookup: lookup,
                    reason: "user confirmed recovery after checking possible side effects"
                )
                guard !Task.isCancelled, let self else { return }
                self.refreshLatest()
            } catch {
                guard !Task.isCancelled, let self else { return }
                self.taskRecoveryError = error.localizedDescription
            }
            guard let self else { return }
            self.setTaskRecovering(taskID, false)
            self.taskRecoveryTasks[taskID] = nil
        }
    }

    func makeTaskReplyInspectorViewModel(
        selection: TaskReplySelection
    ) -> TaskReplyInspectorViewModel? {
        messageTaskGraphService.map {
            TaskReplyInspectorViewModel(
                selection: selection,
                service: $0,
                realtimeService: realtimeService
            )
        }
    }
}
