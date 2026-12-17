import ChatOSAPI
import ChatOSCore
import Combine
import Foundation

extension MediaStudioViewModel {
    func runSelectedWorkflow() {
        guard let ownerID, let workflow = selectedWorkflow,
              let runner = workflowRunner, !isRunningWorkflow, !isEditingWorkflow,
              !isSavingWorkflow, !isLoadingModels, !isLoadingHistory else {
            if workflowRunner == nil { errorMessage = "工作流文本服务尚未配置。" }
            return
        }
        do { try validateModels(for: workflow) } catch {
            errorMessage = error.localizedDescription
            return
        }
        let session = sessionID
        isRunningWorkflow = true
        workflowNodeStates = [:]
        errorMessage = nil
        workflowRunTask?.cancel()
        workflowRunTask = Task { [weak self] in
            do {
                let result = try await runner.run(
                    workflow,
                    owner: ownerID,
                    sessionEpoch: session
                ) { [weak self] event in
                    await MainActor.run {
                        guard let self, self.ownerID == ownerID,
                              self.sessionID == session,
                              self.selectedWorkflowID == workflow.id else { return }
                        self.applyWorkflowEvent(event)
                    }
                }
                guard let self, self.ownerID == ownerID, self.sessionID == session else { return }
                self.history.insert(contentsOf: result.imageHistory.reversed().filter {
                    self.historyTrashItems[$0.id] == nil
                }, at: 0)
                self.videoHistory.insert(contentsOf: result.videoHistory.reversed().filter {
                    self.historyTrashItems[$0.id] == nil
                }, at: 0)
                self.selectedWorkflowNodeID = workflow.resolvedGraph.endID
                self.isRunningWorkflow = false
                self.workflowRunTask = nil
            } catch is CancellationError {
                guard let self, self.ownerID == ownerID, self.sessionID == session else { return }
                if let running = self.workflowNodeStates.first(where: {
                    if case .running = $0.value { true } else { false }
                })?.key {
                    self.workflowNodeStates[running] = .failed("已停止")
                }
                self.isRunningWorkflow = false
                self.workflowRunTask = nil
                self.reloadHistoryAfterWorkflowInterruption()
            } catch {
                guard let self, self.ownerID == ownerID, self.sessionID == session else { return }
                if let running = self.workflowNodeStates.first(where: {
                    if case .running = $0.value { true } else { false }
                })?.key {
                    self.workflowNodeStates[running] = .failed(error.localizedDescription)
                }
                self.errorMessage = error.localizedDescription
                if case .blocked = self.workflowNodeStates[workflow.resolvedGraph.endID] {
                    self.selectedWorkflowNodeID = workflow.resolvedGraph.endID
                }
                self.isRunningWorkflow = false
                self.workflowRunTask = nil
                self.reloadHistoryAfterWorkflowInterruption()
            }
        }
    }

    func cancelWorkflowRun() {
        workflowRunTask?.cancel()
    }

    var hasPendingWorkflowPersistence: Bool {
        workflowPersistenceTask != nil
    }

    func waitForWorkflowPersistence() async {
        await workflowPersistenceTask?.value
    }

    func persist(
        _ workflow: MediaStudioWorkflow,
        owner: String,
        selectAfterSave: Bool
    ) {
        do { try MediaStudioWorkflowValidator.validate(workflow) } catch {
            errorMessage = error.localizedDescription
            return
        }
        let session = sessionID
        let store = workflowStore
        isSavingWorkflow = true
        workflowPersistenceGeneration &+= 1
        let generation = workflowPersistenceGeneration
        workflowPersistenceTask?.cancel()
        workflowPersistenceTask = Task { [weak self] in
            do {
                let saved = try await store.save(workflow, owner: owner)
                guard let self, self.ownerID == owner, self.sessionID == session,
                      self.workflowPersistenceGeneration == generation else { return }
                if saved {
                    if let index = self.workflows.firstIndex(where: { $0.id == workflow.id }) {
                        self.workflows[index] = workflow
                        self.discardWorkflowDraft()
                        self.workflowSavedAt = workflow.updatedAt
                    } else {
                        self.workflows.insert(workflow, at: 0)
                        if selectAfterSave {
                            self.openWorkflow(workflow)
                            self.isSavingWorkflow = false
                            self.beginWorkflowEditing()
                        }
                    }
                } else {
                    self.errorMessage = "工作流已被更新。请取消编辑并重新打开后再保存。"
                }
            } catch {
                guard let self, self.ownerID == owner, self.sessionID == session,
                      self.workflowPersistenceGeneration == generation else { return }
                self.errorMessage = error.localizedDescription
            }
            guard let self, self.workflowPersistenceGeneration == generation else { return }
            self.isSavingWorkflow = false
            self.workflowPersistenceTask = nil
        }
    }

    private func validateModels(for workflow: MediaStudioWorkflow) throws {
        try MediaStudioWorkflowValidator.validate(workflow)
        let imageInputs = try workflow.imageInputsByNode()
        for node in workflow.nodes {
            switch node.kind {
            case .text:
                guard let model = textModels.first(where: { $0.id == node.modelConfigID }) else {
                    throw MediaStudioWorkflowViewModelError.modelUnavailable
                }
                if !imageInputs[node.id, default: []].isEmpty || !node.referenceImages.isEmpty,
                   !model.supportsImageInput {
                    throw MediaStudioWorkflowViewModelError.textModelCannotReadImages
                }
            case .image:
                guard imageModels.contains(where: { $0.id == node.modelConfigID }) else {
                    throw MediaStudioWorkflowViewModelError.modelUnavailable
                }
            case .video:
                guard videoModels.contains(where: { $0.id == node.modelConfigID }) else {
                    throw MediaStudioWorkflowViewModelError.modelUnavailable
                }
            case .aggregate:
                break
            }
        }
    }

    private func applyWorkflowEvent(_ event: MediaStudioWorkflowRunEvent) {
        switch event {
        case let .started(id): workflowNodeStates[id] = .running(nil)
        case let .progress(id, progress):
            workflowNodeStates[id] = .running(progress.percent.map { "\($0)%" } ?? progress.status)
        case let .completed(id, result): workflowNodeStates[id] = .completed(result)
        case let .failed(id, message): workflowNodeStates[id] = .failed(message)
        case let .blocked(id, outputs): workflowNodeStates[id] = .blocked(outputs)
        }
    }

    private func reloadHistoryAfterWorkflowInterruption() {
        historyLoadTask?.cancel()
        historyLoadTask = nil
        historyLoadState.reset()
        hasLoadedHistory = false
        isLoadingHistory = false
        isLoadingMoreHistory = false
        loadHistoryIfNeeded()
    }
}

private enum MediaStudioWorkflowViewModelError: LocalizedError {
    case modelUnavailable
    case textModelCannotReadImages

    var errorDescription: String? {
        switch self {
        case .modelUnavailable: "工作流中有模型已停用或不可用，请重新选择。"
        case .textModelCannotReadImages: "该文本节点会接收图片，请选择支持图片输入的语言模型。"
        }
    }
}
