import ChatOSAPI
import ChatOSCore
import Combine
import Foundation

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
    @Published var inputImages: [ImageGenerationInputImage] = []
    @Published var videoInputImage: ImageGenerationInputImage?
    @Published var videoReferenceAudio: VideoGenerationInputAudio?
    @Published private(set) var models: [MediaGenerationModel] = []
    @Published private(set) var imageModels: [MediaGenerationModel] = []
    var textModels: [MediaGenerationModel] { models.filter(\.supportsChat) }
    @Published private(set) var videoModels: [MediaGenerationModel] = []
    @Published var history: [HistoryItem] = []
    @Published var videoHistory: [VideoHistoryItem] = []
    @Published private(set) var isLoadingModels = false
    @Published private(set) var isGenerating = false
    @Published private(set) var isGeneratingVideo = false
    @Published private(set) var isRecoveringVideoJob = false
    @Published private(set) var videoProgress: VideoGenerationProgress?
    @Published var errorMessage: String?
    @Published var historyErrorMessage: String?
    @Published var historyTrashItems: [String: MediaStudioHistoryTrashItem] = [:]
    @Published var isLoadingHistoryTrash = false
    @Published var isUpdatingHistoryTrash = false
    @Published var historyTrashFailedCount = 0
    @Published var isLoadingHistory = false
    @Published var isLoadingMoreHistory = false
    @Published var hasMoreHistory = false
    @Published var isLoadingVideoInputImage = false
    @Published var isLoadingVideoReferenceAudio = false
    @Published var isLoadingInputImages = false
    @Published var workflows: [MediaStudioWorkflow] = []
    @Published var selectedWorkflowID: UUID?
    @Published var workflowDraft: MediaStudioWorkflow?
    @Published var selectedWorkflowNodeID: UUID?
    @Published var isLoadingWorkflows = false
    @Published var isSavingWorkflow = false
    @Published var isRunningWorkflow = false
    @Published var workflowNodeStates: [UUID: WorkflowNodeState] = [:]
    @Published var workflowSavedAt: Date?

    private let service: any MediaGenerationServicing
    private let imageGenerationUseCase: MediaStudioImageGenerationUseCase
    private let videoJobService: MediaStudioVideoJobService
    let videoJobMaintenance: MediaStudioVideoJobMaintenance
    private let modelCatalogUseCase: MediaStudioModelCatalogUseCase
    let historyStore: MediaStudioHistoryStore
    let historyUseCase: MediaStudioHistoryUseCase
    let imageReferenceUseCase: MediaStudioImageReferenceUseCase
    private let imageReferenceImporter: any MediaStudioImageReferenceImporting
    let inputArtifacts: MediaStudioInputArtifactStore
    let workflowStore: MediaStudioWorkflowStore
    let workflowRunner: MediaStudioWorkflowRunner?
    let stories: StoryStudioViewModel
    private var hasLoaded = false
    var hasLoadedHistory = false
    private var videoGenerationTask: Task<Void, Never>?
    private var imageGenerationTask: Task<Void, Never>?
    var historyLoadTask: Task<Void, Never>?
    var historyTrashLoadTask: Task<Void, Never>?
    var hasLoadedHistoryTrash = false
    var historyCursor: MediaStudioHistoryCursor?
    var unreadableHistoryCount = 0
    var historyLoadState = MediaStudioHistoryLoadState()
    private var modelsLoadTask: Task<Void, Never>?
    private var modelCatalogState = MediaStudioModelCatalogState()
    private(set) var ownerID: String?
    private(set) var sessionID = UUID()
    private var imageGenerationState = MediaStudioImageGenerationState()
    private var videoGenerationState = MediaStudioVideoGenerationState()
    private var hasAttemptedVideoRecovery = false
    private var hasAttemptedVideoJobMaintenance = false
    private var videoJobMaintenanceTask: Task<Void, Never>?
    var videoInputSelectionID = UUID()
    var videoInputTask: Task<Void, Never>?
    var videoAudioSelectionID = UUID()
    var videoAudioTask: Task<Void, Never>?
    var inputImagesTask: Task<Void, Never>?
    var imageReferenceState = MediaStudioImageReferenceState()
    var workflowPersistenceTask: Task<Void, Never>?
    var workflowPersistenceGeneration: UInt64 = 0
    var workflowRunTask: Task<Void, Never>?
    var draftImageReferences: [MediaStudioWorkflowImageReference] = []
    var hasLoadedWorkflows = false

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

    func reloadModels() {
        guard ownerID != nil else { return }
        hasLoaded = true
        loadModels()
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

    func recoverVideoJobIfNeeded() {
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

    func dismissError() {
        errorMessage = nil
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
