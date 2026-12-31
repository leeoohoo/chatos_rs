import ChatOSConnector
import ChatOSCore
import SwiftUI

@MainActor
final class AgentDirectChatViewModel: ObservableObject, AgentChatHistoryHost {
    @Published private(set) var conversation: ProjectAgentRoom?
    @Published private(set) var agents: [LocalAgentProfile] = [] {
        didSet {
            guard oldValue != agents else { return }
            profilesByID = Dictionary(uniqueKeysWithValues: agents.map { ($0.id, $0) })
        }
    }
    @Published var messages: [ProjectAgentMessage] = [] {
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
    let historyThumbnails = AgentHistoryThumbnailCache()
    @Published var attachmentThumbnailsByID: [String: AgentMessageAttachmentThumbnail] = [:] {
        didSet { historyThumbnails.reserveSpace(for: attachmentThumbnailsByID) }
    }
    var isLoading: Bool { snapshotLoader.isLoading }
    @Published private(set) var hasCompletedInitialLoad = false
    @Published var isLoadingHistory = false
    @Published var historyEdges = AgentChatHistory.Edges()
    var historyRevision = 0
    var historyThumbnailTask: Task<Void, Never>?
    var readingHistory = false
    var historySource: AgentChatHistory.Source? {
        .init(owner: ownerUserID, room: conversationID, direct: true)
    }
    @Published private(set) var isSending = false
    @Published var executionState: DirectRoomExecutionState = .active
    @Published var changingPause = false
    @Published var roomWork: DirectRoomWork?
    @Published var pauseCheckFailed = false
    let pauseService: NativeLocalAgentDirectProjectTasks?
    @Published private(set) var proposalActionIDs: Set<String> = []
    @Published var errorMessage: String?
    @Published private(set) var schedulerIssues: [AgentSchedulerIssue] = []
    private var issueReducer = AgentSchedulerIssueReducer()

    func dismissSchedulerIssue(_ issue: AgentSchedulerIssue) {
        issueReducer.dismiss(issue)
        schedulerIssues.removeAll { $0 == issue }
    }
    @Published var scrollToLatestRequest = 0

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
    private let snapshotLoader = AgentChatSnapshotLoader()
    private var supplementaryLoadTask: Task<Void, Never>?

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
        historyThumbnailTask?.cancel()
        schedulerTask?.cancel()
        communicationSchedulerTask?.cancel()
        changeObservationTask?.cancel()
        supplementaryLoadTask?.cancel()
    }

    private(set) var profilesByID: [String: LocalAgentProfile] = [:]
    private(set) var timelineItems: [AgentDirectTimelineItem] = []

    var teamsByID: [String: ProjectAgentRoom] {
        Dictionary(uniqueKeysWithValues: teams.map { ($0.id, $0) })
    }

    func rowState(for item: AgentDirectTimelineItem) -> AgentChatTimelineRowState {
        switch item {
        case let .message(message):
            .message(message, profiles: profilesByID, thumbnails: attachmentThumbnailsByID)
        case let .agentProposal(proposal):
            .init(isActing: proposalActionIDs.contains(proposal.id))
        case let .teamProposal(proposal):
            .init(isActing: proposalActionIDs.contains(proposal.id))
        case let .membershipProposal(proposal):
            .init(name: profilesByID[proposal.draft.targetAgentID]?.draft.name,
                  teamName: teamsByID[proposal.draft.targetTeamRoomID]?.draft.name,
                  isActing: proposalActionIDs.contains(proposal.id))
        }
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
        errorMessage
    }

    var isRetryingHistory: Bool { schedulerIssues.contains { $0.automaticallyRetrying } }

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
        guard !Task.isCancelled else { return }
        await startChangeObservation()
        guard !Task.isCancelled else { return }
        await load()
        guard !Task.isCancelled, changeObservationTask != nil else { return }
        startScheduler()
    }

    private func startChangeObservation() async {
        guard !Task.isCancelled, changeObservationTask == nil else { return }
        let changes = await service.changes(ownerUserID: ownerUserID, roomID: conversationID)
        guard !Task.isCancelled, changeObservationTask == nil else { return }
        changeObservationTask = Task { [weak self] in
            let refreshCoalescer = AgentChangeRefreshCoalescer { [weak self] in
                await self?.load()
            }
            let workCoalescer = AgentChangeRefreshCoalescer(immediate: true) { [weak self] in
                await self?.refreshRoomWork()
            }
            let issueCoalescer = AgentChangeRefreshCoalescer { [weak self] in
                guard let self, !self.schedulerIssues.isEmpty,
                      let store = try? await self.resolveStore() else { return }
                try? await self.reconcilePersistedSchedulerIssue(store: store)
            }
            defer {
                refreshCoalescer.cancel()
                workCoalescer.cancel()
                issueCoalescer.cancel()
            }
            for await change in changes {
                guard !Task.isCancelled else { break }
                if AgentDirectChatRefreshPolicy.shouldReloadTimeline(for: change.kind) {
                    if let failure = change.deliveryIssue {
                        self?.applySchedulerResults([failure], roomIDByDeliveryID: [failure.deliveryID: change.roomID])
                    }
                    refreshCoalescer.signal()
                } else if change.kind == .deliveryClaimed {
                    workCoalescer.signal()
                } else if change.kind == .runUpdated, self?.schedulerIssues.isEmpty == false {
                    issueCoalescer.signal()
                }
            }
        }
    }

    func deactivate() {
        cancelHistoryThumbnails()
        changeObservationTask?.cancel()
        changeObservationTask = nil
        supplementaryLoadTask?.cancel()
        supplementaryLoadTask = nil
        snapshotLoader.cancel()
    }

    func load() async {
        guard !Task.isCancelled else { return }
        let completed = await snapshotLoader.load { await self.loadSnapshot() }
        if completed, !hasCompletedInitialLoad { hasCompletedInitialLoad = true }
    }

    private func loadSnapshot() async {
        do {
            let store = try await resolveStore()
            try Task.checkCancellation()
            async let loadedConversation = store.room(
                ownerUserID: ownerUserID,
                roomID: conversationID
            )
            async let loadedAgents = store.profileSnapshot(
                ownerUserID: ownerUserID, roomID: conversationID,
                additionalIDs: pendingMembershipProposals.map(\.draft.targetAgentID), previous: profileSnapshot
            )
            async let loadedMessages = historySource?.recent(
                store: store, through: messages.last, detached: hasNewerMessages
            )
            guard let conversation = try await loadedConversation,
                  conversation.conversationKind.isDirect else {
                throw AgentGroupChatError.notFound
            }
            let messagePage = try await loadedMessages
            let snapshot = try await loadedAgents
            try Task.checkCancellation()
            profileSnapshot = snapshot
            let profiles = snapshot.profiles
            try await reconcilePersistedSchedulerIssue(store: store)
            if self.conversation == nil, conversation.conversationKind == .humanAgentDirect {
                let draft = await AgentChatComposerState.open(
                    root: service.composerDraftsURL, owner: ownerUserID, room: conversationID,
                    projects: selectedProjectIDs, store: store
                )
                try Task.checkCancellation()
                composerState = draft
                if selectedProjectIDs != composerState.projects { selectedProjectIDs = composerState.projects }
            }
            if self.conversation != conversation { self.conversation = conversation }
            await refreshRoomWork()
            try Task.checkCancellation()
            if agents != profiles { agents = profiles }
            applyRecent(messagePage)
            guard !Task.isCancelled, !snapshotLoader.reloadRequested else { return }
            startSupplementaryLoad(
                conversation: conversation,
                messages: messages,
                store: store
            )
        } catch {
            if !Task.isCancelled, !snapshotLoader.reloadRequested { errorMessage = error.localizedDescription }
        }
    }

    private func startSupplementaryLoad(
        conversation: ProjectAgentRoom,
        messages: [ProjectAgentMessage],
        store: PostgresAgentGroupChatStore
    ) {
        supplementaryLoadTask?.cancel()
        let cached = attachmentThumbnailsByID
        let source = AgentChatHistory.Source(owner: ownerUserID, room: conversationID, direct: true)
        let ownerUserID = ownerUserID
        let conversationID = conversationID
        supplementaryLoadTask = Task { [weak self] in
            guard !Task.isCancelled else { return }
            do {
                async let loadedAttachmentThumbnails = source.thumbnails(
                    store: store, messages: messages, cached: cached
                )
                guard conversation.conversationKind == .humanAgentDirect else {
                    let nextAttachmentThumbnails = try await loadedAttachmentThumbnails
                    guard !Task.isCancelled, let self else { return }
                    if self.messages == messages, self.attachmentThumbnailsByID != nextAttachmentThumbnails { self.attachmentThumbnailsByID = nextAttachmentThumbnails }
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
                let teamProposals = try await loadedProposals
                let agentProposals = try await loadedAgentProposals
                let membershipProposals = try await loadedMembershipProposals
                guard !Task.isCancelled else { return }
                // Only pending invitations display an existing team's name.
                // Avoid another query and a second transcript update on normal opens.
                let teamIDs = Set(membershipProposals.map(\.draft.targetTeamRoomID))
                let rooms = teamIDs.isEmpty ? [] : try await store.listRooms(ownerUserID: ownerUserID)
                    .filter { teamIDs.contains($0.id) }
                try Task.checkCancellation()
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
                let nextAttachmentThumbnails = try await loadedAttachmentThumbnails
                guard !Task.isCancelled, let self else { return }
                if self.messages == messages, self.attachmentThumbnailsByID != nextAttachmentThumbnails { self.attachmentThumbnailsByID = nextAttachmentThumbnails }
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
        let issues = schedulerIssues
        guard !issues.isEmpty else { return }
        let result = try await AgentSchedulerIssueReducer.refreshed(issues, store: store, owner: ownerUserID, room: conversationID)
        try Task.checkCancellation()
        if schedulerIssues == issues, issues != result { schedulerIssues = result }
    }

    func retryModel(_ issue: AgentSchedulerIssue) async {
        guard let id = issue.modelFailureID, schedulerIssues.contains(issue), executionState == .active,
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
        let updated = issueReducer.reconcile(
            current: schedulerIssues,
            receipts: receipts,
            roomIDByDeliveryID: roomIDByDeliveryID,
            roomID: conversationID
        )
        if updated != schedulerIssues { schedulerIssues = updated }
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
            await returnToLatest()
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
        schedulerIssues.removeAll { $0.outcome == .suspended }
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
                do {
                    let pass = try await AgentChatSchedulerPass.run(
                        scheduler: scheduler, service: service, owner: ownerUserID, roomID: nil
                    )
                    if !pass.receipts.isEmpty {
                        self?.applySchedulerResults(pass.receipts, roomIDByDeliveryID: pass.rooms)
                        NotificationCenter.default.post(name: .agentGroupChatRoomsDidChange, object: nil)
                    }
                } catch is CancellationError {
                    // Another visible surface may already own the account drain. Its durable
                    // changes will refresh this conversation; cancellation is not a room error.
                } catch {
                    self?.errorMessage = error.localizedDescription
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
                do {
                    let pass = try await AgentChatSchedulerPass.run(
                        scheduler: scheduler, service: service, owner: ownerUserID, roomID: conversationID
                    )
                    if !pass.receipts.isEmpty {
                        self?.applySchedulerResults(pass.receipts, roomIDByDeliveryID: pass.rooms)
                        NotificationCenter.default.post(name: .agentGroupChatRoomsDidChange, object: nil)
                    }
                } catch is CancellationError {
                    break
                } catch {
                    self?.errorMessage = error.localizedDescription
                }
            } while self?.communicationSchedulerNeedsAnotherPass == true && !Task.isCancelled
            self?.communicationSchedulerTask = nil
            await self?.refreshRoomWork()
        }
    }

    func dismissError() {
        errorMessage = nil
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
