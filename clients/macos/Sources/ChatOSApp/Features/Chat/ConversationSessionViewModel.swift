import ChatOSCore
import ChatOSConnector
import ChatOSMediaWorkerClient
import Foundation

@MainActor
final class ConversationSessionViewModel: ObservableObject {
    let sessionID: String

    @Published private(set) var turns: [ConversationTurn]
    @Published private(set) var hasOlder = false
    @Published private(set) var unavailableTurnCount = 0
    @Published private(set) var historySource: ConversationHistorySource = .initial
    @Published private(set) var pendingTurnCount: Int?
    @Published var isLoadingLocalPreview = false
    @Published private(set) var initialHistoryReadFailed = false
    var localPreviewTask: Task<Void, Never>?
    @Published private(set) var unreadNewerCount = 0
    @Published private(set) var isRefreshing = false
    @Published private(set) var isLoadingOlder = false
    let runtimeControls: ConversationRuntimeControls
    var isSending: Bool {
        get { composerState.isSending }
        set { composerState.isSending = newValue }
    }
    var availableModels: [ConversationModelOption] { runtimeControls.availableModels }
    var selectedModelID: String? { runtimeControls.selectedModelID }
    var isUpdatingRuntimeSettings: Bool { runtimeControls.isUpdatingRuntimeSettings }
    var runtimeSettingsLoadState: ConversationRuntimeSettingsLoadState { runtimeControls.runtimeSettingsLoadState }
    func setSelectedModelID(_ id: String) { runtimeControls.setSelectedModelID(id) }
    @Published private(set) var taskGraphAvailability: [String: Bool] = [:]
    @Published var historyError: String?
    var runtimeSettingsError: String? {
        get { runtimeControls.runtimeSettingsError }
        set { runtimeControls.runtimeSettingsError = newValue }
    }
    @Published var sendError: String?
    @Published var selectedTurnID: String?
    @Published var askUserPrompts: [AskUserPrompt] = []
    @Published var submittingAskUserPromptIDs: Set<String> = []
    @Published var askUserPromptErrors: [String: String] = [:]
    @Published private(set) var cancellingTaskIDs: Set<String> = []
    @Published private(set) var recoveringTaskIDs: Set<String> = []
    @Published var taskCancellationError: String?
    @Published var taskRecoveryError: String?
    @Published private(set) var focusRequest: ConversationFocusRequest?

    let composerState = ConversationComposerState()
    let timelineObservationState = ConversationTimelineObservationState()
    let liveTasks = ConversationLiveTasks()
    private(set) var timelineItems: [ConversationTimelineItem]
    private(set) var timelineItemsBuildCount = 0

    var draft: String {
        get { composerState.draft }
        set { composerState.draft = newValue }
    }

    var attachments: [ConversationAttachmentDraft] {
        get { composerState.attachments }
        set { composerState.attachments = newValue }
    }

    var attachmentError: String? {
        get { composerState.attachmentError }
        set { composerState.attachmentError = newValue }
    }

    var selectedCapability: ConversationExplicitCapabilitySelection? {
        get { composerState.selectedCapability }
        set { composerState.selectedCapability = newValue }
    }
    var pluginDesignSelection: PluginDesignSelection? {
        get { composerState.pluginDesignSelection }
        set { composerState.pluginDesignSelection = newValue }
    }

    let historyStore: any ConversationHistoryStoring
    let pastedImageMediaWorker: any MediaWorkerImageNormalizing
    let sendUseCase: ConversationSendUseCase?
    let viewportUseCase: ConversationViewportUseCase
    let turnProcessService: (any TurnProcessServicing)?
    let messageTaskGraphService: (any MessageTaskGraphServicing)?
    let messageTaskGraphUseCase: MessageTaskGraphUseCase?
    let historyUseCase: ConversationHistoryUseCase?
    let realtimeService: (any ConversationRealtimeStreaming)?
    let realtimeUseCase: ConversationRealtimeUseCase?
    let askUserPromptUseCase: ConversationAskUserPromptUseCase?
    private var olderCursor: String?
    // History survives session eviction. A recreated view model must issue
    // newer requests than the ones already accepted by the shared store.
    private static var historyRequestSequence: Int64 = 0
    func nextHistoryRequestGeneration() -> Int64 {
        Self.historyRequestSequence += 1
        return Self.historyRequestSequence
    }
    private var inFlightOlderCursor: String?
    var realtimeTask: Task<Void, Never>?
    var liveHistoryTask: Task<Void, Never>?
    var liveHistoryNeedsReconcile = false
    var liveHistoryTurnIDs: Set<String> = []
    private var presentedHistorySequence: UInt64 = 0
    private var bootstrapTask: Task<Void, Never>?
    var bootstrapState = ConversationBootstrapState()
    private var historyRetryTask: Task<Void, Never>?
    private var latestRefreshDebounceTask: Task<Void, Never>?
    private var latestRefreshTask: Task<Void, Never>?
    private var olderHistoryLoadTask: Task<Void, Never>?
    private var latestRefreshState = ConversationLatestRefreshState()
    var historyRetryState = ConversationHistoryRetryState()
    var viewportMutationTasks: [
        ConversationViewportMutationKind: Task<Void, Never>
    ] = [:]
    var viewportMutationState = ConversationViewportMutationState()
    private var taskGraphAvailabilityTasks: [String: Task<Void, Never>] = [:]
    private var taskGraphAvailabilityRevisions: [String: Int64] = [:]
    private(set) var missingTaskGraphTurnIDs: Set<String> = []
    var taskGraphAvailabilityState = ConversationTaskGraphAvailabilityState()
    var attachmentFileLoadTasks: [UUID: Task<Void, Never>] = [:]
    var pastedImageNormalizationTasks: [UUID: Task<Void, Never>] = [:]
    var attachmentImportState = ConversationAttachmentImportState()
    private var runtimeRecoveryTask: Task<Void, Never>?
    var runtimeRecoveryState = ConversationRuntimeRecoveryState()
    var sendTask: Task<Void, Never>?
    var sendRecoveryTask: Task<Void, Never>?
    var sendLifecycleState = ConversationSendLifecycleState()
    var activeSendSubmission: ConversationDraftSubmission?
    var activeSendOptimisticTurnID: String?
    var askUserPromptLifecycleState = ConversationAskUserPromptLifecycleState()
    var askUserPromptActivationTask: Task<Void, Never>?
    var askUserPromptRefreshTask: Task<[AskUserPrompt], Error>?
    var askUserPromptActionTasks: [String: Task<Void, Never>] = [:]
    var taskCancellationTasks: [String: Task<Void, Never>] = [:]
    var taskRecoveryTasks: [String: Task<Void, Never>] = [:]
    var focusAfterPromptRefreshTask: Task<Void, Never>?
    var focusRefreshState = ConversationFocusRefreshState()
    var activationState = ConversationSessionActivationState()
    private var isActive = false
    private(set) var isLocalAgentRuntimeReady: Bool

    var taskGraphAvailabilityCacheEntryCount: Int {
        Set(taskGraphAvailability.keys)
            .union(taskGraphAvailabilityTasks.keys)
            .union(taskGraphAvailabilityRevisions.keys)
            .count
    }

    init(
        sessionID: String,
        initialTurns: [ConversationTurn],
        historyStore: any ConversationHistoryStoring,
        localAgentRuntimeReady: Bool = true,
        remoteService: (any ConversationRemoteServicing)? = nil,
        realtimeService: (any ConversationRealtimeStreaming)? = nil,
        commandService: (any ConversationCommandServicing)? = nil,
        turnProcessService: (any TurnProcessServicing)? = nil,
        messageTaskGraphService: (any MessageTaskGraphServicing)? = nil,
        runtimeSettingsService: (any ConversationRuntimeSettingsServicing)? = nil,
        askUserPromptService: (any AskUserPromptServicing)? = nil,
        pastedImageMediaWorker: any MediaWorkerImageNormalizing = MediaWorkerProcessClient.shared
    ) {
        self.sessionID = sessionID
        self.turns = initialTurns
        self.timelineItems = ConversationTimelineItem.build(
            turns: initialTurns,
            promptsByTurnID: [:],
            unattachedPrompts: []
        )
        self.timelineItemsBuildCount = 1
        self.selectedTurnID = initialTurns.last?.id
        self.historyStore = historyStore
        self.pastedImageMediaWorker = pastedImageMediaWorker
        self.viewportUseCase = ConversationViewportUseCase(historyStore: historyStore)
        self.isLocalAgentRuntimeReady = localAgentRuntimeReady
        self.historyUseCase = remoteService.map {
            ConversationHistoryUseCase(
                remoteService: $0,
                historyStore: historyStore
            )
        }
        self.realtimeService = realtimeService
        self.realtimeUseCase = realtimeService.map {
            ConversationRealtimeUseCase(service: $0)
        }
        self.sendUseCase = commandService.map {
            ConversationSendUseCase(
                commandService: $0,
                historyStore: historyStore
            )
        }
        self.turnProcessService = turnProcessService
        self.messageTaskGraphService = messageTaskGraphService
        self.messageTaskGraphUseCase = messageTaskGraphService.map {
            MessageTaskGraphUseCase(graphService: $0)
        }
        self.runtimeControls = ConversationRuntimeControls(sessionID: sessionID, service: runtimeSettingsService)
        self.askUserPromptUseCase = askUserPromptService.map {
            ConversationAskUserPromptUseCase(service: $0)
        }

        let bootstrapToken = bootstrapState.begin()
        let shouldLoadRuntimeServices = localAgentRuntimeReady
        let settingsRequest = shouldLoadRuntimeServices ? runtimeControls.beginLoad() : nil
        let promptRequest = shouldLoadRuntimeServices ? beginAskUserPromptRefresh() : nil
        let historyStore = historyStore
        let sessionID = sessionID
        bootstrapTask = Task { [weak self] in
            async let settingsResult = awaitRuntimeSettingsLoadRequest(settingsRequest)
            async let promptResult = awaitAskUserPromptRefreshRequest(promptRequest)
            let (resolvedSettings, resolvedPrompts) = await (settingsResult, promptResult)

            if let self {
                if let settingsRequest, let resolvedSettings {
                    self.runtimeControls.finishLoad(
                        resolvedSettings,
                        token: settingsRequest.token,
                        presentErrors: false
                    )
                }
                if let promptRequest, let resolvedPrompts {
                    self.finishAskUserPromptRefresh(
                        resolvedPrompts,
                        token: promptRequest.token
                    )
                }
            }

            await historyStore.mergeCachedTurns(initialTurns, sessionID: sessionID)
            let snapshot = await historyStore.snapshot(sessionID: sessionID)
            guard let self else { return }
            self.applyHistorySnapshot(snapshot)
            let canFinish = self.bootstrapState.finish(bootstrapToken)
            self.bootstrapTask = nil
            if canFinish,
               self.isActive,
               self.isLocalAgentRuntimeReady,
               let activation = self.activationState.activeSession {
                self.refreshLatest()
                self.startRealtime(activation: activation)
            }
        }
    }

    deinit {
        localPreviewTask?.cancel()
        realtimeTask?.cancel()
        liveHistoryTask?.cancel()
        bootstrapTask?.cancel()
        historyRetryTask?.cancel()
        latestRefreshDebounceTask?.cancel()
        latestRefreshTask?.cancel()
        olderHistoryLoadTask?.cancel()
        taskGraphAvailabilityTasks.values.forEach { $0.cancel() }
        askUserPromptActivationTask?.cancel()
        askUserPromptRefreshTask?.cancel()
        askUserPromptActionTasks.values.forEach { $0.cancel() }
        taskCancellationTasks.values.forEach { $0.cancel() }
        taskRecoveryTasks.values.forEach { $0.cancel() }
        focusAfterPromptRefreshTask?.cancel()
        runtimeRecoveryTask?.cancel()
        viewportMutationTasks.values.forEach { $0.cancel() }
        sendTask?.cancel()
        sendRecoveryTask?.cancel()
        attachmentFileLoadTasks.values.forEach { $0.cancel() }
        pastedImageNormalizationTasks.values.forEach { $0.cancel() }
    }

    func refreshLatest() {
        historyRetryTask?.cancel()
        historyRetryTask = nil
        historyRetryState.reset()
        enqueueLatestRefresh(presentation: .visible, debounce: false)
    }

    func activate() {
        guard !isActive else { return }
        isActive = true
        let activation = activationState.activate()
        guard isLocalAgentRuntimeReady else { return }
        preloadTaskGraphAvailability(for: turns)
        refreshLatestSilently()
        scheduleRealtimePromptRefresh(activation: activation)
        startRealtime(activation: activation)
    }

    func deactivate() {
        guard isActive else { return }
        isActive = false
        activationState.deactivate()
        cancelLocalPreview()
        realtimeTask?.cancel()
        realtimeTask = nil
        cancelLiveHistoryRefresh()
        historyRetryTask?.cancel()
        historyRetryTask = nil
        historyRetryState.cancelScheduled()
        latestRefreshDebounceTask?.cancel()
        latestRefreshDebounceTask = nil
        latestRefreshState.cancelScheduledAndPending()
        isRefreshing = false
        olderHistoryLoadTask?.cancel()
        olderHistoryLoadTask = nil
        isLoadingOlder = false
        inFlightOlderCursor = nil
        askUserPromptActivationTask?.cancel()
        askUserPromptActivationTask = nil
        askUserPromptLifecycleState.invalidateRefresh()
        askUserPromptRefreshTask?.cancel()
        askUserPromptRefreshTask = nil
        cancelViewportMutations()
        cancelTaskGraphAvailabilityRequests()
    }

    func localAgentRuntimeDidBecomeReady() {
        isLocalAgentRuntimeReady = true
        bootstrapState.reset()
        realtimeTask?.cancel()
        realtimeTask = nil
        cancelLiveHistoryRefresh()
        historyRetryTask?.cancel()
        historyRetryTask = nil
        historyRetryState.reset()
        runtimeSettingsError = nil
        runtimeRecoveryTask?.cancel()
        let token = runtimeRecoveryState.begin()
        let settingsRequest = runtimeControls.beginLoad()
        let promptRequest = beginAskUserPromptRefresh()
        runtimeRecoveryTask = Task { [weak self] in
            async let settingsResult = awaitRuntimeSettingsLoadRequest(settingsRequest)
            async let promptResult = awaitAskUserPromptRefreshRequest(promptRequest)
            let (resolvedSettings, resolvedPrompts) = await (settingsResult, promptResult)

            guard let self else { return }
            if let settingsRequest, let resolvedSettings {
                self.runtimeControls.finishLoad(
                    resolvedSettings,
                    token: settingsRequest.token,
                    presentErrors: true
                )
            }
            if let promptRequest, let resolvedPrompts {
                self.finishAskUserPromptRefresh(
                    resolvedPrompts,
                    token: promptRequest.token
                )
            }
            guard !Task.isCancelled,
                  self.runtimeRecoveryState.accepts(token) else { return }
            guard self.runtimeSettingsError == nil,
                  self.isLocalAgentRuntimeReady else {
                self.finishRuntimeRecovery(token)
                return
            }
            self.preloadTaskGraphAvailability(for: self.turns)
            guard self.isActive,
                  let activation = self.activationState.activeSession else {
                self.finishRuntimeRecovery(token)
                return
            }
            self.refreshLatest()
            self.startRealtime(activation: activation)
            self.finishRuntimeRecovery(token)
        }
    }

    func localAgentRuntimeDidBecomeUnavailable() {
        isLocalAgentRuntimeReady = false
        cancelLocalPreview()
        bootstrapState.reset()
        runtimeRecoveryState.reset()
        runtimeRecoveryTask?.cancel()
        runtimeRecoveryTask = nil
        cancelActiveSendForRuntimeUnavailable()
        realtimeTask?.cancel()
        realtimeTask = nil
        cancelLiveHistoryRefresh()
        historyRetryTask?.cancel()
        historyRetryTask = nil
        historyRetryState.cancelScheduled()
        latestRefreshDebounceTask?.cancel()
        latestRefreshDebounceTask = nil
        latestRefreshState.cancelScheduledAndPending()
        olderHistoryLoadTask?.cancel()
        olderHistoryLoadTask = nil
        runtimeControls.stop()
        askUserPromptActivationTask?.cancel()
        askUserPromptActivationTask = nil
        askUserPromptLifecycleState.reset()
        askUserPromptRefreshTask?.cancel()
        askUserPromptRefreshTask = nil
        askUserPromptActionTasks.values.forEach { $0.cancel() }
        askUserPromptActionTasks.removeAll()
        cancelTaskGraphAvailabilityRequests()
        submittingAskUserPromptIDs = []
        askUserPromptErrors = [:]
        isRefreshing = false
        isLoadingOlder = false
        inFlightOlderCursor = nil
        historyError = nil
        runtimeSettingsError = nil
    }

    private func finishRuntimeRecovery(_ token: ConversationRuntimeRecoveryToken) {
        guard runtimeRecoveryState.finish(token) else { return }
        runtimeRecoveryTask = nil
    }

    func refreshLatestSilently() {
        enqueueLatestRefresh(presentation: .silent, debounce: true)
    }

    private func enqueueLatestRefresh(
        presentation: ConversationHistoryRefreshPresentation,
        debounce: Bool
    ) {
        guard isActive,
              isLocalAgentRuntimeReady,
              let activation = activationState.activeSession,
              let historyUseCase else { return }

        if debounce {
            let scheduledPresentation = latestRefreshState.scheduleDebounced(presentation)
            latestRefreshDebounceTask?.cancel()
            latestRefreshDebounceTask = Task { [weak self] in
                do {
                    try await Task.sleep(for: ConversationLatestRefreshState.debounceDelay)
                } catch {
                    return
                }
                guard !Task.isCancelled,
                      let self,
                      self.activationState.accepts(activation),
                      self.isLocalAgentRuntimeReady else { return }
                self.latestRefreshDebounceTask = nil
                self.latestRefreshState.consumeDebounced()
                self.performLatestRefresh(
                    using: historyUseCase,
                    presentation: scheduledPresentation,
                    activation: activation
                )
            }
            return
        }

        latestRefreshDebounceTask?.cancel()
        latestRefreshDebounceTask = nil
        latestRefreshState.consumeDebounced()
        performLatestRefresh(
            using: historyUseCase,
            presentation: presentation,
            activation: activation
        )
    }

    private func performLatestRefresh(
        using historyUseCase: ConversationHistoryUseCase,
        presentation: ConversationHistoryRefreshPresentation,
        activation: ConversationSessionActivation
    ) {
        guard activationState.accepts(activation),
              latestRefreshState.beginOrQueue(presentation) else { return }

        let generation = nextHistoryRequestGeneration()
        if presentation == .visible {
            isRefreshing = true
            historyError = nil
        }

        let sessionID = sessionID
        latestRefreshTask = Task { [weak self] in
            var resolvedSnapshot: ConversationHistorySnapshot?
            var resolvedError: Error?
            do {
                resolvedSnapshot = try await historyUseCase.loadLatest(
                    sessionID: sessionID,
                    requestGeneration: generation
                )
            } catch {
                resolvedError = error
            }
            guard let self else { return }
            if let snapshot = resolvedSnapshot {
                if self.activationState.accepts(activation), self.isLocalAgentRuntimeReady {
                    self.applyHistorySnapshot(snapshot)
                    if self.initialHistoryReadFailed { self.initialHistoryReadFailed = false }
                    if self.historyError != nil {
                        self.historyError = nil
                    }
                    self.historyRetryState.reset()
                    self.historyRetryTask?.cancel()
                    self.historyRetryTask = nil
                }
            } else if let resolvedError {
                if self.activationState.accepts(activation), self.isLocalAgentRuntimeReady {
                    if self.historySource == .initial { self.initialHistoryReadFailed = true }
                    if self.historyError != resolvedError.localizedDescription {
                        self.historyError = resolvedError.localizedDescription
                    }
                    self.scheduleHistoryRetry()
                }
            }
            if presentation == .visible,
               self.activationState.accepts(activation) {
                self.isRefreshing = false
            }
            let pending = self.latestRefreshState.complete()
            self.latestRefreshTask = nil
            if let pending {
                self.enqueueLatestRefresh(presentation: pending, debounce: true)
            }
        }
    }

    private func scheduleHistoryRetry() {
        guard isActive,
              isLocalAgentRuntimeReady,
              historyRetryTask == nil,
              let activation = activationState.activeSession,
              let schedule = historyRetryState.schedule(
                activation: activation
              ) else { return }
        historyRetryTask = Task { [weak self] in
            do {
                try await Task.sleep(for: schedule.delay)
            } catch {
                return
            }
            guard !Task.isCancelled,
                  let self,
                  self.isLocalAgentRuntimeReady,
                  self.historyRetryState.accepts(
                    schedule.token,
                    activation: self.activationState.activeSession
                  ),
                  self.historyRetryState.finish(schedule.token) else { return }
            self.historyRetryTask = nil
            self.enqueueLatestRefresh(presentation: .silent, debounce: false)
        }
    }

    func loadOlder() {
        guard isActive,
              isLocalAgentRuntimeReady,
              let activation = activationState.activeSession,
              let historyUseCase,
              let cursor = olderCursor,
              hasOlder,
              !isLoadingOlder,
              inFlightOlderCursor != cursor else { return }

        let generation = nextHistoryRequestGeneration()
        inFlightOlderCursor = cursor
        isLoadingOlder = true
        historyError = nil
        timelineObservationState.invalidate()

        let sessionID = sessionID
        olderHistoryLoadTask = Task { [weak self] in
            let result: Result<ConversationHistorySnapshot, Error>
            do {
                result = .success(
                    try await historyUseCase.loadOlder(
                        sessionID: sessionID,
                        before: cursor,
                        requestGeneration: generation
                    )
                )
            } catch {
                result = .failure(error)
            }

            guard let self else { return }
            switch result {
            case let .success(snapshot):
                guard !Task.isCancelled,
                      self.activationState.accepts(activation),
                      self.isLocalAgentRuntimeReady,
                      self.inFlightOlderCursor == cursor else { return }
                self.applyHistorySnapshot(snapshot)
            case let .failure(error):
                guard !Task.isCancelled,
                      self.activationState.accepts(activation),
                      self.isLocalAgentRuntimeReady,
                      self.inFlightOlderCursor == cursor else { return }
                self.historyError = error.localizedDescription
            }
            guard self.activationState.accepts(activation),
                  self.inFlightOlderCursor == cursor else { return }
            self.inFlightOlderCursor = nil
            self.isLoadingOlder = false
            self.olderHistoryLoadTask = nil
            self.timelineObservationState.invalidate()
        }
    }

    func hasTaskGraph(for turn: ConversationTurn) -> Bool {
        taskGraphAvailability[turn.id] == true
    }

    private func setGraphVisibility(_ visible: Bool, turnID: String) {
        guard (taskGraphAvailability[turnID] == true) != visible else { return }
        taskGraphAvailability[turnID] = visible ? true : nil
        timelineObservationState.invalidate()
    }

    private func applyGraphAvailability(_ available: Bool, for turn: ConversationTurn) {
        guard taskGraphAvailabilityRevisions[turn.id] != turn.revision
                || taskGraphAvailabilityTasks[turn.id] != nil
                || hasTaskGraph(for: turn) != available else { return }
        taskGraphAvailabilityRevisions[turn.id] = turn.revision
        taskGraphAvailabilityState.invalidate(turnID: turn.id)
        taskGraphAvailabilityTasks.removeValue(forKey: turn.id)?.cancel()
        setGraphVisibility(available, turnID: turn.id)
    }

    func resolveTaskGraphAvailability(for turn: ConversationTurn) {
        guard turn.isTaskGraphAvailable, turn.messageTaskLookup != nil, let messageTaskGraphUseCase else {
            applyGraphAvailability(false, for: turn)
            return
        }
        guard isLocalAgentRuntimeReady else {
            taskGraphAvailabilityState.invalidate(turnID: turn.id)
            taskGraphAvailabilityTasks[turn.id]?.cancel()
            taskGraphAvailabilityTasks[turn.id] = nil
            taskGraphAvailabilityRevisions[turn.id] = nil
            return
        }
        // A task can be created without a change to the conversation version.
        if let available = turn.hasStoredTaskGraph {
            applyGraphAvailability(available, for: turn)
            return
        }
        guard taskGraphAvailabilityRevisions[turn.id] != turn.revision else { return }

        taskGraphAvailabilityRevisions[turn.id] = turn.revision
        let token = taskGraphAvailabilityState.begin(
            turnID: turn.id,
            revision: turn.revision
        )
        taskGraphAvailabilityTasks[turn.id]?.cancel()
        setGraphVisibility(false, turnID: turn.id)
        taskGraphAvailabilityTasks[turn.id] = Task { [weak self] in
            do {
                let graph = try await messageTaskGraphUseCase.loadGraph(
                    messageID: turn.userMessage.id,
                    lookup: turn.resolvedMessageTaskLookup,
                    preservingStable: nil
                )
                guard !Task.isCancelled,
                      let self,
                      self.isLocalAgentRuntimeReady,
                      self.taskGraphAvailabilityState.accepts(token) else {
                    return
                }
                self.setGraphVisibility(!graph.nodes.isEmpty, turnID: turn.id)
            } catch {
                guard !Task.isCancelled,
                      let self,
                      self.isLocalAgentRuntimeReady,
                      self.taskGraphAvailabilityState.accepts(token) else {
                    return
                }
                self.setGraphVisibility(false, turnID: turn.id)
            }
            guard let self,
                  self.taskGraphAvailabilityState.finish(token) else { return }
            self.taskGraphAvailabilityTasks[turn.id] = nil
        }
    }

    private func cancelTaskGraphAvailabilityRequests() {
        liveTasks.stop(in: self)
        let activeTurnIDs = Set(taskGraphAvailabilityTasks.keys)
        taskGraphAvailabilityTasks.values.forEach { $0.cancel() }
        taskGraphAvailabilityTasks.removeAll()
        taskGraphAvailabilityState.reset()
        for turnID in activeTurnIDs {
            taskGraphAvailabilityRevisions[turnID] = nil
        }
    }

    func refreshSnapshot() async {
        let snapshot = await historyStore.snapshot(sessionID: sessionID)
        applyHistorySnapshot(snapshot)
    }

    func applyHistorySnapshot(_ snapshot: ConversationHistorySnapshot) {
        guard snapshot.presentationSequence >= presentedHistorySequence else { return }
        presentedHistorySequence = snapshot.presentationSequence
        var timelineChanged = false
        if turns != snapshot.turns {
            turns = snapshot.turns
            rebuildTimelineItems()
            timelineChanged = true
        }
        preloadTaskGraphAvailability(for: snapshot.turns)
        olderCursor = snapshot.olderCursor
        if historySource != snapshot.source {
            historySource = snapshot.source
            timelineChanged = true
        }
        if pendingTurnCount != snapshot.pendingTurnCount { pendingTurnCount = snapshot.pendingTurnCount }
        if unavailableTurnCount != snapshot.unavailableTurnCount {
            unavailableTurnCount = snapshot.unavailableTurnCount
            timelineChanged = true
        }
        if hasOlder != snapshot.hasOlder {
            hasOlder = snapshot.hasOlder
            timelineChanged = true
        }
        if unreadNewerCount != snapshot.unreadNewerCount {
            unreadNewerCount = snapshot.unreadNewerCount
            timelineChanged = true
        }
        if timelineChanged {
            timelineObservationState.invalidate()
        }
    }

    func replaceAskUserPrompts(_ prompts: [AskUserPrompt]) {
        guard askUserPrompts != prompts else { return }
        askUserPrompts = prompts
        rebuildTimelineItems()
        timelineObservationState.invalidate()
    }

    func rebuildTimelineItems() {
        let promptsByTurnID = Dictionary(uniqueKeysWithValues: turns.map {
            ($0.id, prompts(for: $0.id))
        })
        timelineItems = ConversationTimelineItem.build(
            turns: turns,
            promptsByTurnID: promptsByTurnID,
            unattachedPrompts: unattachedPendingPrompts,
            liveTasks: liveTasks.cards
        )
        timelineItemsBuildCount += 1
    }

    private func preloadTaskGraphAvailability(for turns: [ConversationTurn]) {
        if isActive && isLocalAgentRuntimeReady { liveTasks.sync(turns, in: self) }
        let currentTurnIDs = Set(turns.map(\.id))
        let cachedTurnIDs = Set(taskGraphAvailability.keys)
            .union(taskGraphAvailabilityTasks.keys)
            .union(taskGraphAvailabilityRevisions.keys)
        let staleTurnIDs = cachedTurnIDs.subtracting(currentTurnIDs)
        for turnID in staleTurnIDs {
            let hadVisibleGraph = taskGraphAvailability[turnID] != nil
            taskGraphAvailabilityTasks[turnID]?.cancel()
            taskGraphAvailabilityTasks[turnID] = nil
            taskGraphAvailabilityState.invalidate(turnID: turnID)
            taskGraphAvailabilityRevisions[turnID] = nil
            taskGraphAvailability[turnID] = nil
            if hadVisibleGraph {
                timelineObservationState.invalidate()
            }
        }
        // Index negative observations once per snapshot. Task events can be
        // frequent even when the conversation version never changes.
        missingTaskGraphTurnIDs.removeAll(keepingCapacity: true)
        for turn in turns {
            if turn.isTaskGraphAvailable, turn.messageTaskLookup != nil, turn.hasStoredTaskGraph == false {
                missingTaskGraphTurnIDs.insert(turn.id)
            }
            resolveTaskGraphAvailability(for: turn)
        }
    }

    func setTaskCancelling(_ id: String, _ active: Bool) {
        if active { cancellingTaskIDs.insert(id) } else { cancellingTaskIDs.remove(id) }
    }

    func setTaskRecovering(_ id: String, _ active: Bool) {
        if active { recoveringTaskIDs.insert(id) } else { recoveringTaskIDs.remove(id) }
    }

    func focus(
        turnID: String?,
        promptID: String?,
        taskID: String?,
        runID: String?
    ) {
        selectedTurnID = turnID
        focusRequest = ConversationFocusRequest(
            turnID: turnID,
            promptID: promptID,
            taskID: taskID,
            runID: runID
        )
        timelineObservationState.invalidate()
    }

    func consumeFocusRequest(id: UUID) {
        guard focusRequest?.id == id else { return }
        focusRequest = nil
        timelineObservationState.invalidate()
    }
}
