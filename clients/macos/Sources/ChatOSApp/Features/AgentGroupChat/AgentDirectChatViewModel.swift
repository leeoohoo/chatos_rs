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
    @Published private(set) var availableProjects: [LocalProjectRecord] = []
    @Published private(set) var selectedProjectIDs: Set<String> = []
    let composerState = AgentChatComposerState()
    @Published private(set) var attachmentThumbnailsByID: [String: AgentMessageAttachmentThumbnail] = [:]
    var isLoading: Bool { loadTask != nil }
    @Published private(set) var hasCompletedInitialLoad = false
    @Published private(set) var isLoadingOlderMessages = false
    @Published private(set) var hasOlderMessages = false
    @Published private(set) var isSending = false
    @Published var executionState: DirectRoomExecutionState = .active
    @Published var changingPause = false
    @Published var roomWork: DirectRoomWork?
    @Published var pauseCheckFailed = false
    let pauseService: NativeLocalAgentDirectProjectTasks?
    @Published private(set) var isInitialTimelineReady = false
    @Published private(set) var proposalActionIDs: Set<String> = []
    @Published var errorMessage: String?
    @Published private(set) var schedulerIssue: AgentSchedulerIssue?
    @Published private(set) var scrollToLatestRequest = 0

    let ownerUserID: String
    let conversationID: String
    private let service: NativeAgentGroupChatService
    private let scheduler: LocalAgentGroupChatScheduler
    private let builderService: LocalAgentBuilderService
    private let projectsService: NativeLocalProjectsService
    private var openedStore: PostgresAgentGroupChatStore?
    private var schedulerTask: Task<Void, Never>?
    private var schedulerNeedsAnotherPass = false
    private var communicationSchedulerTask: Task<Void, Never>?
    private var communicationSchedulerNeedsAnotherPass = false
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
        let items = messages.map(AgentDirectTimelineItem.message)
            + pendingAgentProposals.map(AgentDirectTimelineItem.agentProposal)
            + pendingTeamProposals.map(AgentDirectTimelineItem.teamProposal)
            + pendingMembershipProposals.map(AgentDirectTimelineItem.membershipProposal)
        timelineItems = AgentDirectTimelineItem.timeline(items)
    }

    func displayName(for message: ProjectAgentMessage) -> String {
        switch message.senderKind {
        case .human: "你"
        case .system: "系统"
        case .agent: profilesByID[message.senderID]?.draft.name ?? "Agent"
        }
    }

    func activate() async {
        startChangeObservation()
        await load()
        startScheduler()
    }

    private func startChangeObservation() {
        guard changeObservationTask == nil else { return }
        let service = service
        let ownerUserID = ownerUserID
        let conversationID = conversationID
        changeObservationTask = Task { [weak self] in
            let changes = await service.changes(
                ownerUserID: ownerUserID,
                roomID: conversationID
            )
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
            async let loadedAgents = store.listAgents(
                ownerUserID: ownerUserID,
                includeArchived: false
            )
            async let loadedMessages = store.pageRecentMessages(
                ownerUserID: ownerUserID,
                roomID: conversationID,
                beforeMessageID: nil,
                limit: messagePageSize,
                excludingTaskReceipts: true
            )
            guard let conversation = try await loadedConversation,
                  conversation.conversationKind.isDirect else {
                throw AgentGroupChatError.notFound
            }
            let messagePage = try await loadedMessages
            let profiles = try await loadedAgents
            try await reconcilePersistedSchedulerIssue(store: store)
            if self.conversation != conversation { self.conversation = conversation }
            await refreshRoomWork()
            if agents != profiles { agents = profiles }
            if messages.isEmpty, hasOlderMessages != messagePage.hasMore {
                hasOlderMessages = messagePage.hasMore
            }
            let timeline = mergeMessages(messages, with: messagePage.messages)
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
                    if !self.isInitialTimelineReady { self.isInitialTimelineReady = true }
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
                var nextAttachmentThumbnails = retainedAttachmentThumbnails
                nextAttachmentThumbnails.merge(try await loadedAttachmentThumbnails) { _, new in new }
                guard !Task.isCancelled, let self else { return }
                if self.attachmentThumbnailsByID != nextAttachmentThumbnails { self.attachmentThumbnailsByID = nextAttachmentThumbnails }
                if self.pendingTeamProposals != teamProposals { self.pendingTeamProposals = teamProposals }
                if self.pendingAgentProposals != agentProposals { self.pendingAgentProposals = agentProposals }
                if self.pendingMembershipProposals != membershipProposals { self.pendingMembershipProposals = membershipProposals }
                if self.teams != rooms { self.teams = rooms }
                if !self.isInitialTimelineReady { self.isInitialTimelineReady = true }
                self.supplementaryLoadTask = nil
            } catch {
                guard !Task.isCancelled, let self else { return }
                self.errorMessage = error.localizedDescription
                // Messages are already available. A supplementary-card failure must not leave
                // the transcript waiting forever before it performs its initial positioning.
                if !self.isInitialTimelineReady { self.isInitialTimelineReady = true }
                self.supplementaryLoadTask = nil
            }
        }
    }

    private func reconcilePersistedSchedulerIssue(
        store: PostgresAgentGroupChatStore
    ) async throws {
        guard let issue = schedulerIssue else { return }
        let delivery = try await store.delivery(ownerUserID: ownerUserID, deliveryID: issue.deliveryID)
        guard schedulerIssue == issue else { return }
        guard let delivery, delivery.roomID == conversationID else {
            schedulerIssue = nil
            return
        }
        switch delivery.status {
        case .completed, .cancelled:
            schedulerIssue = nil
        case .failed where issue.automaticallyRetrying:
            schedulerIssue = .init(.init(
                deliveryID: delivery.id, agentID: delivery.targetAgentID,
                outcome: .failed, detail: delivery.lastError
            ))
        default:
            break
        }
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

    nonisolated private static func loadSchedulerRoomIDs(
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

    @discardableResult
    func loadOlderMessages() async -> String? {
        guard !isLoadingOlderMessages,
              hasOlderMessages,
              let firstMessageID = messages.first?.id else { return nil }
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
            messages = mergeMessages(messages, with: page.messages)
            hasOlderMessages = page.hasMore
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

    private var projectSelectionKey: String {
        "agent-direct-project-selection.\(ownerUserID).\(conversationID)"
    }

    var selectedProjectNames: [String] {
        availableProjects.filter { selectedProjectIDs.contains($0.id) }.map { $0.draft.name }
    }

    func refreshProjectOptions() async {
        do {
            let registry = try await projectsService.registry()
            availableProjects = try await registry.list(ownerUserID: ownerUserID)
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func toggleSelectedProject(_ id: String) {
        if selectedProjectIDs.remove(id) == nil {
            guard selectedProjectIDs.count < 32 else { return }
            selectedProjectIDs.insert(id)
        }
        saveProjectSelection()
    }

    func clearProjectSelection() {
        selectedProjectIDs = []
        saveProjectSelection()
    }

    private func saveProjectSelection() {
        UserDefaults.standard.set(selectedProjectIDs.sorted(), forKey: projectSelectionKey)
    }

    private func selectedProjectsForSend(_ ids: Set<String>) async throws -> [ProjectAgentMessageProject] {
        guard !ids.isEmpty else { return [] }
        let registry = try await projectsService.registry()
        let projects = try await registry.list(ownerUserID: ownerUserID)
            .filter { ids.contains($0.id) }
        guard projects.count == ids.count else { throw ProjectRegistryError.notFound }
        return projects.map { .init(id: $0.id, name: $0.draft.name) }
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
        guard isHumanDirect, canSubmit, !isSending else { return }
        let content = draftMessage.trimmingCharacters(in: .whitespacesAndNewlines)
        let outgoingAttachments = attachments
        let projectIDs = selectedProjectIDs
        guard !content.isEmpty || !outgoingAttachments.isEmpty else { return }
        errorMessage = nil
        isSending = true
        defer { isSending = false }
        do {
            let store = try await resolveStore()
            let selectedProjects = try await selectedProjectsForSend(projectIDs)
            try await prepareDirectSend()
            let post = try await store.postMessage(
                ownerUserID: ownerUserID,
                roomID: conversationID,
                draft: .init(
                    senderKind: .human,
                    senderID: ownerUserID,
                    content: content,
                    attachments: outgoingAttachments.map(ProjectAgentMessageAttachmentDraft.init),
                    selectedProjects: selectedProjects
                ),
                limits: .init()
            )
            draftMessage = ""
            attachments = []
            attachmentError = nil
            await load()
            scrollToLatestRequest &+= 1
            if !post.deliveries.isEmpty { startScheduler() }
        } catch is DirectRoomPausedError {
            await refreshRoomWork()
        } catch {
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

    private func mergeMessages(
        _ current: [ProjectAgentMessage],
        with incoming: [ProjectAgentMessage]
    ) -> [ProjectAgentMessage] {
        // Most room changes do not alter the visible page. Avoid rebuilding
        // and sorting all the older pages the user has already loaded.
        if current.suffix(incoming.count).elementsEqual(incoming) { return current }
        var byID = Dictionary(uniqueKeysWithValues: current.map { ($0.id, $0) })
        for message in incoming {
            byID[message.id] = message
        }
        return byID.values.sorted {
            ($0.createdAtUnixMs, $0.id) < ($1.createdAtUnixMs, $1.id)
        }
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
                    let roomIDs = try await Self.loadSchedulerRoomIDs(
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
                    let roomIDs = try await Self.loadSchedulerRoomIDs(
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
