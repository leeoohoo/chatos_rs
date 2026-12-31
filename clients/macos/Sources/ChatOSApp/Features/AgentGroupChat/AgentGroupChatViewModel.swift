import ChatOSConnector
import ChatOSCore
import Combine
import Foundation

@MainActor
final class AgentGroupChatViewModel: ObservableObject, AgentChatHistoryHost {
    struct MemberPresentation: Identifiable {
        var id: String { member.agentID }
        let member: ProjectAgentRoomMember
        let profile: LocalAgentProfile?
    }

    struct InterruptedRunPresentation: Identifiable, Equatable {
        var id: String { delivery.id }
        let run: LocalAgentGroupChatRun
        let delivery: ProjectAgentDelivery
        let agentName: String

        var statusText: String {
            switch run.checkpoint.status {
            case .ready, .running: "运行被中断"
            case .paused: "已暂停"
            case .needsReview: "需要检查副作用"
            case .limitReached: "达到运行限制"
            case .superseded: "已由新消息接替"
            case .completed: "已完成"
            case .failed: "失败"
            }
        }
    }

    @Published var availableProjects: [LocalProjectRecord] = []
    @Published var selectedProjectIDs: Set<String> = [] {
        didSet { composerState.projects = selectedProjectIDs }
    }
    var projectSelectionKey: String { "agent-group-selection.\(ownerUserID).\(projectID)" }
    let projectID: String
    let scope: AgentTeamScope
    let ownerUserID: String

    @Published var room: ProjectAgentRoom?
    @Published var agents: [LocalAgentProfile] = [] {
        didSet {
            guard oldValue != agents else { return }
            profilesByID = Dictionary(uniqueKeysWithValues: agents.map { ($0.id, $0) })
        }
    }
    @Published var members: [ProjectAgentRoomMember] = []
    @Published var messages: [ProjectAgentMessage] = []
    @Published var availableModels: [LocalAgentBuilderModelOption] = []
    @Published var interruptedRuns: [InterruptedRunPresentation] = []
    @Published var pendingProposals: [LocalAgentCreationProposal] = []
    @Published var pendingRemovalProposals: [LocalAgentRemovalProposal] = []
    @Published var pendingTeamProposals: [LocalAgentTeamCreationProposal] = []
    @Published var pendingMembershipProposals: [LocalAgentMembershipProposal] = []
    @Published var teams: [ProjectAgentRoom] = []
    @Published var teamTodos: [LocalAgentTodo] = []
    @Published var todoWakeupStates: [String: LocalAgentTodoWakeupState] = [:]
    @Published var teamAssets: [LocalAgentTeamAsset] = []
    @Published var pendingTeamAssetReviews: [LocalAgentTeamAssetReview] = []
    @Published var projectDashboard: LocalAgentProjectDashboard?
    @Published var teamAssetRevisions: [String: [LocalAgentTeamAssetRevision]] = [:]
    @Published var loadingTeamAssetRevisionIDs: Set<String> = []
    @Published var recentRuns: [LocalAgentGroupChatRun] = []
    @Published var recentRunDeliveries: [UUID: ProjectAgentDelivery] = [:]
    @Published var recentRunHistorySummaries: [LocalAgentRunHistorySummary] = []
    @Published var todoRunPresentationsByTodoID: [String: TeamTodoRunPresentation] = [:]
    @Published private(set) var isLoadingRunHistory = false
    private(set) var composerState = AgentChatComposerState()
    let historyThumbnails = AgentHistoryThumbnailCache()
    @Published var attachmentThumbnailsByID: [String: AgentMessageAttachmentThumbnail] = [:] {
        didSet { historyThumbnails.reserveSpace(for: attachmentThumbnailsByID) }
    }
    @Published var isLoading = false
    @Published var isLoadingModels = false
    @Published var isLoadingHistory = false
    @Published var historyEdges = AgentChatHistory.Edges()
    var historyRevision = 0
    var historyThumbnailTask: Task<Void, Never>?
    var readingHistory = false
    var historySource: AgentChatHistory.Source? {
        room.map { .init(owner: ownerUserID, room: $0.id, direct: false) }
    }
    @Published var isSending = false
    @Published private(set) var activity = AgentRoomActivity()
    var isRunningAgents: Bool { activity.executing > 0 || activity.queued > 0 }
    private var activityRevision = 0
    @Published var isStoppingTeam = false
    @Published var interruptingReplies: Set<String> = []
    @Published var runActionDeliveryIDs: Set<String> = []
    @Published var proposalActionIDs: Set<String> = []
    @Published var removalProposalActionIDs: Set<String> = []
    @Published var teamProposalActionIDs: Set<String> = []
    @Published var membershipProposalActionIDs: Set<String> = []
    @Published var errorMessage: String?
    @Published private(set) var schedulerIssues: [AgentSchedulerIssue] = []
    private var issueReducer = AgentSchedulerIssueReducer()

    func dismissSchedulerIssue(_ issue: AgentSchedulerIssue) {
        issueReducer.dismiss(issue)
        schedulerIssues.removeAll { $0 == issue }
    }
    @Published var scrollToLatestRequest = 0

    let service: NativeAgentGroupChatService
    let scheduler: LocalAgentGroupChatScheduler
    let builderService: LocalAgentBuilderService
    let projectsService: NativeLocalProjectsService
    var openedStore: PostgresAgentGroupChatStore?
    var communicationSchedulerTask: Task<Void, Never>?
    var communicationSchedulerNeedsAnotherPass = false
    private var profileSnapshot: AgentProfileSnapshot?
    var changeObservationTask: Task<Void, Never>?
    var supplementaryLoadTask: Task<Void, Never>?
    var runRefreshTasks: [UUID: Task<Void, Never>] = [:]
    var modelLoadTask: Task<LocalAgentBuilderResources, Error>?
    private let snapshotLoader = AgentChatSnapshotLoader()
    var hasLoadedRunHistory = false

    var draftMessage: String {
        get { composerState.draftMessage }
        set { composerState.draftMessage = newValue }
    }

    var attachments: [ConversationAttachmentDraft] {
        get { composerState.attachments }
        set { composerState.attachments = newValue }
    }

    var attachmentError: String? {
        get { composerState.attachmentError }
        set { composerState.attachmentError = newValue }
    }

    var selectedMentionAgentIDs: Set<String> {
        get { composerState.selectedMentionAgentIDs }
        set { composerState.selectedMentionAgentIDs = newValue }
    }

    init(
        projectID: String,
        ownerUserID: String,
        service: NativeAgentGroupChatService,
        scheduler: LocalAgentGroupChatScheduler,
        builderService: LocalAgentBuilderService,
        projectsService: NativeLocalProjectsService
    ) {
        self.projectID = projectID
        scope = .init(projectID: projectID)
        self.ownerUserID = ownerUserID
        self.service = service
        self.scheduler = scheduler
        self.builderService = builderService
        self.projectsService = projectsService
        selectedProjectIDs = Set(UserDefaults.standard.stringArray(forKey: projectSelectionKey) ?? [])
    }

    deinit {
        historyThumbnailTask?.cancel()
        communicationSchedulerTask?.cancel()
        changeObservationTask?.cancel()
        supplementaryLoadTask?.cancel()
        for task in runRefreshTasks.values { task.cancel() }
    }

    private(set) var profilesByID: [String: LocalAgentProfile] = [:]

    var activeMembers: [MemberPresentation] {
        let profiles = profilesByID
        return members.map { MemberPresentation(member: $0, profile: profiles[$0.agentID]) }
    }

    var teamsByID: [String: ProjectAgentRoom] {
        Dictionary(uniqueKeysWithValues: teams.map { ($0.id, $0) })
    }

    var presentedErrorMessage: String? {
        errorMessage
    }

    func dismissPresentedError() {
        errorMessage = nil
    }

    func refreshActivity(roomID: String) async {
        activityRevision &+= 1
        let revision = activityRevision
        do {
            let snapshot = try await scheduler.roomActivity(ownerUserID: ownerUserID, roomID: roomID)
            guard !Task.isCancelled, revision == activityRevision, room?.id == roomID else { return }
            if activity != snapshot { activity = snapshot }
        } catch {
            if !Task.isCancelled, revision == activityRevision, room?.id == roomID { errorMessage = error.localizedDescription }
        }
    }

    func clearStoppedIssue() {
        schedulerIssues.removeAll { $0.outcome == .suspended }
    }

    func applySchedulerResults(
        _ receipts: [LocalAgentGroupChatScheduler.DeliveryAttemptReceipt],
        roomIDByDeliveryID: [String: String],
        roomID: String
    ) {
        guard room?.id == roomID else { return }
        let updated = issueReducer.reconcile(
            current: schedulerIssues,
            receipts: receipts,
            roomIDByDeliveryID: roomIDByDeliveryID,
            roomID: roomID
        )
        if updated != schedulerIssues { schedulerIssues = updated }
    }

    func displayName(senderID: String, kind: ProjectAgentMessageSenderKind) -> String {
        switch kind {
        case .human: "你"
        case .system: "系统"
        case .agent: profilesByID[senderID]?.draft.name ?? senderID
        }
    }

    func deactivate() {
        cancelHistoryThumbnails()
        changeObservationTask?.cancel()
        changeObservationTask = nil
        supplementaryLoadTask?.cancel()
        supplementaryLoadTask = nil
        snapshotLoader.cancel()
        cancelScheduledRunRefreshes()
    }

    func load() async {
        guard !Task.isCancelled else { return }
        if room == nil, !isLoading { isLoading = true }
        await snapshotLoader.load { await self.loadSnapshot() }
        if isLoading, !snapshotLoader.isLoading { isLoading = false }
    }

    private func loadSnapshot() async {
        do {
            let store = try await resolveStore()
            try Task.checkCancellation()
            let teams: [ProjectAgentRoom]
            let room: ProjectAgentRoom?
            let members: [ProjectAgentRoomMember]
            switch scope {
            case .group(let roomID):
                (room, members) = try await store.groupChatMembers(
                    ownerUserID: ownerUserID, roomID: roomID
                )
                teams = []
            case .project(let projectID):
                (teams, room, members) = try await store.activeProjectTeams(ownerUserID: ownerUserID, projectID: projectID)
            }
            try Task.checkCancellation()
            if let room {
                profileSnapshot = try await store.profileSnapshot(
                    ownerUserID: ownerUserID, roomID: room.id, previous: profileSnapshot
                )
            } else {
                profileSnapshot = nil
            }
            try Task.checkCancellation()
            let agents = profileSnapshot?.profiles ?? []
            let isSameRoom = self.room?.id == room?.id
            let messagePage: ProjectAgentMessagePage?
            if let room {
                let source = AgentChatHistory.Source(owner: ownerUserID, room: room.id, direct: false)
                messagePage = try await source.recent(
                    store: store, through: isSameRoom ? messages.last : nil, detached: isSameRoom && hasNewerMessages
                )
            } else {
                messagePage = nil
            }
            try Task.checkCancellation()
            publishIfChanged(agents, at: \.agents)
            if !isSameRoom {
                resetHistoryNavigation()
                schedulerIssues.removeAll()
                issueReducer = AgentSchedulerIssueReducer()
                if let room {
                    let draft = await AgentChatComposerState.open(
                        root: service.composerDraftsURL, owner: ownerUserID, room: room.id,
                        projects: selectedProjectIDs, store: store
                    )
                    try Task.checkCancellation()
                    composerState = draft
                    if selectedProjectIDs != composerState.projects { selectedProjectIDs = composerState.projects }
                } else {
                    composerState = AgentChatComposerState()
                }
                hasLoadedRunHistory = false
                publishIfChanged([], at: \.recentRunHistorySummaries)
            }
            publishIfChanged(room, at: \.room)
            publishIfChanged(members, at: \.members)
            composerState.updateRoster(mentionRoster)
            applyRecent(messagePage, replacing: !isSameRoom)
            if room == nil {
                publishIfChanged([:], at: \.attachmentThumbnailsByID)
                if activity.hasActivity { activity = .init() }
            }
            publishIfChanged(teams, at: \.teams)
            // Preserve removed recipients until explicitly dismissed. An empty
            // recipient list would otherwise turn a targeted draft into a broadcast.
            if let room { await refreshActivity(roomID: room.id) }
            try Task.checkCancellation()
            try await reconcilePersistedSchedulerIssue(store: store, roomID: room?.id)
            guard !Task.isCancelled, !snapshotLoader.reloadRequested else { return }
            // Background room updates must not dismiss an action error. The alert owner clears
            // it explicitly after the Human acknowledges it, while successful user actions can
            // still clear their own stale error state.
            startSupplementaryLoad(
                store: store,
                room: room,
                agents: agents,
                messages: self.messages,
                mergeAttachments: isSameRoom
            )
        } catch {
            if !Task.isCancelled { errorMessage = error.localizedDescription }
        }
    }

    private func reconcilePersistedSchedulerIssue(
        store: PostgresAgentGroupChatStore,
        roomID: String?
    ) async throws {
        let issues = schedulerIssues
        guard !issues.isEmpty else { return }
        let result = try await AgentSchedulerIssueReducer.refreshed(issues, store: store, owner: ownerUserID, room: roomID)
        try Task.checkCancellation()
        if schedulerIssues == issues, issues != result { schedulerIssues = result }
    }

    func retryModel(_ issue: AgentSchedulerIssue) async {
        guard let id = issue.modelFailureID, schedulerIssues.contains(issue), !isStoppingTeam,
              let roomID = room?.id, runActionDeliveryIDs.insert(issue.deliveryID).inserted else { return }
        defer { runActionDeliveryIDs.remove(issue.deliveryID) }
        do {
            let receipt = try await scheduler.retryInterruptedDelivery(
                ownerUserID: ownerUserID, projectID: projectID,
                deliveryID: issue.deliveryID, expectedModelFailureID: id
            )
            applySchedulerResults([receipt], roomIDByDeliveryID: [receipt.deliveryID: roomID], roomID: roomID)
            if receipt.outcome == .completed { startScheduler() }
        } catch { errorMessage = error.localizedDescription }
        await load()
    }

    private func startSupplementaryLoad(
        store: PostgresAgentGroupChatStore,
        room: ProjectAgentRoom?,
        agents: [LocalAgentProfile],
        messages: [ProjectAgentMessage],
        mergeAttachments: Bool
    ) {
        supplementaryLoadTask?.cancel()
        guard let room else {
            publishIfChanged([], at: \.interruptedRuns)
            publishIfChanged([], at: \.pendingProposals)
            publishIfChanged([], at: \.pendingRemovalProposals)
            publishIfChanged([], at: \.pendingTeamProposals)
            publishIfChanged([], at: \.pendingMembershipProposals)
            publishIfChanged([], at: \.teamTodos)
            publishIfChanged([:], at: \.todoWakeupStates)
            publishIfChanged([], at: \.teamAssets)
            publishIfChanged([], at: \.pendingTeamAssetReviews)
            publishIfChanged(nil, at: \.projectDashboard)
            publishIfChanged([], at: \.recentRuns)
            publishIfChanged([:], at: \.recentRunDeliveries)
            publishIfChanged([], at: \.recentRunHistorySummaries)
            publishIfChanged([:], at: \.todoRunPresentationsByTodoID)
            return
        }

        let cached = mergeAttachments ? attachmentThumbnailsByID : [:]
        let source = AgentChatHistory.Source(owner: ownerUserID, room: room.id, direct: false)
        let ownerUserID = ownerUserID
        let projectID = projectID

        supplementaryLoadTask = Task { [weak self] in
            guard !Task.isCancelled else { return }
            do {
                async let loadedAttachmentThumbnails = source.thumbnails(
                    store: store, messages: messages, cached: cached
                )
                if room.isGroupChat {
                    let thumbnails = try await loadedAttachmentThumbnails
                    guard !Task.isCancelled, let self, self.room?.id == room.id else { return }
                    if self.messages == messages { self.publishIfChanged(thumbnails, at: \.attachmentThumbnailsByID) }
                    self.supplementaryLoadTask = nil
                    return
                }
                let pendingProposals = try await store.listAgentProposals(
                    ownerUserID: ownerUserID,
                    roomID: room.id,
                    status: .pending
                )
                try Task.checkCancellation()
                let pendingRemovalProposals = try await store.listAgentRemovalProposals(
                    ownerUserID: ownerUserID,
                    roomID: room.id,
                    status: .pending
                )
                try Task.checkCancellation()
                let pendingTeamProposals = try await store.listTeamProposals(
                    ownerUserID: ownerUserID,
                    sourceRoomID: room.id,
                    status: .pending
                )
                try Task.checkCancellation()
                let pendingMembershipProposals = try await store.listMembershipProposals(
                    ownerUserID: ownerUserID,
                    sourceRoomID: room.id,
                    status: .pending
                )
                try Task.checkCancellation()
                let teamTodos = try await store.listTeamTodos(
                    ownerUserID: ownerUserID,
                    teamRoomID: room.id,
                    includeTerminal: true
                )
                try Task.checkCancellation()
                let wakeupStates = try await store.todoWakeupStates(ownerUserID: ownerUserID, teamRoomID: room.id)
                try Task.checkCancellation()
                let teamAssets = try await store.listTeamAssets(
                    ownerUserID: ownerUserID,
                    teamRoomID: room.id,
                    includeArchived: false
                )
                try Task.checkCancellation()
                let pendingTeamAssetReviews = try await store.listTeamAssetReviews(
                    ownerUserID: ownerUserID,
                    teamRoomID: room.id,
                    reviewerAgentID: nil,
                    status: .pending,
                    limit: 500
                )
                try Task.checkCancellation()
                let projectDashboard = try await store.projectDashboard(
                    ownerUserID: ownerUserID,
                    teamRoomID: room.id
                )
                try Task.checkCancellation()
                let runningRuns = try await store.listRunsWithRunningDeliveries(
                    ownerUserID: ownerUserID,
                    projectID: projectID,
                    limit: 100
                )
                try Task.checkCancellation()
                let runningDeliveries = try await store.deliveries(
                    ownerUserID: ownerUserID,
                    deliveryIDs: runningRuns.map(\.context.deliveryID)
                )
                try Task.checkCancellation()
                let profileNames = Dictionary(uniqueKeysWithValues: agents.map { ($0.id, $0.draft.name) })
                var interruptedRuns: [InterruptedRunPresentation] = []
                for run in runningRuns where run.checkpoint.status != .completed {
                    guard let delivery = runningDeliveries[run.context.deliveryID],
                          delivery.status == .running else { continue }
                    interruptedRuns.append(.init(
                        run: run,
                        delivery: delivery,
                        agentName: profileNames[run.context.agentID] ?? run.context.agentID
                    ))
                }
                let todoRunSummaries = try await store.listLatestTodoRunSummaries(
                    ownerUserID: ownerUserID,
                    roomID: room.id,
                    limit: 500
                )
                try Task.checkCancellation()
                let todoRunPresentationsByTodoID =
                    TeamTodoRunPresentation.presentationsByTodoID(summaries: todoRunSummaries)
                let visibleUnfinishedRuns = runningRuns.filter { $0.context.roomID == room.id }
                let visibleUnfinishedDeliveries: [UUID: ProjectAgentDelivery] = Dictionary(
                    uniqueKeysWithValues: visibleUnfinishedRuns.compactMap {
                        guard let delivery = runningDeliveries[$0.context.deliveryID] else {
                            return nil
                        }
                        return ($0.id, delivery)
                    }
                )
                let nextAttachmentThumbnails = try await loadedAttachmentThumbnails
                guard !Task.isCancelled,
                      let self,
                      self.room?.id == room.id else { return }
                if self.messages == messages {
                    self.publishIfChanged(nextAttachmentThumbnails, at: \.attachmentThumbnailsByID)
                }
                self.publishIfChanged(interruptedRuns, at: \.interruptedRuns)
                self.publishIfChanged(pendingProposals, at: \.pendingProposals)
                self.publishIfChanged(pendingRemovalProposals, at: \.pendingRemovalProposals)
                self.publishIfChanged(pendingTeamProposals, at: \.pendingTeamProposals)
                self.publishIfChanged(pendingMembershipProposals, at: \.pendingMembershipProposals)
                self.publishIfChanged(teamTodos, at: \.teamTodos)
                self.publishIfChanged(wakeupStates, at: \.todoWakeupStates)
                self.publishIfChanged(teamAssets, at: \.teamAssets)
                self.publishIfChanged(
                    pendingTeamAssetReviews,
                    at: \.pendingTeamAssetReviews
                )
                self.publishIfChanged(projectDashboard, at: \.projectDashboard)
                let activeAssetIDs = Set(teamAssets.map(\.id))
                self.publishIfChanged(
                    self.teamAssetRevisions.filter { activeAssetIDs.contains($0.key) },
                    at: \.teamAssetRevisions
                )
                self.publishIfChanged(
                    self.loadingTeamAssetRevisionIDs.intersection(activeAssetIDs),
                    at: \.loadingTeamAssetRevisionIDs
                )
                if self.hasLoadedRunHistory {
                    self.publishIfChanged(
                        Self.mergingRuns(self.recentRuns, with: visibleUnfinishedRuns),
                        at: \.recentRuns
                    )
                    var deliveries = self.recentRunDeliveries
                    deliveries.merge(visibleUnfinishedDeliveries) { _, new in new }
                    self.publishIfChanged(deliveries, at: \.recentRunDeliveries)
                } else {
                    self.publishIfChanged(visibleUnfinishedRuns, at: \.recentRuns)
                    self.publishIfChanged(
                        visibleUnfinishedDeliveries,
                        at: \.recentRunDeliveries
                    )
                }
                self.publishIfChanged(
                    todoRunPresentationsByTodoID,
                    at: \.todoRunPresentationsByTodoID
                )
                self.supplementaryLoadTask = nil
            } catch {
                guard !Task.isCancelled,
                      let self,
                      self.room?.id == room.id else { return }
                self.errorMessage = error.localizedDescription
                self.supplementaryLoadTask = nil
            }
        }
    }

    private func publishIfChanged<Value: Equatable>(
        _ value: Value,
        at keyPath: ReferenceWritableKeyPath<AgentGroupChatViewModel, Value>
    ) {
        guard self[keyPath: keyPath] != value else { return }
        self[keyPath: keyPath] = value
    }

    func loadRunHistory() async {
        guard !hasLoadedRunHistory, !isLoadingRunHistory, let room else { return }
        isLoadingRunHistory = true
        defer { isLoadingRunHistory = false }
        do {
            let store = try await resolveStore()
            let summaries = try await store.listRoomRunHistorySummaries(
                ownerUserID: ownerUserID,
                roomID: room.id,
                limit: 500
            )
            guard self.room?.id == room.id else { return }
            publishIfChanged(summaries, at: \.recentRunHistorySummaries)
            hasLoadedRunHistory = true
        } catch {
            guard self.room?.id == room.id else { return }
            errorMessage = error.localizedDescription
        }
    }

    func loadRun(_ runID: UUID) async -> LocalAgentGroupChatRun? {
        if let cached = recentRuns.first(where: { $0.id == runID }) { return cached }
        guard let room else { return nil }
        do {
            let store = try await resolveStore()
            guard let run = try await store.run(ownerUserID: ownerUserID, runID: runID),
                  run.context.roomID == room.id,
                  let delivery = try await store.delivery(
                    ownerUserID: ownerUserID,
                    deliveryID: run.context.deliveryID
                  ), delivery.roomID == room.id,
                  self.room?.id == room.id else { return nil }
            if run.checkpoint.status != .completed, run.checkpoint.status != .failed {
                recentRuns = Self.mergingRuns(recentRuns, with: [run])
            }
            recentRunDeliveries[run.id] = delivery
            return run
        } catch {
            guard self.room?.id == room.id else { return nil }
            errorMessage = error.localizedDescription
            return nil
        }
    }

    private static func mergingRuns(
        _ current: [LocalAgentGroupChatRun],
        with incoming: [LocalAgentGroupChatRun]
    ) -> [LocalAgentGroupChatRun] {
        var byID = Dictionary(uniqueKeysWithValues: current.map { ($0.id, $0) })
        for run in incoming { byID[run.id] = run }
        return byID.values.sorted {
            if $0.updatedAtUnixMs != $1.updatedAtUnixMs {
                return $0.updatedAtUnixMs > $1.updatedAtUnixMs
            }
            return $0.id.uuidString > $1.id.uuidString
        }
    }

}
