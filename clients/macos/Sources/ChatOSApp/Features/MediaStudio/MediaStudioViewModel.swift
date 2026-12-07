import ChatOSAPI
import ChatOSCore
import Combine
import Foundation
import UniformTypeIdentifiers

@MainActor
final class MediaStudioViewModel: ObservableObject {
    enum Section: String, CaseIterable, Identifiable {
        case workflow
        case image
        case video
        case story
        case history

        var id: Self { self }
    }

    typealias HistoryItem = MediaStudioImageHistoryItem
    typealias VideoHistoryItem = MediaStudioVideoHistoryItem

    enum VideoCanvasState: Equatable {
        case progress(VideoGenerationProgress)
        case failed
        case result(VideoHistoryItem)
        case empty
    }

    var videoCanvasState: VideoCanvasState {
        if isGeneratingVideo { return .progress(videoProgress ?? .init(status: "submitting")) }
        if let status = videoProgress?.status,
           ["failed", "submission_uncertain", "cancellation_requested"].contains(status) {
            return .failed
        }
        if let latest = videoHistory.first { return .result(latest) }
        return .empty
    }

    enum WorkflowNodeState: Equatable {
        case running(String?)
        case completed(MediaStudioWorkflowNodeResult)
        case failed(String)
        case blocked(MediaStudioWorkflowOutputs)
    }

    @Published var section: Section = .workflow
    @Published var prompt = ""
    @Published var selectedModelID: String?
    @Published var size = "1024x1024"
    @Published var count = 1
    @Published var videoPrompt = ""
    @Published var selectedVideoModelID: String? {
        didSet { normalizeVideoOptions() }
    }
    @Published var videoSize = "1280x720"
    @Published var videoRatio = "16:9"
    @Published var videoSeconds = 4
    @Published private(set) var inputImages: [ImageGenerationInputImage] = []
    @Published private(set) var videoInputImage: ImageGenerationInputImage?
    @Published private(set) var videoReferenceAudio: VideoGenerationInputAudio?
    @Published private(set) var models: [MediaGenerationModel] = []
    @Published private(set) var imageModels: [MediaGenerationModel] = []
    var textModels: [MediaGenerationModel] { models.filter(\.supportsChat) }
    @Published private(set) var videoModels: [MediaGenerationModel] = []
    @Published private(set) var history: [HistoryItem] = []
    @Published private(set) var videoHistory: [VideoHistoryItem] = []
    @Published private(set) var isLoadingModels = false
    @Published private(set) var isGenerating = false
    @Published private(set) var isGeneratingVideo = false
    @Published private(set) var isRecoveringVideoJob = false
    @Published private(set) var videoProgress: VideoGenerationProgress?
    @Published private(set) var errorMessage: String?
    @Published private(set) var historyErrorMessage: String?
    @Published private(set) var historyTrashItems: [String: MediaStudioHistoryTrashItem] = [:]
    @Published private(set) var isLoadingHistoryTrash = false
    @Published private(set) var isUpdatingHistoryTrash = false
    @Published private(set) var historyTrashFailedCount = 0
    @Published private(set) var isLoadingHistory = false
    @Published private(set) var isLoadingMoreHistory = false
    @Published private(set) var hasMoreHistory = false
    @Published private(set) var isLoadingVideoInputImage = false
    @Published private(set) var isLoadingVideoReferenceAudio = false
    @Published private(set) var isLoadingInputImages = false
    @Published private(set) var workflows: [MediaStudioWorkflow] = []
    @Published private(set) var selectedWorkflowID: UUID?
    @Published private var workflowDraft: MediaStudioWorkflow?
    @Published var selectedWorkflowNodeID: UUID?
    @Published private(set) var isLoadingWorkflows = false
    @Published private(set) var isSavingWorkflow = false
    @Published private(set) var isRunningWorkflow = false
    @Published private(set) var workflowNodeStates: [UUID: WorkflowNodeState] = [:]
    @Published private(set) var workflowSavedAt: Date?

    private let service: any MediaGenerationServicing
    private let imageGenerationUseCase: MediaStudioImageGenerationUseCase
    private let videoJobService: MediaStudioVideoJobService
    private let videoJobMaintenance: MediaStudioVideoJobMaintenance
    private let modelCatalogUseCase: MediaStudioModelCatalogUseCase
    private let historyStore: MediaStudioHistoryStore
    private let historyUseCase: MediaStudioHistoryUseCase
    private let imageReferenceUseCase: MediaStudioImageReferenceUseCase
    private let imageReferenceImporter: any MediaStudioImageReferenceImporting
    private let inputArtifacts: MediaStudioInputArtifactStore
    private let workflowStore: MediaStudioWorkflowStore
    private let workflowRunner: MediaStudioWorkflowRunner?
    let stories: StoryStudioViewModel
    private var hasLoaded = false
    private var hasLoadedHistory = false
    private var videoGenerationTask: Task<Void, Never>?
    private var imageGenerationTask: Task<Void, Never>?
    private var historyLoadTask: Task<Void, Never>?
    private var historyTrashLoadTask: Task<Void, Never>?
    private var hasLoadedHistoryTrash = false
    private var historyCursor: MediaStudioHistoryCursor?
    private var unreadableHistoryCount = 0
    private var historyLoadState = MediaStudioHistoryLoadState()
    private var modelsLoadTask: Task<Void, Never>?
    private var modelCatalogState = MediaStudioModelCatalogState()
    private var ownerID: String?
    private var sessionID = UUID()
    private var imageGenerationState = MediaStudioImageGenerationState()
    private var videoGenerationState = MediaStudioVideoGenerationState()
    private var hasAttemptedVideoRecovery = false
    private var hasAttemptedVideoJobMaintenance = false
    private var videoJobMaintenanceTask: Task<Void, Never>?
    private var videoInputSelectionID = UUID()
    private var videoInputTask: Task<Void, Never>?
    private var videoAudioSelectionID = UUID()
    private var videoAudioTask: Task<Void, Never>?
    private var inputImagesTask: Task<Void, Never>?
    private var imageReferenceState = MediaStudioImageReferenceState()
    private var workflowPersistenceTask: Task<Void, Never>?
    private var workflowPersistenceGeneration: UInt64 = 0
    private var workflowRunTask: Task<Void, Never>?
    private var draftImageReferences: [MediaStudioWorkflowImageReference] = []
    private var hasLoadedWorkflows = false

    init(
        service: any MediaGenerationServicing,
        historyStore: MediaStudioHistoryStore = MediaStudioHistoryStore(),
        videoJobStore: MediaStudioVideoJobStore = MediaStudioVideoJobStore(),
        imageTransport: any HTTPTransport = URLSessionHTTPTransport(),
        storyPlanner: (any StoryPlanningServicing)? = nil,
        textGenerator: (any MediaStudioTextGenerating)? = nil,
        workflowStore: MediaStudioWorkflowStore = MediaStudioWorkflowStore()
    ) {
        let inputArtifacts = MediaStudioInputArtifactStore()
        let storyStore = StoryProjectStore()
        let imageGenerationUseCase = MediaStudioImageGenerationUseCase(
            generator: service,
            history: historyStore
        )
        let videoJobService = MediaStudioVideoJobService(
            generator: service,
            history: historyStore,
            store: videoJobStore
        )
        self.service = service
        self.inputArtifacts = inputArtifacts
        self.imageGenerationUseCase = imageGenerationUseCase
        self.videoJobService = videoJobService
        self.workflowStore = workflowStore
        self.workflowRunner = textGenerator.map {
            MediaStudioWorkflowRunner(
                textGenerator: $0,
                imageGenerator: imageGenerationUseCase,
                videoGenerator: videoJobService,
                store: workflowStore
            )
        }
        self.videoJobMaintenance = MediaStudioVideoJobMaintenance(
            jobs: videoJobStore,
            history: historyStore,
            stories: storyStore
        )
        self.modelCatalogUseCase = MediaStudioModelCatalogUseCase(provider: service)
        self.historyStore = historyStore
        self.historyUseCase = MediaStudioHistoryUseCase(history: historyStore)
        let imageReferenceImporter = MediaStudioImageReferenceImporter(
            transport: imageTransport,
            artifacts: inputArtifacts
        )
        self.imageReferenceImporter = imageReferenceImporter
        self.imageReferenceUseCase = MediaStudioImageReferenceUseCase(
            importer: imageReferenceImporter
        )
        self.stories = StoryStudioViewModel(
            media: service,
            planner: storyPlanner,
            store: storyStore,
            videoJobStore: videoJobStore
        )
    }

    deinit {
        modelsLoadTask?.cancel()
        historyLoadTask?.cancel()
        historyTrashLoadTask?.cancel()
        imageGenerationTask?.cancel()
        videoGenerationTask?.cancel()
        videoJobMaintenanceTask?.cancel()
        inputImagesTask?.cancel()
        videoInputTask?.cancel()
        videoAudioTask?.cancel()
        workflowPersistenceTask?.cancel()
        workflowRunTask?.cancel()
        inputArtifacts.removeAll()
    }

    /// Authentication only establishes ownership. Catalogs and disk history are
    /// loaded by the visible workspace, not by the account bootstrap path.
    func bindAccount(userID: String) {
        guard ownerID != userID else { return }
        // A newly constructed studio is already in its signed-out baseline. Avoid
        // publishing dozens of redundant resets during authentication bootstrap;
        // besides unnecessary UI churn, Release Combine has crashed while lazily
        // installing the nested StoryStudio publisher on that first no-op reset.
        if ownerID != nil {
            resetForSignedOut()
        }
        ownerID = userID
    }

    func activate(userID: String) {
        bindAccount(userID: userID)
        // The visible workspace owns lazy loading. Bind from the authenticated session passed
        // by the view so its first mount cannot race AppModel's separate authentication sink.
        loadIfNeeded()
        maintainVideoJobsIfNeeded()
        if !isLoadingHistory { recoverVideoJobIfNeeded() }
    }

    private func loadHistoryIfNeeded() {
        guard let userID = ownerID, !hasLoadedHistory else { return }
        hasLoadedHistory = true
        isLoadingHistory = true
        let token = historyLoadState.begin(
            ownerUserID: userID,
            accountSessionID: sessionID,
            kind: .initial
        )
        let useCase = historyUseCase
        historyLoadTask = Task { [weak self] in
            let result: Result<MediaStudioHistoryPage, Error>
            do {
                result = .success(try await useCase.loadInitial(owner: userID))
            } catch {
                result = .failure(error)
            }
            guard !Task.isCancelled else { return }
            self?.finishHistoryLoad(result, token: token)
        }
    }

    func loadMoreHistory() {
        guard let ownerID, let cursor = historyCursor,
              !isLoadingHistory, !isLoadingMoreHistory else { return }
        let token = historyLoadState.begin(
            ownerUserID: ownerID,
            accountSessionID: sessionID,
            kind: .next(cursor)
        )
        let useCase = historyUseCase
        isLoadingMoreHistory = true
        historyLoadTask = Task { [weak self] in
            let result: Result<MediaStudioHistoryPage, Error>
            do {
                result = .success(try await useCase.loadNext(owner: ownerID, after: cursor))
            } catch {
                result = .failure(error)
            }
            guard !Task.isCancelled else { return }
            self?.finishHistoryLoad(result, token: token)
        }
    }

    private func finishHistoryLoad(
        _ result: Result<MediaStudioHistoryPage, Error>,
        token: MediaStudioHistoryLoadToken
    ) {
        guard historyLoadState.accepts(
            token,
            ownerUserID: ownerID,
            accountSessionID: sessionID
        ) else { return }
        switch result {
        case let .success(page):
            let collection: MediaStudioHistoryCollection
            switch token.kind {
            case .initial:
                collection = historyUseCase.replacing(with: page)
            case .next:
                collection = historyUseCase.merging(page, into: currentHistoryCollection())
            }
            applyHistoryCollection(collection)
        case let .failure(error):
            switch token.kind {
            case .initial:
                historyErrorMessage = "读取创作记录失败：\(error.localizedDescription)"
            case .next:
                historyErrorMessage = "读取更多创作记录失败：\(error.localizedDescription)"
            }
        }
        guard historyLoadState.finish(token) else { return }
        switch token.kind {
        case .initial:
            isLoadingHistory = false
            recoverVideoJobIfNeeded()
        case .next: isLoadingMoreHistory = false
        }
        historyLoadTask = nil
    }

    private func currentHistoryCollection() -> MediaStudioHistoryCollection {
        MediaStudioHistoryCollection(
            images: history,
            videos: videoHistory,
            unreadableCount: unreadableHistoryCount,
            nextCursor: historyCursor
        )
    }

    private func applyHistoryCollection(_ collection: MediaStudioHistoryCollection) {
        history = collection.images.filter { historyTrashItems[$0.id] == nil }
        videoHistory = collection.videos.filter { historyTrashItems[$0.id] == nil }
        historyCursor = collection.nextCursor
        hasMoreHistory = collection.nextCursor != nil
        unreadableHistoryCount = collection.unreadableCount
        updateHistoryReadError()
    }

    private func updateHistoryReadError() {
        historyErrorMessage = unreadableHistoryCount > 0
            ? "有 \(unreadableHistoryCount) 条记录无法读取，原文件已保留。"
            : nil
    }

    var selectedModel: MediaGenerationModel? {
        guard let selectedModelID else { return nil }
        return imageModels.first(where: { $0.id == selectedModelID })
    }

    var inputImage: ImageGenerationInputImage? { inputImages.first }

    var canGenerate: Bool {
        !isGenerating && !isLoadingInputImages
            && ownerID != nil && !isLoadingHistory
            && selectedModel != nil
            && !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var selectedVideoModel: MediaGenerationModel? {
        guard let selectedVideoModelID else { return nil }
        return videoModels.first(where: { $0.id == selectedVideoModelID })
    }

    var canGenerateVideo: Bool {
        !isGeneratingVideo
            && !isRecoveringVideoJob
            && !isLoadingVideoInputImage
            && !isLoadingVideoReferenceAudio
            && ownerID != nil && !isLoadingHistory
            && selectedVideoModelID != nil
            && !videoPrompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    func loadIfNeeded() {
        guard ownerID != nil else { return }
        loadHistoryIfNeeded()
        loadSelectedSectionIfNeeded()
        guard !hasLoaded else { return }
        hasLoaded = true
        loadModels()
    }

    func loadSelectedSectionIfNeeded() {
        guard let ownerID else { return }
        switch section {
        case .story:
            stories.activate(userID: ownerID)
        case .history:
            loadHistoryTrashIfNeeded()
            stories.activate(userID: ownerID)
        case .workflow:
            loadWorkflowsIfNeeded()
        case .image, .video:
            break
        }
    }

    var canUpdateHistoryTrash: Bool {
        hasLoadedHistoryTrash && !isUpdatingHistoryTrash && !isLoadingHistory
    }

    var canPurgeHistoryTrash: Bool {
        canUpdateHistoryTrash && !isRunningWorkflow && !isLoadingInputImages && !isLoadingVideoInputImage
            && !isGeneratingVideo && !isRecoveringVideoJob
    }

    func loadHistoryTrashIfNeeded() {
        guard let ownerID, !hasLoadedHistoryTrash, historyTrashLoadTask == nil else { return }
        let session = sessionID
        historyTrashFailedCount = 0
        isLoadingHistoryTrash = true
        historyTrashLoadTask = Task { [weak self, historyStore] in
            let result: Result<MediaStudioHistoryTrash, Error>
            do {
                result = .success(try await historyStore.loadTrash(owner: ownerID))
            } catch {
                result = .failure(error)
            }
            guard let self, self.sessionID == session else { return }
            self.historyTrashLoadTask = nil
            self.isLoadingHistoryTrash = false
            switch result {
            case .success(let trash):
                self.hasLoadedHistoryTrash = true
                self.applyHistoryTrash(trash)
            case .failure:
                self.historyTrashFailedCount = 1
            }
        }
    }

    func moveHistoryItemToTrash(_ item: MediaStudioHistoryTrashItem) async -> Bool {
        guard let ownerID, canUpdateHistoryTrash else { return false }
        let session = sessionID
        isUpdatingHistoryTrash = true
        historyTrashFailedCount = 0
        defer { if sessionID == session { isUpdatingHistoryTrash = false } }
        do {
            let trash = try await historyStore.moveToTrash(item, owner: ownerID)
            guard sessionID == session else { return false }
            applyHistoryTrash(trash)
            return true
        } catch {
            if sessionID == session { historyTrashFailedCount = 1 }
            return false
        }
    }

    func restoreHistoryItem(_ id: String) async {
        guard let ownerID, canUpdateHistoryTrash else { return }
        let session = sessionID
        isUpdatingHistoryTrash = true
        historyTrashFailedCount = 0
        defer { if sessionID == session { isUpdatingHistoryTrash = false } }
        do {
            let result = try await historyStore.restoreFromTrash(id: id, owner: ownerID)
            guard sessionID == session else { return }
            applyHistoryTrash(result.trash)
            var page = result.page
            page.nextCursor = historyCursor
            applyHistoryCollection(historyUseCase.merging(page, into: currentHistoryCollection()))
        } catch {
            if sessionID == session { historyTrashFailedCount = 1 }
        }
    }

    func purgeHistoryTrash(_ ids: [String]) async {
        guard let ownerID, canPurgeHistoryTrash else { return }
        let session = sessionID
        isUpdatingHistoryTrash = true
        historyTrashFailedCount = 0
        defer { if sessionID == session { isUpdatingHistoryTrash = false } }
        do {
            let result = try await historyStore.permanentlyDelete(ids: ids, owner: ownerID, jobs: videoJobMaintenance.jobs)
            guard sessionID == session else { return }
            applyHistoryTrash(result.trash)
            historyTrashFailedCount = result.failedCount
        } catch {
            guard sessionID == session else { return }
            historyTrashFailedCount = 1
            if let trash = try? await historyStore.loadTrash(owner: ownerID), sessionID == session {
                applyHistoryTrash(trash)
            }
        }
    }

    func historyTrashPreview(id: String) async -> MediaStudioHistoryTrashPreview? {
        guard let ownerID, let item = historyTrashItems[id] else { return nil }
        let session = sessionID
        let preview = try? await historyStore.trashPreview(for: item, owner: ownerID)
        guard sessionID == session, historyTrashItems[id] == item else { return nil }
        return preview
    }

    private func applyHistoryTrash(_ trash: MediaStudioHistoryTrash) {
        historyTrashItems = trash.items
        history.removeAll { trash.items[$0.id] != nil }
        videoHistory.removeAll { trash.items[$0.id] != nil || trash.purgedVideoIDs.contains($0.id) }
    }

    func reloadModels() {
        guard ownerID != nil else { return }
        hasLoaded = true
        loadModels()
    }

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

    private func discardWorkflowDraft() {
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

    func dismissError() {
        errorMessage = nil
    }

    private func persist(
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

    private static func imageMIMEType(_ url: URL) -> String {
        UTType(filenameExtension: url.pathExtension)?.preferredMIMEType ?? "image/png"
    }

    func generate() {
        guard canGenerate, let selectedModelID, let ownerID else { return }
        let session = sessionID
        let token = imageGenerationState.begin(
            ownerUserID: ownerID,
            accountSessionID: session
        )
        let submittedPrompt = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        let request = ImageGenerationRequest(
            modelConfigID: selectedModelID, prompt: submittedPrompt,
            size: size == "auto" ? nil : size, count: count,
            referenceImages: inputImages
        )
        isGenerating = true
        errorMessage = nil
        let useCase = imageGenerationUseCase
        imageGenerationTask?.cancel()
        imageGenerationTask = Task { [weak self] in
            let outcome: Result<MediaStudioImageGenerationOutcome, Error>
            do {
                outcome = .success(try await useCase.generate(request: request, owner: ownerID))
            } catch {
                outcome = .failure(error)
            }
            guard !Task.isCancelled else { return }
            self?.finishImageGeneration(
                outcome,
                prompt: submittedPrompt,
                token: token
            )
        }
    }

    private func finishImageGeneration(
        _ result: Result<MediaStudioImageGenerationOutcome, Error>,
        prompt: String,
        token: MediaStudioImageGenerationToken
    ) {
        guard imageGenerationState.accepts(
            token,
            ownerUserID: ownerID,
            accountSessionID: sessionID
        ) else { return }
        switch result {
        case let .success(outcome):
            switch outcome {
            case let .saved(item):
                history.insert(item, at: 0)
            case let .generatedWithoutPersistence(result, message):
                // Keep the generated result visible even when the disk/download fails.
                history.insert(
                    HistoryItem(
                        id: result.id,
                        prompt: prompt,
                        modelName: result.modelName,
                        createdAt: ISO8601DateFormatter().date(from: result.createdAt) ?? Date(),
                        images: result.images
                    ),
                    at: 0
                )
                historyErrorMessage = "图片已生成，但未能保存到本机：\(message)"
                errorMessage = historyErrorMessage
            }
        case let .failure(error):
            errorMessage = error.localizedDescription
        }
        guard imageGenerationState.finish(token) else { return }
        isGenerating = false
        imageGenerationTask = nil
    }

    func generateVideo() {
        guard canGenerateVideo, let selectedVideoModelID, let ownerID else { return }
        let token = videoGenerationState.begin(
            ownerUserID: ownerID,
            accountSessionID: sessionID
        )
        let submittedPrompt = videoPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
        let request = VideoGenerationRequest(
            modelConfigID: selectedVideoModelID, prompt: submittedPrompt,
            size: videoSize, seconds: videoSeconds, inputImage: videoInputImage,
            referenceAudio: videoReferenceAudio, ratio: videoRatio
        )
        isGeneratingVideo = true
        videoProgress = .init(status: "submitting")
        errorMessage = nil
        let jobService = videoJobService
        let sessionEpoch = sessionID
        videoGenerationTask?.cancel()
        videoGenerationTask = Task { [weak self] in
            let outcome: Result<MediaStudioVideoGenerationOutcome, Error>
            do {
                outcome = .success(try await jobService.submit(
                    request: request,
                    owner: ownerID,
                    sessionEpoch: sessionEpoch
                ) { [weak self] progress in
                    await MainActor.run {
                        self?.applyVideoProgress(progress, token: token)
                    }
                })
            } catch is CancellationError {
                guard !Task.isCancelled else { return }
                self?.finishCancelledVideoGeneration(token: token)
                return
            } catch {
                outcome = .failure(error)
            }
            self?.finishVideoGeneration(outcome, token: token)
        }
    }

    private func recoverVideoJobIfNeeded() {
        guard !hasAttemptedVideoRecovery,
              let ownerID,
              videoGenerationTask == nil else { return }
        hasAttemptedVideoRecovery = true
        let token = videoGenerationState.begin(
            ownerUserID: ownerID,
            accountSessionID: sessionID
        )
        let sessionEpoch = sessionID
        let jobService = videoJobService
        isRecoveringVideoJob = true
        videoGenerationTask = Task { [weak self] in
            do {
                let result = try await jobService.recover(
                    owner: ownerID,
                    sessionEpoch: sessionEpoch
                ) { [weak self] progress in
                    await MainActor.run {
                        self?.applyVideoProgress(progress, token: token)
                    }
                }
                switch result {
                case .none:
                    self?.finishEmptyVideoRecovery(token: token)
                case let .needsReview(progress, message):
                    self?.finishVideoRecoveryReview(
                        progress: progress,
                        message: message,
                        token: token
                    )
                case let .finished(outcome):
                    self?.finishVideoGeneration(.success(outcome), token: token)
                }
            } catch is CancellationError {
                return
            } catch {
                self?.finishVideoGeneration(.failure(error), token: token)
            }
        }
    }

    private func maintainVideoJobsIfNeeded() {
        guard !hasAttemptedVideoJobMaintenance, let ownerID else { return }
        hasAttemptedVideoJobMaintenance = true
        let maintenance = videoJobMaintenance
        videoJobMaintenanceTask = Task {
            _ = try? await maintenance.run(owner: ownerID)
        }
    }

    private func finishEmptyVideoRecovery(token: MediaStudioVideoGenerationToken) {
        guard videoGenerationState.accepts(
            token,
            ownerUserID: ownerID,
            accountSessionID: sessionID
        ), videoGenerationState.finish(token) else { return }
        isGeneratingVideo = false
        isRecoveringVideoJob = false
        videoProgress = nil
        videoGenerationTask = nil
    }

    private func finishVideoRecoveryReview(
        progress: VideoGenerationProgress,
        message: String,
        token: MediaStudioVideoGenerationToken
    ) {
        guard videoGenerationState.accepts(
            token,
            ownerUserID: ownerID,
            accountSessionID: sessionID
        ), videoGenerationState.finish(token) else { return }
        isGeneratingVideo = false
        isRecoveringVideoJob = false
        videoProgress = progress
        errorMessage = message
        videoGenerationTask = nil
    }

    private func applyVideoProgress(
        _ progress: VideoGenerationProgress,
        token: MediaStudioVideoGenerationToken
    ) {
        guard videoGenerationState.accepts(
            token,
            ownerUserID: ownerID,
            accountSessionID: sessionID
        ) else { return }
        isRecoveringVideoJob = false
        isGeneratingVideo = true
        videoProgress = progress
    }

    private func finishVideoGeneration(
        _ result: Result<MediaStudioVideoGenerationOutcome, Error>,
        token: MediaStudioVideoGenerationToken
    ) {
        guard videoGenerationState.accepts(
            token,
            ownerUserID: ownerID,
            accountSessionID: sessionID
        ) else { return }
        switch result {
        case let .success(outcome):
            switch outcome {
            case let .saved(item):
                if historyTrashItems[item.id] == nil {
                    videoHistory.insert(item, at: 0)
                }
                videoProgress = .init(status: "completed", percent: 100)
            case let .generatedWithoutPersistence(message):
                historyErrorMessage = "视频已生成，但未能保存到本机：\(message)"
                errorMessage = historyErrorMessage
                videoProgress = .init(status: "failed")
            }
        case let .failure(error):
            errorMessage = error.localizedDescription
            if let jobError = error as? MediaStudioVideoJobServiceError,
               jobError == .unresolvedSubmission {
                videoProgress = .init(status: "submission_uncertain")
            } else {
                videoProgress = .init(status: "failed")
            }
        }
        guard videoGenerationState.finish(token) else { return }
        isGeneratingVideo = false
        isRecoveringVideoJob = false
        videoGenerationTask = nil
    }

    private func finishCancelledVideoGeneration(token: MediaStudioVideoGenerationToken) {
        guard videoGenerationState.accepts(
            token,
            ownerUserID: ownerID,
            accountSessionID: sessionID
        ) else { return }
        guard videoGenerationState.finish(token) else { return }
        videoProgress = nil
        isGeneratingVideo = false
        isRecoveringVideoJob = false
        videoGenerationTask = nil
    }

    func cancelVideoGeneration() {
        videoGenerationState.reset()
        videoGenerationTask?.cancel()
        videoGenerationTask = nil
        isGeneratingVideo = false
        isRecoveringVideoJob = false
        videoProgress = nil
    }

    func selectInputImage(from url: URL) {
        addInputImages(from: [url])
    }

    func addInputImages(from urls: [URL]) {
        guard let ownerID, !urls.isEmpty else { return }
        do {
            try imageReferenceUseCase.validateCapacity(
                currentCount: inputImages.count,
                requestedCount: urls.count
            )
        } catch {
            errorMessage = error.localizedDescription
            return
        }
        inputImagesTask?.cancel()
        let token = imageReferenceState.begin(
            ownerUserID: ownerID,
            accountSessionID: sessionID,
            source: .localFiles
        )
        let useCase = imageReferenceUseCase
        let current = inputImages
        errorMessage = nil
        isLoadingInputImages = true
        inputImagesTask = Task { [weak self] in
            let result: Result<[ImageGenerationInputImage], Error>
            do {
                result = .success(try await useCase.importLocalFiles(urls, current: current))
            } catch {
                result = .failure(error)
            }
            guard !Task.isCancelled else { return }
            self?.finishImageReferenceImport(result, token: token)
        }
    }

    func addGeneratedImagesAsReferences(_ assets: [GeneratedMediaAsset]) {
        guard let ownerID, !assets.isEmpty,
              assets.allSatisfy({ asset in history.contains { $0.images.contains(asset) } }) else { return }
        do {
            try imageReferenceUseCase.validateCapacity(
                currentCount: inputImages.count,
                requestedCount: assets.count
            )
        } catch {
            errorMessage = error.localizedDescription
            return
        }
        inputImagesTask?.cancel()
        let token = imageReferenceState.begin(
            ownerUserID: ownerID,
            accountSessionID: sessionID,
            source: .generatedHistory
        )
        let useCase = imageReferenceUseCase
        let current = inputImages
        let authorizedHistory = history
        errorMessage = nil
        isLoadingInputImages = true
        inputImagesTask = Task { [weak self] in
            let result: Result<[ImageGenerationInputImage], Error>
            do {
                result = .success(try await useCase.importGeneratedAssets(
                    assets,
                    authorizedBy: authorizedHistory,
                    current: current
                ))
            } catch {
                result = .failure(error)
            }
            guard !Task.isCancelled else { return }
            self?.finishImageReferenceImport(result, token: token)
        }
    }

    private func finishImageReferenceImport(
        _ result: Result<[ImageGenerationInputImage], Error>,
        token: MediaStudioImageReferenceToken
    ) {
        guard imageReferenceState.accepts(
            token,
            ownerUserID: ownerID,
            accountSessionID: sessionID
        ) else {
            if case let .success(images) = result {
                for image in images where !inputImages.contains(image) {
                    inputArtifacts.removeIfManaged(image.fileURL)
                }
            }
            return
        }
        switch result {
        case let .success(images): inputImages = images
        case let .failure(error): errorMessage = error.localizedDescription
        }
        guard imageReferenceState.finish(token) else { return }
        isLoadingInputImages = false
        inputImagesTask = nil
    }

    func removeInputImage() {
        guard !isGenerating else { return }
        imageReferenceState.reset()
        inputImagesTask?.cancel()
        inputImagesTask = nil
        isLoadingInputImages = false
        let fileURLs = inputImages.compactMap(\.fileURL)
        inputImages = []
        for fileURL in fileURLs { inputArtifacts.removeIfManaged(fileURL) }
    }

    func removeInputImage(at index: Int) {
        guard inputImages.indices.contains(index), !isGenerating else { return }
        if isLoadingInputImages {
            imageReferenceState.reset()
            inputImagesTask?.cancel()
            inputImagesTask = nil
            isLoadingInputImages = false
        }
        let removed = inputImages.remove(at: index)
        inputArtifacts.removeIfManaged(removed.fileURL)
    }

    func selectVideoInputImage(from url: URL) {
        let artifacts = inputArtifacts
        loadVideoInputImage {
            try await artifacts.importImage(from: url)
        }
    }

    func useGeneratedImageForVideo(_ asset: GeneratedMediaAsset) {
        // A dismissed picker from a previous account must not import that account's media.
        guard ownerID != nil,
              history.contains(where: { $0.images.contains(asset) }),
              let url = asset.url,
              url.isFileURL else { return }
        section = .video
        let artifacts = inputArtifacts
        loadVideoInputImage {
            try await artifacts.importImage(
                from: url,
                name: "generated-\(asset.id).\(url.pathExtension)",
                mimeType: asset.mimeType
            )
        }
    }

    private func loadVideoInputImage(_ load: @escaping @Sendable () async throws -> ImageGenerationInputImage) {
        videoInputTask?.cancel()
        videoInputSelectionID = UUID()
        let selection = videoInputSelectionID
        errorMessage = nil
        isLoadingVideoInputImage = true
        let session = sessionID
        videoInputTask = Task { [weak self] in
            let result: Result<ImageGenerationInputImage, Error>
            do {
                result = .success(try await load())
            } catch {
                result = .failure(error)
            }
            guard !Task.isCancelled,
                  let self,
                  self.sessionID == session,
                  self.videoInputSelectionID == selection else {
                if case let .success(image) = result {
                    self?.inputArtifacts.removeIfManaged(image.fileURL)
                }
                return
            }
            switch result {
            case let .success(image):
                let previousURL = self.videoInputImage?.fileURL
                self.videoInputImage = image
                self.inputArtifacts.removeIfManaged(previousURL)
            case let .failure(error): self.errorMessage = error.localizedDescription
            }
            self.isLoadingVideoInputImage = false
            self.videoInputTask = nil
        }
    }

    func removeVideoInputImage() {
        videoInputSelectionID = UUID()
        videoInputTask?.cancel()
        videoInputTask = nil
        isLoadingVideoInputImage = false
        let fileURL = videoInputImage?.fileURL
        videoInputImage = nil
        inputArtifacts.removeIfManaged(fileURL)
    }

    func selectVideoReferenceAudio(from url: URL) {
        videoAudioTask?.cancel()
        videoAudioSelectionID = UUID()
        let selection = videoAudioSelectionID
        let session = sessionID
        errorMessage = nil
        isLoadingVideoReferenceAudio = true
        let artifacts = inputArtifacts
        videoAudioTask = Task { [weak self] in
            let result: Result<VideoGenerationInputAudio, Error>
            do {
                result = .success(try await artifacts.importAudio(from: url))
            } catch {
                result = .failure(error)
            }
            guard !Task.isCancelled,
                  let self,
                  self.sessionID == session,
                  self.videoAudioSelectionID == selection else {
                if case let .success(audio) = result {
                    self?.inputArtifacts.removeIfManaged(audio.fileURL)
                }
                return
            }
            switch result {
            case let .success(audio):
                let previousURL = self.videoReferenceAudio?.fileURL
                self.videoReferenceAudio = audio
                self.inputArtifacts.removeIfManaged(previousURL)
            case let .failure(error): self.errorMessage = error.localizedDescription
            }
            self.isLoadingVideoReferenceAudio = false
            self.videoAudioTask = nil
        }
    }

    func removeVideoReferenceAudio() {
        videoAudioSelectionID = UUID()
        videoAudioTask?.cancel()
        videoAudioTask = nil
        isLoadingVideoReferenceAudio = false
        let fileURL = videoReferenceAudio?.fileURL
        videoReferenceAudio = nil
        inputArtifacts.removeIfManaged(fileURL)
    }

    func reportInputImageError(_ error: Error) {
        errorMessage = error.localizedDescription
    }

    func resetForSignedOut() {
        if stories.owner != nil {
            stories.reset()
        }
        sessionID = UUID()
        imageGenerationState.reset()
        videoGenerationState.reset()
        discardWorkflowDraft()
        ownerID = nil
        imageGenerationTask?.cancel()
        imageGenerationTask = nil
        imageReferenceState.reset()
        inputImagesTask?.cancel()
        inputImagesTask = nil
        isLoadingInputImages = false
        historyLoadTask?.cancel()
        historyLoadTask = nil
        historyLoadState.reset()
        isLoadingHistory = false
        isLoadingMoreHistory = false
        hasMoreHistory = false
        historyCursor = nil
        unreadableHistoryCount = 0
        historyErrorMessage = nil
        historyTrashLoadTask?.cancel()
        historyTrashLoadTask = nil
        hasLoadedHistoryTrash = false
        historyTrashItems = [:]
        isLoadingHistoryTrash = false
        isUpdatingHistoryTrash = false
        historyTrashFailedCount = 0
        modelCatalogState.reset()
        modelsLoadTask?.cancel()
        modelsLoadTask = nil
        videoGenerationTask?.cancel()
        videoGenerationTask = nil
        videoJobMaintenanceTask?.cancel()
        videoJobMaintenanceTask = nil
        workflowPersistenceTask?.cancel()
        workflowPersistenceTask = nil
        workflowPersistenceGeneration &+= 1
        workflowRunTask?.cancel()
        workflowRunTask = nil
        hasLoaded = false
        hasLoadedHistory = false
        hasLoadedWorkflows = false
        hasAttemptedVideoRecovery = false
        hasAttemptedVideoJobMaintenance = false
        prompt = ""
        selectedModelID = nil
        inputImages = []
        videoPrompt = ""
        selectedVideoModelID = nil
        removeVideoInputImage()
        removeVideoReferenceAudio()
        models = []
        imageModels = []
        videoModels = []
        history = []
        videoHistory = []
        workflows = []
        selectedWorkflowID = nil
        selectedWorkflowNodeID = nil
        isLoadingWorkflows = false
        isSavingWorkflow = false
        isRunningWorkflow = false
        workflowNodeStates = [:]
        workflowSavedAt = nil
        isLoadingModels = false
        isGenerating = false
        isGeneratingVideo = false
        isRecoveringVideoJob = false
        videoProgress = nil
        errorMessage = nil
        inputArtifacts.removeAll()
    }

    private func loadModels() {
        guard let ownerID else { return }
        let token = modelCatalogState.begin(
            ownerUserID: ownerID,
            accountSessionID: sessionID
        )
        modelsLoadTask?.cancel()
        let useCase = modelCatalogUseCase
        isLoadingModels = true
        errorMessage = nil
        modelsLoadTask = Task { [weak self] in
            let result: Result<MediaStudioModelCatalog, Error>
            do {
                result = .success(try await useCase.load())
            } catch {
                result = .failure(error)
            }
            guard !Task.isCancelled else { return }
            self?.finishModelCatalogLoad(result, token: token)
        }
    }

    private func finishModelCatalogLoad(
        _ result: Result<MediaStudioModelCatalog, Error>,
        token: MediaStudioModelCatalogToken
    ) {
        guard modelCatalogState.accepts(
            token,
            ownerUserID: ownerID,
            accountSessionID: sessionID
        ) else { return }
        switch result {
        case let .success(catalog):
            models = catalog.allModels
            imageModels = catalog.imageModels
            videoModels = catalog.videoModels
            if !imageModels.contains(where: { $0.id == selectedModelID }) {
                selectedModelID = imageModels.first?.id
            }
            if !videoModels.contains(where: { $0.id == selectedVideoModelID }) {
                selectedVideoModelID = videoModels.first?.id
            }
            normalizeVideoOptions()
        case let .failure(error):
            errorMessage = error.localizedDescription
        }
        guard modelCatalogState.finish(token) else { return }
        isLoadingModels = false
        modelsLoadTask = nil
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
