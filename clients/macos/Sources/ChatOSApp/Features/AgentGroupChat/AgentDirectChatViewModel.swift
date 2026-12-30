import ChatOSConnector
import ChatOSCore
import SwiftUI

@MainActor
final class AgentDirectChatViewModel: ObservableObject {
    @Published private(set) var conversation: ProjectAgentRoom?
    @Published private(set) var agents: [LocalAgentProfile] = [] {
        didSet {
            guard oldValue != agents else { return }
            profilesByID = Dictionary(uniqueKeysWithValues: agents.map { ($0.id, $0) })
        }
    }
    @Published private(set) var messages: [ProjectAgentMessage] = [] {
        didSet { if oldValue != messages { rebuildTimeline() } }
    }
    @Published private(set) var pendingAgentProposals: [LocalAgentCreationProposal] = [] {
        didSet { if oldValue != pendingAgentProposals { rebuildTimeline() } }
    }
    @Published private(set) var pendingTeamProposals: [LocalAgentTeamCreationProposal] = [] {
        didSet { if oldValue != pendingTeamProposals { rebuildTimeline() } }
    }
    @Published private(set) var pendingMembershipProposals: [LocalAgentMembershipProposal] = [] {
        didSet { if oldValue != pendingMembershipProposals { rebuildTimeline() } }
    }
    @Published private(set) var teams: [ProjectAgentRoom] = []
    @Published var availableProjects: [LocalProjectRecord] = []
    @Published var selectedProjectIDs: Set<String> = [] {
        didSet { composerState.projects = selectedProjectIDs }
    }
    private(set) var composerState = AgentChatComposerState()
    @Published private(set) var attachmentThumbnailsByID: [String: AgentMessageAttachmentThumbnail] = [:]
    var isLoading: Bool { loadTask != nil }
    @Published private(set) var hasCompletedInitialLoad = false
    @Published private(set) var isLoadingOlderMessages = false
    @Published private var olderCursor: String?
    var hasOlderMessages: Bool { olderCursor != nil }
    @Published private(set) var isSending = false
    @Published var executionState: DirectRoomExecutionState = .active
    @Published var changingPause = false
    @Published var roomWork: DirectRoomWork?
    @Published var pauseCheckFailed = false
    let pauseService: NativeLocalAgentDirectProjectTasks?
    @Published private(set) var proposalActionIDs: Set<String> = []
    @Published var errorMessage: String?
    @Published private(set) var schedulerIssue: AgentSchedulerIssue?
    @Published private(set) var scrollToLatestRequest = 0

    let ownerUserID: String
    let conversationID: String
    private let service: NativeAgentGroupChatService
    private let scheduler: LocalAgentGroupChatScheduler
    private let builderService: LocalAgentBuilderService
    let projectsService: NativeLocalProjectsService
    private var openedStore: PostgresAgentGroupChatStore?
    private var schedulerTask: Task<Void, Never>?
    private var schedulerNeedsAnotherPass = false
    private var communicationSchedulerTask: Task<Void, Never>?
    private var communicationSchedulerNeedsAnotherPass = false
    private var profileSnapshot: AgentProfileSnapshot?
    private var changeObservationTask: Task<Void, Never>?
    private var loadTask: Task<Void, Never>?
    private var reloadRequested = false
    private var supplementaryLoadTask: Task<Void, Never>?
    private let messagePageSize = 20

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

    init(
        ownerUserID: String,
        conversationID: String,
        service: NativeAgentGroupChatService,
        scheduler: LocalAgentGroupChatScheduler,
        builderService: LocalAgentBuilderService,
        projectsService: NativeLocalProjectsService,
        pauseService: NativeLocalAgentDirectProjectTasks? = nil
    ) {
        self.ownerUserID = ownerUserID
        self.conversationID = conversationID
        self.service = service
        self.scheduler = scheduler
        self.builderService = builderService
        self.projectsService = projectsService
        self.pauseService = pauseService
        selectedProjectIDs = Set(UserDefaults.standard.stringArray(forKey: projectSelectionKey) ?? [])
    }

    deinit {
        schedulerTask?.cancel()
        communicationSchedulerTask?.cancel()
        changeObservationTask?.cancel()
        loadTask?.cancel()
        supplementaryLoadTask?.cancel()
    }

    private(set) var profilesByID: [String: LocalAgentProfile] = [:]
    private(set) var timelineItems: [AgentDirectTimelineItem] = []

    var teamsByID: [String: ProjectAgentRoom] {
        Dictionary(uniqueKeysWithValues: teams.map { ($0.id, $0) })
    }

    var title: String {
        if isHumanDirect, let agentID = conversation?.defaultAgentID,
           let profile = profilesByID[agentID] {
            return profile.draft.name
        }
        return conversation?.draft.name ?? "私聊"
    }

    var isHumanDirect: Bool { conversation?.conversationKind == .humanAgentDirect }

    var presentedErrorMessage: String? {
        errorMessage ?? (isRetryingHistory || executionState != .active ? nil : schedulerIssue?.message)
    }

    var isRetryingHistory: Bool { schedulerIssue?.automaticallyRetrying == true }

    private func rebuildTimeline() {
        let proposals = pendingAgentProposals.map(AgentDirectTimelineItem.agentProposal)
            + pendingTeamProposals.map(AgentDirectTimelineItem.teamProposal)
            + pendingMembershipProposals.map(AgentDirectTimelineItem.membershipProposal)
        timelineItems = AgentDirectTimelineItem.timeline(messages: messages, proposals: proposals)
    }

    func displayName(for message: ProjectAgentMessage) -> String {
        switch message.senderKind {
        case .human: "你"
        case .system: "系统"
        case .agent: profilesByID[message.senderID]?.draft.name ?? "Agent"
        }
    }

    func activate() async {
        await startChangeObservation()
        await load()
        startScheduler()
    }

    private func startChangeObservation() async {
        guard changeObservationTask == nil else { return }
        let changes = await service.changes(ownerUserID: ownerUserID, roomID: conversationID)
        guard changeObservationTask == nil else { return }
        changeObservationTask = Task { [weak self] in
            let refreshCoalescer = AgentChangeRefreshCoalescer { [weak self] in
                await self?.load()
            }
            let issueCoalescer = AgentChangeRefreshCoalescer { [weak self] in
                guard let self, self.schedulerIssue != nil,
                      let store = try? await self.resolveStore() else { return }
                try? await self.reconcilePersistedSchedulerIssue(store: store)
            }
            defer {
                refreshCoalescer.cancel()
                issueCoalescer.cancel()
            }
            for await change in changes {
                guard !Task.isCancelled else { break }
                if AgentDirectChatRefreshPolicy.shouldReloadTimeline(for: change.kind) {
                    if let failure = change.modelFailure {
                        self?.applySchedulerResults([failure], roomIDByDeliveryID: [failure.deliveryID: change.roomID])
                    }
                    refreshCoalescer.signal()
                } else if change.kind == .deliveryClaimed {
                    await self?.refreshRoomWork()
                } else if change.kind == .runUpdated, self?.schedulerIssue != nil {
                    issueCoalescer.signal()
                }
            }
        }
    }

    func load() async {
        if let loadTask {
            // A write may have landed after the running read took its snapshot.
            reloadRequested = true
            await loadTask.value
            return
        }
        let task = Task { [weak self] in
            guard let self else { return }
            defer { self.loadTask = nil }
            repeat {
                self.reloadRequested = false
                await self.loadSnapshot()
            } while self.reloadRequested && !Task.isCancelled
            if !self.hasCompletedInitialLoad { self.hasCompletedInitialLoad = true }
        }
        loadTask = task
        await task.value
    }

    private func loadSnapshot() async {
        do {
            let store = try await resolveStore()
            async let loadedConversation = store.room(
                ownerUserID: ownerUserID,
                roomID: conversationID
            )
            async let loadedAgents = store.profileSnapshot(
                ownerUserID: ownerUserID, roomID: conversationID,
                additionalIDs: pendingMembershipProposals.map(\.draft.targetAgentID), previous: profileSnapshot
            )
            async let loadedMessages = store.recentTimelinePage(
                ownerUserID: ownerUserID,
                roomID: conversationID,
                through: messages.last,
                limit: messagePageSize,
                excludingTaskReceipts: true
            )
            guard let conversation = try await loadedConversation,
                  conversation.conversationKind.isDirect else {
                throw AgentGroupChatError.notFound
            }
            let messagePage = try await loadedMessages
            let snapshot = try await loadedAgents
            profileSnapshot = snapshot
            let profiles = snapshot.profiles
            try await reconcilePersistedSchedulerIssue(store: store)
            if self.conversation == nil, conversation.conversationKind == .humanAgentDirect {
                composerState = await AgentChatComposerState.open(
                    root: service.composerDraftsURL, owner: ownerUserID, room: conversationID,
                    projects: selectedProjectIDs, store: store
                )
                if selectedProjectIDs != composerState.projects { selectedProjectIDs = composerState.projects }
            }
            if self.conversation != conversation { self.conversation = conversation }
            await refreshRoomWork()
            if agents != profiles { agents = profiles }
            if messages.isEmpty, olderCursor != messagePage.historyCursor { olderCursor = messagePage.historyCursor }
            let timeline = AgentChatHistory.merge(messages, with: messagePage.messages)
            if messages != timeline { messages = timeline }
            guard !reloadRequested else { return }
            startSupplementaryLoad(
                conversation: conversation,
                messages: messages,
                store: store
            )
        } catch {
            if !reloadRequested { errorMessage = error.localizedDescription }
        }
    }

    private func startSupplementaryLoad(
        conversation: ProjectAgentRoom,
        messages: [ProjectAgentMessage],
        store: PostgresAgentGroupChatStore
    ) {
        supplementaryLoadTask?.cancel()
        let attachmentPlan = AgentAttachmentThumbnailCachePolicy.loadPlan(messages: messages)
        let retainedAttachmentThumbnails = AgentAttachmentThumbnailCachePolicy.retainedThumbnails(
            attachmentThumbnailsByID,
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
        let conversationID = conversationID
        supplementaryLoadTask = Task { [weak self] in
            do {
                async let loadedAttachmentThumbnails = AgentMessageAttachmentThumbnailLoader.load(
                    requests: missingAttachmentRequests,
                    roomID: conversationID,
                    ownerUserID: ownerUserID,
                    store: store,
                    maximumMemoryCost: availableThumbnailMemory
                )

                guard conversation.conversationKind == .humanAgentDirect else {
                    var nextAttachmentThumbnails = retainedAttachmentThumbnails
                    nextAttachmentThumbnails.merge(try await loadedAttachmentThumbnails) { _, new in new }
                    guard !Task.isCancelled, let self else { return }
                    if self.attachmentThumbnailsByID != nextAttachmentThumbnails { self.attachmentThumbnailsByID = nextAttachmentThumbnails }
                    if !self.pendingTeamProposals.isEmpty { self.pendingTeamProposals = [] }
                    if !self.pendingAgentProposals.isEmpty { self.pendingAgentProposals = [] }
                    if !self.pendingMembershipProposals.isEmpty { self.pendingMembershipProposals = [] }
                    if !self.teams.isEmpty { self.teams = [] }
                    self.supplementaryLoadTask = nil
                    return
                }
                async let loadedProposals = store.listTeamProposals(
                    ownerUserID: ownerUserID,
                    sourceRoomID: conversationID,
                    status: .pending
                )
                async let loadedAgentProposals = store.listAgentProposals(
                    ownerUserID: ownerUserID,
                    roomID: conversationID,
                    status: .pending
                )
                async let loadedMembershipProposals = store.listMembershipProposals(
                    ownerUserID: ownerUserID,
                    sourceRoomID: conversationID,
                    status: .pending
                )
                async let loadedTeams = store.listRooms(
                    ownerUserID: ownerUserID,
                    includeArchived: false
                )
                let teamProposals = try await loadedProposals
                let agentProposals = try await loadedAgentProposals
                let membershipProposals = try await loadedMembershipProposals
                let rooms = try await loadedTeams
                let extra = Set(membershipProposals.map(\.draft.targetAgentID))
                if !extra.isEmpty, let self, !extra.isSubset(of: self.profilesByID.keys) {
                    let snapshot = try await store.profileSnapshot(
                        ownerUserID: ownerUserID, roomID: conversationID,
                        additionalIDs: Array(extra), previous: self.profileSnapshot
                    )
                    guard !Task.isCancelled else { return }
                    self.profileSnapshot = snapshot
                    if self.agents != snapshot.profiles { self.agents = snapshot.profiles }
                }
                var nextAttachmentThumbnails = retainedAttachmentThumbnails
                nextAttachmentThumbnails.merge(try await loadedAttachmentThumbnails) { _, new in new }
                guard !Task.isCancelled, let self else { return }
                if self.attachmentThumbnailsByID != nextAttachmentThumbnails { self.attachmentThumbnailsByID = nextAttachmentThumbnails }
                if self.pendingTeamProposals != teamProposals { self.pendingTeamProposals = teamProposals }
                if self.pendingAgentProposals != agentProposals { self.pendingAgentProposals = agentProposals }
                if self.pendingMembershipProposals != membershipProposals { self.pendingMembershipProposals = membershipProposals }
                if self.teams != rooms { self.teams = rooms }
                self.supplementaryLoadTask = nil
            } catch {
                guard !Task.isCancelled, let self else { return }
                self.errorMessage = error.localizedDescription
                self.supplementaryLoadTask = nil
            }
        }
    }

    private func reconcilePersistedSchedulerIssue(
        store: PostgresAgentGroupChatStore
    ) async throws {
        guard let issue = schedulerIssue else { return }
        let result = try await AgentSchedulerIssueReducer.refreshed(issue, store: store, owner: ownerUserID, room: conversationID)
        if schedulerIssue == issue, issue != result { schedulerIssue = result }
    }

    func retryModel(_ issue: AgentSchedulerIssue) async {
        guard let id = issue.modelFailureID, schedulerIssue == issue, executionState == .active,
              !changingPause, let conversation else { return }
        do {
            let receipt = try await scheduler.retryInterruptedDelivery(
                ownerUserID: ownerUserID, projectID: conversation.projectID,
                deliveryID: issue.deliveryID, expectedModelFailureID: id
            )
            applySchedulerResults([receipt], roomIDByDeliveryID: [receipt.deliveryID: conversationID])
            if receipt.outcome == .completed { startScheduler() }
        } catch { errorMessage = error.localizedDescription }
        await load()
    }

    private func applySchedulerResults(
        _ receipts: [LocalAgentGroupChatScheduler.DeliveryAttemptReceipt],
        roomIDByDeliveryID: [String: String]
    ) {
        schedulerIssue = AgentSchedulerIssueReducer.reconcile(
            current: schedulerIssue,
            receipts: receipts,
            roomIDByDeliveryID: roomIDByDeliveryID,
            roomID: conversationID
        )
    }

    @discardableResult
    func loadOlderMessages() async -> String? {
        guard !isLoadingOlderMessages,
              let firstMessageID = olderCursor else { return nil }
        isLoadingOlderMessages = true
        defer { isLoadingOlderMessages = false }
        do {
            let store = try await resolveStore()
            let page = try await store.pageRecentMessages(
                ownerUserID: ownerUserID,
                roomID: conversationID,
                beforeMessageID: firstMessageID,
                limit: messagePageSize,
                excludingTaskReceipts: true
            )
            messages = AgentChatHistory.merge(messages, with: page.messages)
            olderCursor = page.historyCursor
            let attachmentPlan = AgentAttachmentThumbnailCachePolicy.loadPlan(messages: messages)
            let retainedAttachmentThumbnails = AgentAttachmentThumbnailCachePolicy.retainedThumbnails(
                attachmentThumbnailsByID,
                for: attachmentPlan
            )
            let loadedAttachmentThumbnails = try await AgentMessageAttachmentThumbnailLoader.load(
                requests: AgentAttachmentThumbnailCachePolicy.missingRequests(
                    in: attachmentPlan,
                    cachedThumbnailsByID: retainedAttachmentThumbnails
                ),
                roomID: conversationID,
                ownerUserID: ownerUserID,
                store: store,
                maximumMemoryCost: AgentAttachmentThumbnailCachePolicy.remainingMemoryCost(
                    after: retainedAttachmentThumbnails
                )
            )
            var nextAttachmentThumbnails = retainedAttachmentThumbnails
            nextAttachmentThumbnails.merge(loadedAttachmentThumbnails) { _, new in new }
            attachmentThumbnailsByID = nextAttachmentThumbnails
            return firstMessageID
        } catch {
            errorMessage = error.localizedDescription
            return nil
        }
    }

    var projectSelectionKey: String {
        "agent-direct-project-selection.\(ownerUserID).\(conversationID)"
    }

    func openVoiceSession(agent: String, projects: Set<String>) async throws -> LocalAgentVoiceSession {
        let selection = try await selectedProjectsForSend(projects)
        try Task.checkCancellation()
        guard isHumanDirect, conversation?.defaultAgentID == agent, projects == selectedProjectIDs else {
            throw VoiceError.changedProject
        }
        try await prepareDirectSend()
        return try await scheduler.openVoiceSession(
            owner: ownerUserID, room: conversationID, agent: agent, projects: selection
        )
    }

    func scheduleVoiceTask() { startScheduler() }

    func sendMessage() async {
        guard isHumanDirect, canSubmit, !isSending, composerState.readyForSubmission else { return }
        let content = draftMessage.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !content.isEmpty || !attachments.isEmpty else { return }
        errorMessage = nil
        let composer = composerState
        let submission = composer.beginSubmission(projects: selectedProjectIDs)
        isSending = true
        defer { isSending = false }
        do {
            await composer.flush()
            let store = try await resolveStore()
            let selectedProjects = try await selectedProjectsForSend(submission.projects)
            try await prepareDirectSend()
            let post = try await store.postMessage(
                ownerUserID: ownerUserID,
                roomID: conversationID,
                draft: .init(
                    senderKind: .human,
                    senderID: ownerUserID,
                    content: content,
                    causationID: submission.causationID,
                    attachments: submission.attachments.map(ProjectAgentMessageAttachmentDraft.init),
                    selectedProjects: selectedProjects
                ),
                limits: .init()
            )
            await composer.finishSubmission()
            await load()
            scrollToLatestRequest &+= 1
            if !post.deliveries.isEmpty { startScheduler() }
        } catch is DirectRoomPausedError {
            composer.recover(submission, currentProjects: composer.projects)
            await composer.flush()
            await refreshRoomWork()
        } catch {
            composer.recover(submission, currentProjects: composer.projects)
            await composer.flush()
            errorMessage = error.localizedDescription
        }
    }

    func approveTeamProposal(
        _ proposal: LocalAgentTeamCreationProposal
    ) async -> WorkspaceProject? {
        guard proposalActionIDs.insert(proposal.id).inserted else { return nil }
        defer { proposalActionIDs.remove(proposal.id) }
        do {
            let resolution = try await resolveTeamProposalProject(
                ownerUserID: ownerUserID,
                draft: proposal.draft,
                projectsService: projectsService
            )
            let store = try await resolveStore()
            _ = try await store.approveTeamProposal(
                ownerUserID: ownerUserID,
                sourceRoomID: conversationID,
                proposalID: proposal.id,
                resolvedProjectID: resolution.projectID,
                nowUnixMs: Int64(Date().timeIntervalSince1970 * 1_000)
            )
            NotificationCenter.default.post(name: .agentGroupChatRoomsDidChange, object: nil)
            await load()
            startScheduler()
            return resolution.createdProject
        } catch {
            errorMessage = error.localizedDescription
            return nil
        }
    }

    func approveAgentProposal(_ proposal: LocalAgentCreationProposal) async {
        guard proposalActionIDs.insert(proposal.id).inserted else { return }
        defer { proposalActionIDs.remove(proposal.id) }
        do {
            _ = try await builderService.approveProposal(
                ownerUserID: ownerUserID,
                roomID: conversationID,
                proposal: proposal
            )
            NotificationCenter.default.post(name: .agentGroupChatRoomsDidChange, object: nil)
            await load()
            startScheduler()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func rejectAgentProposal(_ proposal: LocalAgentCreationProposal) async {
        guard proposalActionIDs.insert(proposal.id).inserted else { return }
        defer { proposalActionIDs.remove(proposal.id) }
        do {
            let store = try await resolveStore()
            _ = try await store.rejectAgentProposal(
                ownerUserID: ownerUserID,
                roomID: conversationID,
                proposalID: proposal.id,
                nowUnixMs: Int64(Date().timeIntervalSince1970 * 1_000)
            )
            await load()
            startScheduler()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func rejectTeamProposal(_ proposal: LocalAgentTeamCreationProposal) async {
        guard proposalActionIDs.insert(proposal.id).inserted else { return }
        defer { proposalActionIDs.remove(proposal.id) }
        do {
            let store = try await resolveStore()
            _ = try await store.rejectTeamProposal(
                ownerUserID: ownerUserID,
                sourceRoomID: conversationID,
                proposalID: proposal.id,
                nowUnixMs: Int64(Date().timeIntervalSince1970 * 1_000)
            )
            await load()
            startScheduler()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func approveMembershipProposal(_ proposal: LocalAgentMembershipProposal) async {
        guard proposalActionIDs.insert(proposal.id).inserted else { return }
        defer { proposalActionIDs.remove(proposal.id) }
        do {
            let store = try await resolveStore()
            _ = try await store.approveMembershipProposal(
                ownerUserID: ownerUserID,
                sourceRoomID: conversationID,
                proposalID: proposal.id,
                nowUnixMs: Int64(Date().timeIntervalSince1970 * 1_000)
            )
            NotificationCenter.default.post(name: .agentGroupChatRoomsDidChange, object: nil)
            await load()
            startScheduler()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func rejectMembershipProposal(_ proposal: LocalAgentMembershipProposal) async {
        guard proposalActionIDs.insert(proposal.id).inserted else { return }
        defer { proposalActionIDs.remove(proposal.id) }
        do {
            let store = try await resolveStore()
            _ = try await store.rejectMembershipProposal(
                ownerUserID: ownerUserID,
                sourceRoomID: conversationID,
                proposalID: proposal.id,
                nowUnixMs: Int64(Date().timeIntervalSince1970 * 1_000)
            )
            await load()
            startScheduler()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func resolveStore() async throws -> PostgresAgentGroupChatStore {
        if let openedStore { return openedStore }
        let store = try await service.store()
        openedStore = store
        return store
    }

    func didPause() async {
        await service.publishChange(.init(ownerUserID: ownerUserID, roomID: conversationID,
                                          agentID: conversation?.defaultAgentID, kind: .roomUpdated))
    }

    func resumeAfterPause() {
        if schedulerIssue?.outcome == .suspended { schedulerIssue = nil }
        startScheduler()
    }

    private func startScheduler() {
        startCommunicationScheduler()
        schedulerNeedsAnotherPass = true
        guard schedulerTask == nil else { return }
        let scheduler = scheduler
        let service = service
        let ownerUserID = ownerUserID
        schedulerTask = Task { [weak self] in
            repeat {
                guard self != nil else { return }
                self?.schedulerNeedsAnotherPass = false
                var didProcessDelivery = false
                do {
                    let receipts = try await scheduler.drainAccount(ownerUserID: ownerUserID)
                    didProcessDelivery = !receipts.isEmpty
                    let roomIDs = try await AgentSchedulerIssueReducer.loadSchedulerRoomIDs(
                        receipts: receipts,
                        ownerUserID: ownerUserID,
                        service: service
                    )
                    guard !Task.isCancelled else { return }
                    self?.applySchedulerResults(receipts, roomIDByDeliveryID: roomIDs)
                } catch is CancellationError {
                    // Another visible surface may already own the account drain. Its durable
                    // changes will refresh this conversation; cancellation is not a room error.
                } catch {
                    self?.errorMessage = error.localizedDescription
                }
                if didProcessDelivery {
                    NotificationCenter.default.post(name: .agentGroupChatRoomsDidChange, object: nil)
                }
            } while self?.schedulerNeedsAnotherPass == true && !Task.isCancelled
            self?.schedulerTask = nil
            await self?.refreshRoomWork()
        }
    }

    private func startCommunicationScheduler() {
        communicationSchedulerNeedsAnotherPass = true
        guard communicationSchedulerTask == nil else { return }
        let scheduler = scheduler
        let service = service
        let ownerUserID = ownerUserID
        let conversationID = conversationID
        communicationSchedulerTask = Task { [weak self] in
            repeat {
                guard self != nil else { return }
                self?.communicationSchedulerNeedsAnotherPass = false
                var didProcessDelivery = false
                do {
                    let receipts = try await scheduler.drainCommunication(
                        ownerUserID: ownerUserID,
                        roomID: conversationID
                    )
                    didProcessDelivery = !receipts.isEmpty
                    let roomIDs = try await AgentSchedulerIssueReducer.loadSchedulerRoomIDs(
                        receipts: receipts,
                        ownerUserID: ownerUserID,
                        service: service
                    )
                    guard !Task.isCancelled else { return }
                    self?.applySchedulerResults(receipts, roomIDByDeliveryID: roomIDs)
                } catch is CancellationError {
                    break
                } catch {
                    self?.errorMessage = error.localizedDescription
                }
                if didProcessDelivery {
                    NotificationCenter.default.post(name: .agentGroupChatRoomsDidChange, object: nil)
                }
            } while self?.communicationSchedulerNeedsAnotherPass == true && !Task.isCancelled
            self?.communicationSchedulerTask = nil
            await self?.refreshRoomWork()
        }
    }

    func dismissError() {
        if errorMessage != nil {
            errorMessage = nil
        } else {
            schedulerIssue = nil
        }
    }
}

enum AgentDirectChatRefreshPolicy {
    static func shouldReloadTimeline(
        for changeKind: NativeAgentGroupChatChange.Kind
    ) -> Bool {
        // Messages, proposals and attachment state publish roomUpdated. Run checkpoints do not
        // change the direct-chat timeline and can otherwise force a full reload every model step.
        changeKind == .roomUpdated
    }
}
