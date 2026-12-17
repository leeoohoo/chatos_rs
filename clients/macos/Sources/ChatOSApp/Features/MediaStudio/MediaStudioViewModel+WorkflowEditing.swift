import ChatOSAPI
import ChatOSCore
import Combine
import Foundation
import UniformTypeIdentifiers

extension MediaStudioViewModel {
    var selectedWorkflow: MediaStudioWorkflow? {
        guard let selectedWorkflowID else { return nil }
        return workflowDraft ?? workflows.first { $0.id == selectedWorkflowID }
    }

    var selectedWorkflowNode: MediaStudioWorkflowNode? {
        guard let selectedWorkflowNodeID else { return nil }
        return selectedWorkflow?.nodes.first { $0.id == selectedWorkflowNodeID }
    }

    var isEditingWorkflow: Bool { workflowDraft != nil }
    var canEditWorkflow: Bool { isEditingWorkflow && !isSavingWorkflow && !isRunningWorkflow }

    func loadWorkflowsIfNeeded() {
        guard let ownerID, !hasLoadedWorkflows else { return }
        hasLoadedWorkflows = true
        isLoadingWorkflows = true
        let session = sessionID
        let store = workflowStore
        workflowPersistenceGeneration &+= 1
        let generation = workflowPersistenceGeneration
        workflowPersistenceTask?.cancel()
        workflowPersistenceTask = Task { [weak self] in
            let result: Result<[MediaStudioWorkflow], Error>
            do {
                result = .success(try await store.list(owner: ownerID))
            } catch {
                result = .failure(error)
            }
            guard let self, self.ownerID == ownerID, self.sessionID == session,
                  self.workflowPersistenceGeneration == generation else { return }
            switch result {
            case let .success(workflows): self.workflows = workflows
            case let .failure(error): self.errorMessage = error.localizedDescription
            }
            self.isLoadingWorkflows = false
            self.workflowPersistenceTask = nil
        }
    }

    func createWorkflow() {
        guard let ownerID, !isSavingWorkflow, !isLoadingWorkflows else { return }
        let node: MediaStudioWorkflowNode
        if let model = imageModels.first {
            node = .init(kind: .image, modelConfigID: model.id, prompt: "根据当前描述生成图片")
        } else if let model = textModels.first {
            node = .init(kind: .text, modelConfigID: model.id, prompt: "优化当前描述")
        } else {
            errorMessage = "请先配置一个可用的文本或图片模型。"
            return
        }
        var workflow = MediaStudioWorkflow(
            name: "工作流 \(workflows.count + 1)",
            nodes: [node]
        )
        workflow.graph = workflow.resolvedGraph
        persist(workflow, owner: ownerID, selectAfterSave: true)
    }

    func openWorkflow(_ workflow: MediaStudioWorkflow) {
        guard !isRunningWorkflow, !isEditingWorkflow else { return }
        selectedWorkflowID = workflow.id
        selectedWorkflowNodeID = workflow.nodes.first?.id
        workflowNodeStates = [:]
        workflowSavedAt = workflow.updatedAt
    }

    func beginWorkflowEditing() {
        guard !isEditingWorkflow, !isRunningWorkflow, !isSavingWorkflow,
              var workflow = selectedWorkflow else { return }
        workflow.graph = workflow.resolvedGraph
        workflowDraft = workflow
        workflowSavedAt = nil
        errorMessage = nil
    }

    func cancelWorkflowEditing() {
        guard canEditWorkflow else { return }
        discardWorkflowDraft()
        workflowSavedAt = selectedWorkflow?.updatedAt
        if let selectedWorkflowNodeID,
           let workflow = selectedWorkflow,
           !([workflow.resolvedGraph.startID, workflow.resolvedGraph.endID] + workflow.nodes.map(\.id))
            .contains(selectedWorkflowNodeID) {
            self.selectedWorkflowNodeID = workflow.nodes.first?.id
        }
        errorMessage = nil
    }

    func closeWorkflow() {
        guard !isRunningWorkflow, !isSavingWorkflow, !isEditingWorkflow else { return }
        clearWorkflowSelection()
    }

    private func clearWorkflowSelection() {
        selectedWorkflowID = nil
        selectedWorkflowNodeID = nil
        workflowNodeStates = [:]
        workflowSavedAt = nil
        errorMessage = nil
    }

    func discardWorkflowDraft() {
        let references = draftImageReferences
        draftImageReferences = []
        if let draft = workflowDraft, let ownerID, !references.isEmpty {
            let store = workflowStore
            Task {
                try? await store.discardUnreferencedImages(references, workflowID: draft.id, owner: ownerID)
            }
        }
        workflowDraft = nil
    }

    func editSelectedWorkflow(_ edit: (inout MediaStudioWorkflow) -> Void) {
        guard canEditWorkflow, var draft = workflowDraft else { return }
        edit(&draft)
        if draft != workflowDraft {
            workflowDraft = draft
            errorMessage = nil
        }
    }

    func editSelectedNode(_ edit: (inout MediaStudioWorkflowNode) -> Void) {
        guard let nodeID = selectedWorkflowNodeID else { return }
        editSelectedWorkflow { workflow in
            guard let index = workflow.nodes.firstIndex(where: { $0.id == nodeID }) else { return }
            edit(&workflow.nodes[index])
        }
    }

    func saveSelectedWorkflow() {
        guard canEditWorkflow, let ownerID, var workflow = workflowDraft else { return }
        workflow.updatedAt = Date()
        persist(workflow, owner: ownerID, selectAfterSave: false)
    }

    func deleteSelectedWorkflow() {
        guard let ownerID, let id = selectedWorkflowID,
              !isRunningWorkflow, !isSavingWorkflow, !isEditingWorkflow else { return }
        let session = sessionID
        let store = workflowStore
        isSavingWorkflow = true
        workflowPersistenceGeneration &+= 1
        let generation = workflowPersistenceGeneration
        workflowPersistenceTask?.cancel()
        workflowPersistenceTask = Task { [weak self] in
            do {
                try await store.delete(id: id, owner: ownerID)
                guard let self, self.ownerID == ownerID, self.sessionID == session,
                      self.workflowPersistenceGeneration == generation,
                      self.selectedWorkflowID == id else { return }
                self.workflows.removeAll { $0.id == id }
                self.clearWorkflowSelection()
            } catch {
                guard let self, self.ownerID == ownerID, self.sessionID == session,
                      self.workflowPersistenceGeneration == generation else { return }
                self.errorMessage = error.localizedDescription
            }
            guard let self, self.workflowPersistenceGeneration == generation else { return }
            self.isSavingWorkflow = false
            self.workflowPersistenceTask = nil
        }
    }

    @discardableResult
    func addWorkflowNode(
        _ kind: MediaStudioWorkflowNodeKind,
        insertingOn edge: MediaStudioWorkflowEdge? = nil,
        at position: MediaStudioWorkflowPosition? = nil
    ) -> Bool {
        guard canEditWorkflow, let workflow = workflowDraft else { return false }
        guard workflow.nodes.count < MediaStudioWorkflowValidator.maximumNodeCount else {
            errorMessage = "工作流最多包含 8 个创作或聚合节点。"
            return false
        }
        let model = workflowModels(for: kind).first
        guard kind == .aggregate || model != nil else {
            errorMessage = "当前没有可用于该节点类型的模型。"
            return false
        }
        let prompt: String = switch kind {
        case .text: "优化当前工作文本"
        case .image: "根据当前文本生成图片"
        case .video: "根据当前文本生成视频"
        case .aggregate: ""
        }
        let node = MediaStudioWorkflowNode(kind: kind, modelConfigID: model?.id ?? "", prompt: prompt)
        var graph = workflow.resolvedGraph
        let terminalEdges = graph.incomingEdges(to: graph.endID)
        let insertion = edge ?? (position == nil && terminalEdges.count == 1 ? terminalEdges.first : nil)
        if let insertion {
            guard let index = graph.edges.firstIndex(of: insertion) else { return false }
            graph.edges.replaceSubrange(index...index, with: [
                .init(sourceID: insertion.sourceID, targetID: node.id),
                .init(sourceID: node.id, targetID: insertion.targetID),
            ])
        }
        graph.positions[node.id] = position
        editSelectedWorkflow {
            $0.nodes.append(node)
            $0.graph = graph
        }
        selectedWorkflowNodeID = node.id
        return true
    }

    func removeSelectedWorkflowNode() {
        guard canEditWorkflow, let node = selectedWorkflowNode,
              let workflow = workflowDraft else { return }
        guard workflow.nodes.count > 1,
              node.kind == .aggregate || workflow.nodes.contains(where: {
                  $0.id != node.id && $0.kind != .aggregate
              }) else {
            errorMessage = "工作流至少需要一个创作节点。"
            return
        }
        var graph = workflow.resolvedGraph
        let incoming = graph.incomingEdges(to: node.id)
        let outgoing = graph.edges.filter { $0.sourceID == node.id }
        if incoming.count == 1, outgoing.count == 1,
           let index = graph.edges.firstIndex(of: outgoing[0]) {
            let bridge = MediaStudioWorkflowEdge(sourceID: incoming[0].sourceID, targetID: outgoing[0].targetID)
            if !graph.edges.contains(bridge) { graph.edges[index] = bridge }
        }
        graph.edges.removeAll { $0.sourceID == node.id || $0.targetID == node.id }
        graph.positions[node.id] = nil
        editSelectedWorkflow {
            $0.nodes.removeAll { $0.id == node.id }
            $0.graph = graph
        }
        selectedWorkflowNodeID = selectedWorkflow?.nodes.first?.id
    }

    func changeSelectedWorkflowNodeKind(_ kind: MediaStudioWorkflowNodeKind) {
        guard canEditWorkflow, let node = selectedWorkflowNode,
              node.kind != kind, kind != .aggregate else { return }
        guard let model = workflowModels(for: kind).first else {
            errorMessage = "当前没有可用于该节点类型的模型。"
            return
        }
        editSelectedNode {
            $0.kind = kind
            $0.modelConfigID = model.id
            $0.videoFirstFrameSourceID = nil
            if kind == .video {
                $0.videoSize = MediaStudioWorkflowValidator.supportedVideoSizes[0]
                $0.videoSeconds = MediaStudioWorkflowValidator.supportedVideoDurations[0]
                $0.videoRatio = MediaStudioWorkflowValidator.supportedVideoRatios[0]
                $0.referenceImages = Array($0.referenceImages.prefix(1))
            }
        }
    }

    func workflowModels(for kind: MediaStudioWorkflowNodeKind) -> [MediaGenerationModel] {
        switch kind {
        case .text: textModels
        case .image: imageModels
        case .video: videoModels
        case .aggregate: []
        }
    }

    @discardableResult
    func connectWorkflowNodes(from sourceID: UUID, to targetID: UUID) -> Bool {
        guard canEditWorkflow, let workflow = workflowDraft else { return false }
        let graph = workflow.resolvedGraph
        guard (sourceID == graph.startID || workflow.nodes.contains(where: { $0.id == sourceID })),
              (targetID == graph.endID || workflow.nodes.contains(where: { $0.id == targetID })),
              graph.canConnect(from: sourceID, to: targetID) else {
            errorMessage = "无法连线，请检查端口、重复连接和循环。"
            return false
        }
        if let node = workflow.nodes.first(where: { $0.id == targetID }),
           node.kind != .aggregate, !graph.incomingEdges(to: targetID).isEmpty {
            errorMessage = "模型节点已有输入。请先断开旧连线，或使用聚合节点。"
            return false
        }
        editSelectedWorkflow {
            $0.graph?.edges.append(.init(sourceID: sourceID, targetID: targetID))
        }
        return true
    }

    func disconnectWorkflowEdge(_ edge: MediaStudioWorkflowEdge) {
        editSelectedWorkflow { $0.graph?.edges.removeAll { $0 == edge } }
    }

    func reorderWorkflowInput(_ edge: MediaStudioWorkflowEdge, by offset: Int) {
        guard canEditWorkflow, let graph = workflowDraft?.graph else { return }
        let indices = graph.edges.indices.filter { graph.edges[$0].targetID == edge.targetID }
        guard let index = indices.firstIndex(where: { graph.edges[$0] == edge }),
              indices.indices.contains(index + offset) else { return }
        editSelectedWorkflow { $0.graph?.edges.swapAt(indices[index], indices[index + offset]) }
    }

    func moveWorkflowNode(_ id: UUID, to position: MediaStudioWorkflowPosition) {
        guard let workflow = workflowDraft else { return }
        let graph = workflow.resolvedGraph
        guard id == graph.startID || id == graph.endID
            || workflow.nodes.contains(where: { $0.id == id }) else { return }
        editSelectedWorkflow { $0.graph?.positions[id] = position }
    }

    func importWorkflowImage(from url: URL, nodeID: UUID) {
        guard canEditWorkflow, let ownerID, let workflow = workflowDraft,
              let node = workflow.nodes.first(where: { $0.id == nodeID }),
              node.kind != .aggregate else { return }
        let currentCount = node.referenceImages.count
        let maximum = node.kind == .video ? 1 : MediaStudioWorkflowValidator.maximumReferenceCount
        guard currentCount < maximum else {
            errorMessage = maximum == 1 ? "视频节点最多上传一张图片。" : "每处最多上传 8 张图片。"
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
                let reference = try await store.importImage(
                    .init(name: url.lastPathComponent, mimeType: Self.imageMIMEType(url), fileURL: url),
                    workflowID: workflow.id,
                    owner: ownerID
                )
                guard let self, self.ownerID == ownerID, self.sessionID == session,
                      self.workflowPersistenceGeneration == generation,
                      self.workflowDraft?.id == workflow.id,
                      let index = self.workflowDraft?.nodes.firstIndex(where: { $0.id == nodeID }) else {
                    try? await store.discardUnreferencedImages([reference], workflowID: workflow.id, owner: ownerID)
                    return
                }
                self.draftImageReferences.append(reference)
                self.workflowDraft?.nodes[index].referenceImages.append(reference)
            } catch {
                guard let self, self.ownerID == ownerID, self.sessionID == session,
                      self.workflowPersistenceGeneration == generation else { return }
                self.errorMessage = error.localizedDescription
            }
            guard let self, self.workflowPersistenceGeneration == generation else { return }
            self.isSavingWorkflow = false
            self.workflowPersistenceTask = nil
        }
    }

    func removeWorkflowImage(_ referenceID: UUID, nodeID: UUID) {
        editSelectedWorkflow { workflow in
            if let index = workflow.nodes.firstIndex(where: { $0.id == nodeID }) {
                workflow.nodes[index].referenceImages.removeAll { $0.id == referenceID }
            }
        }
    }

    private static func imageMIMEType(_ url: URL) -> String {
        UTType(filenameExtension: url.pathExtension)?.preferredMIMEType ?? "image/png"
    }
}
