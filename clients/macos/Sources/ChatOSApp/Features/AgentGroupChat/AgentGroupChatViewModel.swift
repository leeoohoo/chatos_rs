import ChatOSConnector
import ChatOSCore
import Combine
import Foundation

struct AgentSchedulerIssue: Equatable {
    let deliveryID: String
    let outcome: LocalAgentGroupChatScheduler.DeliveryAttemptOutcome
    let message: String
    let automaticallyRetrying: Bool

    init(_ receipt: LocalAgentGroupChatScheduler.DeliveryAttemptReceipt) {
        deliveryID = receipt.deliveryID
        outcome = receipt.outcome
        automaticallyRetrying = receipt.automaticallyRetrying
        let fallback = switch receipt.outcome {
        case .failed: "Agent 运行失败。"
        case .suspended: "Agent 已暂停，运行检查点已保存。"
        case .completed: ""
        }
        message = receipt.detail ?? fallback
    }
}

enum AgentSchedulerIssueReducer {
    /// Account draining is intentionally global so Relay deliveries continue in conversations
    /// that are not visible. Presentation is local: only results for the visible room may change
    /// its issue, and a later completion clears the issue for that same delivery.
    static func reconcile(
        current: AgentSchedulerIssue?,
        receipts: [LocalAgentGroupChatScheduler.DeliveryAttemptReceipt],
        roomIDByDeliveryID: [String: String],
        roomID: String
    ) -> AgentSchedulerIssue? {
        var issues: [String: (order: Int, issue: AgentSchedulerIssue)] = [:]
        if let current {
            issues[current.deliveryID] = (-1, current)
        }
        for (order, receipt) in receipts.enumerated()
        where roomIDByDeliveryID[receipt.deliveryID] == roomID {
            switch receipt.outcome {
            case .completed:
                issues.removeValue(forKey: receipt.deliveryID)
            case .failed, .suspended:
                issues[receipt.deliveryID] = (order, AgentSchedulerIssue(receipt))
            }
        }
        return issues.values.max(by: { $0.order < $1.order })?.issue
    }
}

@MainActor
final class AgentGroupChatViewModel: ObservableObject {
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
    @Published var selectedProjectIDs: Set<String> = []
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
    let composerState = AgentChatComposerState()
    @Published var attachmentThumbnailsByID: [String: AgentMessageAttachmentThumbnail] = [:]
    @Published var isLoading = false
    @Published var isLoadingModels = false
    @Published var isLoadingOlderMessages = false
    @Published var olderCursor: String?
    var hasOlderMessages: Bool { olderCursor != nil }
    @Published var isSending = false
    @Published private(set) var activity = AgentRoomActivity()
    var isRunningAgents: Bool { activity.executing > 0 || activity.queued > 0 }
    private var activityRevision = 0
    @Published var isStoppingAgents = false
    @Published var runActionDeliveryIDs: Set<String> = []
    @Published var proposalActionIDs: Set<String> = []
    @Published var removalProposalActionIDs: Set<String> = []
    @Published var teamProposalActionIDs: Set<String> = []
    @Published var membershipProposalActionIDs: Set<String> = []
    @Published var errorMessage: String?
    @Published private(set) var schedulerIssue: AgentSchedulerIssue?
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
    private var loadTask: Task<Void, Never>?
    private var reloadRequested = false
    var hasLoadedRunHistory = false
    let messagePageSize = 50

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
        loadTask?.cancel()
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
        errorMessage ?? schedulerIssue?.message
    }

    func dismissPresentedError() {
        if errorMessage != nil {
            errorMessage = nil
        } else {
            schedulerIssue = nil
        }
    }

    func refreshActivity(roomID: String) async {
        activityRevision &+= 1
        let revision = activityRevision
        do {
            let snapshot = try await scheduler.roomActivity(ownerUserID: ownerUserID, roomID: roomID)
            guard revision == activityRevision, room?.id == roomID else { return }
            if activity != snapshot { activity = snapshot }
        } catch {
            if revision == activityRevision, room?.id == roomID { errorMessage = error.localizedDescription }
        }
    }

    func clearStoppedIssue() {
        if schedulerIssue != nil { schedulerIssue = nil }
    }

    func applySchedulerResults(
        _ receipts: [LocalAgentGroupChatScheduler.DeliveryAttemptReceipt],
        roomIDByDeliveryID: [String: String],
        roomID: String
    ) {
        guard room?.id == roomID else { return }
        schedulerIssue = AgentSchedulerIssueReducer.reconcile(
            current: schedulerIssue,
            receipts: receipts,
            roomIDByDeliveryID: roomIDByDeliveryID,
            roomID: roomID
        )
    }

    nonisolated static func loadSchedulerRoomIDs(
        receipts: [LocalAgentGroupChatScheduler.DeliveryAttemptReceipt],
        ownerUserID: String,
        service: NativeAgentGroupChatService
    ) async throws -> [String: String] {
        guard !receipts.isEmpty else { return [:] }
        let store = try await service.store()
        return try await store.deliveries(
            ownerUserID: ownerUserID,
            deliveryIDs: receipts.map(\.deliveryID)
        ).mapValues(\.roomID)
    }

    func displayName(senderID: String, kind: ProjectAgentMessageSenderKind) -> String {
        switch kind {
        case .human: "你"
        case .system: "系统"
        case .agent: profilesByID[senderID]?.draft.name ?? senderID
        }
    }

    func load() async {
        if let loadTask {
            reloadRequested = true
            await loadTask.value
            return
        }
        let task = Task { [weak self] in
            guard let self else { return }
            if self.room == nil { self.isLoading = true }
            defer {
                self.loadTask = nil
                if self.isLoading { self.isLoading = false }
            }
            repeat {
                self.reloadRequested = false
                await self.loadSnapshot()
            } while self.reloadRequested && !Task.isCancelled
        }
        loadTask = task
        await task.value
    }

    private func loadSnapshot() async {
        do {
            let store = try await resolveStore()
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
            if let room {
                profileSnapshot = try await store.profileSnapshot(
                    ownerUserID: ownerUserID, roomID: room.id, previous: profileSnapshot
                )
            } else {
                profileSnapshot = nil
            }
            let agents = profileSnapshot?.profiles ?? []
            let isSameRoom = self.room?.id == room?.id
            let messagePage: ProjectAgentMessagePage?
            if let room {
                messagePage = try await store.recentTimelinePage(
                    ownerUserID: ownerUserID,
                    roomID: room.id,
                    through: isSameRoom ? messages.last : nil,
                    limit: messagePageSize, excludingTaskReceipts: false
                )
            } else {
                messagePage = nil
            }
            publishIfChanged(agents, at: \.agents)
            if !isSameRoom {
                hasLoadedRunHistory = false
                publishIfChanged([], at: \.recentRunHistorySummaries)
            }
            publishIfChanged(room, at: \.room)
            publishIfChanged(members, at: \.members)
            let messages = messagePage?.messages ?? []
            if isSameRoom, !self.messages.isEmpty {
                publishIfChanged(AgentChatHistory.merge(self.messages, with: messages), at: \.messages)
            } else {
                publishIfChanged(messages, at: \.messages)
                publishIfChanged(messagePage?.historyCursor, at: \.olderCursor)
            }
            if room == nil {
                publishIfChanged([:], at: \.attachmentThumbnailsByID)
                if activity.canStop { activity = .init() }
            }
            publishIfChanged(teams, at: \.teams)
            let validMentionIDs = selectedMentionAgentIDs.intersection(members.map(\.agentID))
            if validMentionIDs != selectedMentionAgentIDs {
                selectedMentionAgentIDs = validMentionIDs
            }
            if let room { await refreshActivity(roomID: room.id) }
            try await reconcilePersistedSchedulerIssue(store: store, roomID: room?.id)
            guard !reloadRequested else { return }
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
            errorMessage = error.localizedDescription
        }
    }

    private func reconcilePersistedSchedulerIssue(
        store: PostgresAgentGroupChatStore,
        roomID: String?
    ) async throws {
        guard let issue = schedulerIssue else { return }
        guard let delivery = try await store.delivery(
            ownerUserID: ownerUserID,
            deliveryID: issue.deliveryID
        ), delivery.roomID == roomID else {
            schedulerIssue = nil
            return
        }
        guard let run = try await store.run(
                ownerUserID: ownerUserID,
                deliveryID: issue.deliveryID
              ), run.checkpoint.status == .completed else { return }
        schedulerIssue = nil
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

        let attachmentPlan = AgentAttachmentThumbnailCachePolicy.loadPlan(messages: messages)
        let retainedAttachmentThumbnails = AgentAttachmentThumbnailCachePolicy.retainedThumbnails(
            mergeAttachments ? attachmentThumbnailsByID : [:],
            for: attachmentPlan
        )
        let missingAttachmentRequests = AgentAttachmentThumbnailCachePolicy.missingRequests(
            in: attachmentPlan,
            cachedThumbnailsByID: retainedAttachmentThumbnails
        )
        let availableThumbnailMemory = AgentAttachmentThumbnailCachePolicy.remainingMemoryCost(
            after: retainedAttachmentThumbnails
        )
        let ownerUserID = ownerUserID
        let projectID = projectID

        supplementaryLoadTask = Task { [weak self] in
            do {
                async let loadedAttachmentThumbnails = AgentMessageAttachmentThumbnailLoader.load(
                    requests: missingAttachmentRequests,
                    roomID: room.id,
                    ownerUserID: ownerUserID,
                    store: store,
                    maximumMemoryCost: availableThumbnailMemory
                )
                if room.isGroupChat {
                    var thumbnails = retainedAttachmentThumbnails
                    thumbnails.merge(try await loadedAttachmentThumbnails) { _, new in new }
                    guard !Task.isCancelled, let self, self.room?.id == room.id else { return }
                    self.publishIfChanged(thumbnails, at: \.attachmentThumbnailsByID)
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
                var nextAttachmentThumbnails = retainedAttachmentThumbnails
                nextAttachmentThumbnails.merge(try await loadedAttachmentThumbnails) { _, new in new }
                guard !Task.isCancelled,
                      let self,
                      self.room?.id == room.id else { return }
                self.publishIfChanged(
                    nextAttachmentThumbnails,
                    at: \.attachmentThumbnailsByID
                )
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
