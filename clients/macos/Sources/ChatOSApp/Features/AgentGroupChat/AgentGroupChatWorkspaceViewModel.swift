import ChatOSAgentRuntime
import ChatOSConnector
import ChatOSCore
import Foundation

struct AgentWorkspaceRefreshPlan: Equatable {
    private(set) var reloadWorkspace = false
    private(set) var reloadTriggerRuns = false
    private(set) var updatedRunIDs: Set<UUID> = []

    mutating func record(_ change: NativeAgentGroupChatChange, refreshActivity: Bool = true) {
        if change.kind == .roomUpdated { reloadWorkspace = true }
        guard refreshActivity else { return }
        switch change.kind {
        case .deliveryClaimed, .runUpdated:
            if let runID = change.runID {
                updatedRunIDs.insert(runID)
            } else {
                reloadTriggerRuns = true
            }
        case .roomUpdated:
            reloadTriggerRuns = true
        }
    }

    mutating func clearActivity() {
        reloadTriggerRuns = false
        updatedRunIDs.removeAll()
    }

    mutating func take() -> Self {
        let plan = self
        self = .init()
        return plan
    }
}

@MainActor
final class AgentGroupChatWorkspaceViewModel: ObservableObject {
    struct TriggerRunPresentation: Identifiable, Equatable {
        var id: UUID { summary.id }
        let summary: LocalAgentRunHistorySummary
        let delivery: ProjectAgentDelivery?
        let room: ProjectAgentRoom?
    }

    struct TriggerRunDetails {
        let run: LocalAgentGroupChatRun
        let triggerMessage: ProjectAgentMessage?
    }

    @Published private(set) var rooms: [ProjectAgentRoom] = []
    @Published private(set) var directConversations: [ProjectAgentRoom] = []
    @Published private(set) var directory: [String: AgentDirectoryEntry] = [:]
    @Published private(set) var agents: [LocalAgentProfile] = []
    @Published private(set) var availableModels: [LocalAgentBuilderModelOption] = []
    @Published private(set) var modelCatalogStatus: AgentModelCatalogStatus = .notLoaded
    @Published private(set) var triggerRuns: [TriggerRunPresentation] = []
    @Published private(set) var triggerRunDetailsByID: [UUID: TriggerRunDetails] = [:]
    @Published private(set) var selectedAgentID: String?
    @Published private(set) var isLoadingTriggerRuns = false
    @Published private(set) var runActionDeliveryIDs: Set<String> = []
    @Published private(set) var deletingAgentIDs: Set<String> = []
    @Published var selectedRoomID: String?
    private let directoryLoader = AgentChatSnapshotLoader()
    @Published private(set) var isCreating = false
    @Published private(set) var isSavingAgent = false
    @Published private(set) var hasLoadedInitialSnapshot = false
    @Published var errorMessage: String?

    var promptLanguage: ChatOSLanguage { .promptLanguage(for: ownerUserID) }
    private let ownerUserID: String
    private let service: NativeAgentGroupChatService
    private let scheduler: LocalAgentGroupChatScheduler
    private let builderService: LocalAgentBuilderService
    private var openedStore: PostgresAgentGroupChatStore?
    private var modelLoadTask: Task<LocalAgentBuilderResources, Error>?
    private let loadModelResources: @Sendable () async throws -> LocalAgentBuilderResources
    private var profileSnapshot: AgentProfileSnapshot?
    private var changeObservationTask: Task<Void, Never>?
    private var changeRefreshCoalescer: AgentChangeRefreshCoalescer?
    private var pendingRefreshPlan = AgentWorkspaceRefreshPlan()
    private var observationRevision = 0
    private var readingTriggerRuns = false
    private var triggerRunsReloadRequested = false
    private var activityRevision = 0
    private var requestedTriggerRunDetailIDs: Set<UUID> = []
    private var loadingTriggerRunDetailIDs: Set<UUID> = []

    init(
        ownerUserID: String,
        service: NativeAgentGroupChatService,
        scheduler: LocalAgentGroupChatScheduler,
        builderService: LocalAgentBuilderService,
        loadModelResources: (@Sendable () async throws -> LocalAgentBuilderResources)? = nil
    ) {
        self.ownerUserID = ownerUserID
        self.service = service
        self.scheduler = scheduler
        self.builderService = builderService
        self.loadModelResources = loadModelResources ?? {
            try await builderService.loadResources(ownerUserID: ownerUserID, refresh: true)
        }
    }

    deinit {
        changeObservationTask?.cancel()
        modelLoadTask?.cancel()
    }

    func activate() async {
        guard !Task.isCancelled else { return }
        let revision = observationRevision
        let resuming = changeObservationTask == nil
        await startChangeObservation()
        guard !Task.isCancelled, revision == observationRevision,
              resuming || !hasLoadedInitialSnapshot else { return }
        await load()
    }

    // The account retains this model when a different module is visible.
    // Re-read the directory on return to include changes missed while away.
    func deactivate() {
        observationRevision &+= 1
        changeObservationTask?.cancel()
        changeObservationTask = nil
        changeRefreshCoalescer?.cancel()
        changeRefreshCoalescer = nil
        pendingRefreshPlan = .init()
        directoryLoader.cancel()
        if let selectedAgentID { closeActivity(for: selectedAgentID) }
    }

    private func startChangeObservation() async {
        guard changeObservationTask == nil else { return }
        let revision = observationRevision
        let changes = await service.changes(ownerUserID: ownerUserID)
        guard !Task.isCancelled, revision == observationRevision, changeObservationTask == nil else { return }
        let refreshCoalescer = AgentChangeRefreshCoalescer { [weak self] in
            await self?.refreshPendingChanges()
        }
        changeRefreshCoalescer = refreshCoalescer
        changeObservationTask = Task { [weak self] in
            defer { refreshCoalescer.cancel() }
            for await change in changes {
                guard !Task.isCancelled, let self else { break }
                let affectsActivity = selectedAgentID != nil && (
                    change.requiresFullRefresh || change.agentID == nil || change.agentID == selectedAgentID
                    || (change.kind == .roomUpdated && triggerRuns.contains { $0.summary.roomID == change.roomID })
                )
                guard change.kind == .roomUpdated || affectsActivity else { continue }
                pendingRefreshPlan.record(change, refreshActivity: affectsActivity)
                refreshCoalescer.signal()
            }
        }
    }

    private func refreshPendingChanges() async {
        guard !directoryLoader.isLoading, !readingTriggerRuns else {
            changeRefreshCoalescer?.signal()
            return
        }
        let plan = pendingRefreshPlan.take()
        let revision = activityRevision
        if plan.reloadWorkspace {
            await load()
        }
        guard !Task.isCancelled, revision == activityRevision else { return }
        if plan.reloadTriggerRuns {
            await loadTriggerRuns(showLoading: false)
        } else if !plan.updatedRunIDs.isEmpty {
            await refreshTriggerRuns(plan.updatedRunIDs)
        }
    }

    func load() async {
        await directoryLoader.load { await self.readDirectory() }
    }

    private func readDirectory() async {
        do {
            let store = try await resolveStore()
            try Task.checkCancellation()
            let rooms = try await store.listRooms(ownerUserID: ownerUserID)
            try Task.checkCancellation()
            let directConversations = try await store.listDirectConversations(
                ownerUserID: ownerUserID,
                includeArchived: false
            )
            try Task.checkCancellation()
            let snapshot = try await store.profileSnapshot(ownerUserID: ownerUserID, previous: profileSnapshot)
            try Task.checkCancellation()
            let agents = snapshot.profiles
            let directory = try await store.agentDirectory(owner: ownerUserID)
            try Task.checkCancellation()
            profileSnapshot = snapshot
            if self.rooms != rooms { self.rooms = rooms }
            if self.directConversations != directConversations { self.directConversations = directConversations }
            if self.directory != directory { self.directory = directory }
            if self.agents != agents { self.agents = agents }
            if !hasLoadedInitialSnapshot { hasLoadedInitialSnapshot = true }
            if let selectedAgentID,
               !agents.contains(where: { $0.id == selectedAgentID }) {
                closeActivity(for: selectedAgentID)
            }
            if let selectedRoomID, !rooms.contains(where: { $0.id == selectedRoomID }) {
                self.selectedRoomID = nil
            }
            // Passive room/delivery refreshes may arrive immediately after a run action reports
            // an error. Keep that error visible until the Human dismisses it or a later explicit
            // action succeeds; otherwise the SwiftUI alert closes itself before it can be read.
        } catch {
            if !Task.isCancelled { errorMessage = error.localizedDescription }
        }
    }

    func prepareAgentEditor() async -> Bool {
        await refreshModelCatalog(reportErrors: true)
    }

    func loadModelCatalogIfNeeded() async {
        guard modelCatalogStatus == .notLoaded else { return }
        _ = await refreshModelCatalog(reportErrors: false)
    }

    func refreshModelCatalog(reportErrors: Bool) async -> Bool {
        let task: Task<LocalAgentBuilderResources, Error>
        if let modelLoadTask {
            task = modelLoadTask
        } else {
            let loadModelResources = loadModelResources
            let created = Task {
                try await loadModelResources()
            }
            modelLoadTask = created
            task = created
            // Revalidating one editor must not erase every card's confirmed model status.
            if modelCatalogStatus != .ready { modelCatalogStatus = .loading }
        }
        defer {
            modelLoadTask = nil
        }
        do {
            let resources = try await task.value
            if availableModels != resources.models { availableModels = resources.models }
            if modelCatalogStatus != .ready { modelCatalogStatus = .ready }
            guard !availableModels.isEmpty else {
                if reportErrors {
                    errorMessage = LocalAgentBuilderError.noAvailableModel.localizedDescription
                }
                return false
            }
            if reportErrors, errorMessage != nil { errorMessage = nil }
            return true
        } catch {
            if modelCatalogStatus != .failed { modelCatalogStatus = .failed }
            if reportErrors { errorMessage = error.localizedDescription }
            return false
        }
    }

    func saveAgent(
        existing: LocalAgentProfile?,
        name: String,
        avatarData: Data?,
        description: String,
        rolePrompt: String,
        modelConfigID: String,
        thinkingLevel: String?,
        canManageStaff: Bool,
        canAccessLocalProjects: Bool,
        canReadWriteComputerFiles: Bool? = nil,
        canReadNotes: Bool? = nil,
        canWriteNotes: Bool? = nil,
        heartbeatEnabled: Bool,
        heartbeatIntervalSeconds: Int,
        heartbeatPrompt: String
    ) async -> LocalAgentProfile? {
        guard !isSavingAgent else { return nil }
        isSavingAgent = true
        defer { isSavingAgent = false }
        guard await refreshModelCatalog(reportErrors: true) else { return nil }
        let modelConfigID = modelConfigID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let selectedModel = availableModels.first(where: { $0.id == modelConfigID }) else {
            errorMessage = LocalAgentBuilderError.modelUnavailable.localizedDescription
            return nil
        }
        let normalizedThinkingLevel = LocalAgentThinkingLevelCatalog.normalized(
            thinkingLevel,
            allowedValues: selectedModel.thinkingLevels
        )
        if let thinkingLevel = thinkingLevel?.trimmingCharacters(in: .whitespacesAndNewlines),
           !thinkingLevel.isEmpty, normalizedThinkingLevel == nil {
            errorMessage = AgentGroupChatError.invalidField("thinkingLevel").localizedDescription
            return nil
        }
        let permissions = LocalAgentPermission.normalized(
            preserving: existing?.draft.permissionIDs ?? [],
            canManageStaff: canManageStaff,
            canAccessLocalProjects: canAccessLocalProjects,
            canReadWriteComputerFiles: canReadWriteComputerFiles,
            canReadNotes: canReadNotes,
            canWriteNotes: canWriteNotes
        )
        let draft = LocalAgentProfileDraft(
            name: name.trimmingCharacters(in: .whitespacesAndNewlines),
            avatarData: avatarData,
            description: description.trimmingCharacters(in: .whitespacesAndNewlines),
            rolePrompt: rolePrompt.trimmingCharacters(in: .whitespacesAndNewlines),
            modelConfigID: modelConfigID,
            thinkingLevel: normalizedThinkingLevel,
            defaultPluginIDs: existing?.draft.defaultPluginIDs ?? [],
            defaultSkillIDs: existing?.draft.defaultSkillIDs ?? [],
            permissionIDs: permissions,
            heartbeatEnabled: heartbeatEnabled,
            heartbeatIntervalSeconds: heartbeatIntervalSeconds,
            heartbeatPrompt: heartbeatPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
        )
        do {
            let store = try await resolveStore()
            let profile: LocalAgentProfile
            if let existing {
                profile = try await store.updateAgentProfile(
                    ownerUserID: ownerUserID,
                    agentID: existing.id,
                    draft: draft
                )
            } else {
                profile = try await store.createAgent(ownerUserID: ownerUserID, draft: draft)
            }
            await load()
            if let room = directConversations.first(where: {
                $0.conversationKind == .humanAgentDirect && $0.defaultAgentID == profile.id
            }) {
                await service.publishChange(.init(
                    ownerUserID: ownerUserID, roomID: room.id, agentID: profile.id, kind: .roomUpdated
                ))
            }
            NotificationCenter.default.post(name: .agentHeartbeatConfigurationDidChange, object: nil)
            return profile
        } catch {
            errorMessage = error.localizedDescription
            return nil
        }
    }

    func openDirect(with agent: LocalAgentProfile) async -> ProjectAgentRoom? {
        do {
            try Task.checkCancellation()
            let store = try await resolveStore()
            try Task.checkCancellation()
            let conversation = try await store.openHumanAgentDirect(
                ownerUserID: ownerUserID,
                agentID: agent.id
            )
            let conversations = try await store.listDirectConversations(
                ownerUserID: ownerUserID,
                includeArchived: false
            )
            if directConversations != conversations { directConversations = conversations }
            guard !Task.isCancelled else { return nil }
            errorMessage = nil
            return conversation
        } catch {
            guard !Task.isCancelled else { return nil }
            errorMessage = error.localizedDescription
            return nil
        }
    }

    func deleteAgent(_ agent: LocalAgentProfile) async {
        guard deletingAgentIDs.insert(agent.id).inserted else { return }
        defer { deletingAgentIDs.remove(agent.id) }
        do {
            let store = try await resolveStore()
            _ = try await store.archiveAgent(
                ownerUserID: ownerUserID,
                agentID: agent.id,
                nowUnixMs: Int64(Date().timeIntervalSince1970 * 1_000)
            )
            errorMessage = nil
            for conversation in directConversations where conversation.defaultAgentID == agent.id {
                await discardDraft(roomID: conversation.id)
            }
            await load()
            NotificationCenter.default.post(
                name: .agentHeartbeatConfigurationDidChange,
                object: nil
            )
            NotificationCenter.default.post(name: .agentGroupChatRoomsDidChange, object: nil)
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func selectAgent(_ agentID: String) async {
        guard !Task.isCancelled else { return }
        if let previous = selectedAgentID, previous != agentID {
            closeActivity(for: previous)
        }
        if selectedAgentID != agentID { selectedAgentID = agentID }
        await loadTriggerRuns()
    }

    /// The workspace outlives individual tabs. Retire only the visible history
    /// request, including outstanding reads if this same agent is reopened.
    func closeActivity(for agentID: String) {
        guard selectedAgentID == agentID else { return }
        activityRevision &+= 1
        selectedAgentID = nil
        pendingRefreshPlan.clearActivity()
        readingTriggerRuns = false
        triggerRunsReloadRequested = false
        if isLoadingTriggerRuns { isLoadingTriggerRuns = false }
        if !triggerRuns.isEmpty { triggerRuns = [] }
        if !triggerRunDetailsByID.isEmpty { triggerRunDetailsByID = [:] }
        requestedTriggerRunDetailIDs.removeAll()
        loadingTriggerRunDetailIDs.removeAll()
    }

    func loadTriggerRuns(showLoading: Bool = true) async {
        guard !Task.isCancelled, let selectedAgentID else { return }
        if readingTriggerRuns {
            triggerRunsReloadRequested = true
            return
        }
        let revision = activityRevision
        readingTriggerRuns = true
        if showLoading { isLoadingTriggerRuns = true }
        defer {
            if revision == activityRevision {
                readingTriggerRuns = false
                if showLoading { isLoadingTriggerRuns = false }
            }
        }
        repeat {
            triggerRunsReloadRequested = false
            do {
                let store = try await resolveStore()
                guard !Task.isCancelled, revision == activityRevision else { return }
                let summaries = try await store.listAgentRunHistorySummaries(
                    ownerUserID: ownerUserID,
                    agentID: selectedAgentID,
                    limit: 100
                )
                guard !Task.isCancelled, revision == activityRevision else { return }
                let deliveriesByID = try await store.deliveries(
                    ownerUserID: ownerUserID,
                    deliveryIDs: summaries.map(\.deliveryID)
                )
                guard !Task.isCancelled, revision == activityRevision else { return }
                let roomsByID = Dictionary(uniqueKeysWithValues:
                    (rooms + directConversations).map { ($0.id, $0) }
                )
                let presentations = summaries.map { summary in
                    TriggerRunPresentation(
                        summary: summary,
                        delivery: deliveriesByID[summary.deliveryID],
                        room: roomsByID[summary.roomID]
                    )
                }
                applyTriggerRuns(presentations)
            } catch {
                guard !Task.isCancelled, revision == activityRevision else { return }
                errorMessage = error.localizedDescription
            }
        } while triggerRunsReloadRequested
    }

    private func applyTriggerRuns(_ presentations: [TriggerRunPresentation]) {
        guard triggerRuns != presentations else { return }
        let versions = Dictionary(uniqueKeysWithValues: presentations.map { ($0.id, $0.summary.updatedAtUnixMs) })
        let retained = triggerRunDetailsByID.filter { id, details in
            versions[id] == details.run.updatedAtUnixMs
        }
        requestedTriggerRunDetailIDs.formIntersection(versions.keys)
        if retained.count != triggerRunDetailsByID.count { triggerRunDetailsByID = retained }
        triggerRuns = presentations
    }

    private func refreshTriggerRuns(_ runIDs: Set<UUID>) async {
        guard let selectedAgentID else { return }
        let revision = activityRevision
        do {
            let store = try await resolveStore()
            let roomsByID = Dictionary(uniqueKeysWithValues:
                (rooms + directConversations).map { ($0.id, $0) }
            )
            var updates: [UUID: TriggerRunPresentation] = [:]
            for runID in runIDs.sorted(by: { $0.uuidString < $1.uuidString }) {
                guard !Task.isCancelled, revision == activityRevision else { return }
                guard let run = try await store.run(ownerUserID: ownerUserID, runID: runID),
                      revision == activityRevision,
                      run.context.agentID == selectedAgentID,
                      let delivery = try await store.delivery(
                          ownerUserID: ownerUserID,
                          deliveryID: run.context.deliveryID
                      ) else { continue }
                guard !Task.isCancelled, revision == activityRevision else { return }
                let summary = LocalAgentRunHistorySummary(
                    run: run,
                    triggerKind: delivery.triggerKind
                )
                updates[runID] = TriggerRunPresentation(
                    summary: summary,
                    delivery: delivery,
                    room: roomsByID[summary.roomID]
                )
            }
            guard !Task.isCancelled, revision == activityRevision, !updates.isEmpty else { return }
            // Merge against the latest rows after the reads. Publish the sorted
            // batch once, even if many checkpoints arrived in the same burst.
            var rows = Dictionary(uniqueKeysWithValues: triggerRuns.map { ($0.id, $0) })
            rows.merge(updates) { current, next in
                current.summary.updatedAtUnixMs > next.summary.updatedAtUnixMs ? current : next
            }
            let sorted = rows.values.sorted {
                if $0.summary.updatedAtUnixMs != $1.summary.updatedAtUnixMs {
                    return $0.summary.updatedAtUnixMs > $1.summary.updatedAtUnixMs
                }
                return $0.id.uuidString > $1.id.uuidString
            }
            applyTriggerRuns(Array(sorted.prefix(100)))
        } catch {
            guard !Task.isCancelled, revision == activityRevision else { return }
            errorMessage = error.localizedDescription
        }
    }

    func loadTriggerRunDetails(_ runID: UUID) async {
        guard !Task.isCancelled, triggerRunDetailsByID[runID] == nil,
              let summary = triggerRuns.first(where: { $0.id == runID })?.summary,
              selectedAgentID == summary.agentID else { return }
        let revision = activityRevision
        requestedTriggerRunDetailIDs.insert(runID)
        guard loadingTriggerRunDetailIDs.insert(runID).inserted else { return }
        defer { if revision == activityRevision { loadingTriggerRunDetailIDs.remove(runID) } }
        do {
            let store = try await resolveStore()
            guard revision == activityRevision else { return }
            guard let run = try await store.run(ownerUserID: ownerUserID, runID: runID),
                  revision == activityRevision,
                  run.context.agentID == summary.agentID,
                  run.context.roomID == summary.roomID,
                  let current = triggerRuns.first(where: { $0.id == runID })?.summary,
                  current.updatedAtUnixMs == run.updatedAtUnixMs,
                  requestedTriggerRunDetailIDs.contains(runID),
                  selectedAgentID == summary.agentID else { return }
            let message = try await store.messages(
                ownerUserID: ownerUserID,
                messageIDs: [summary.triggerMessageID]
            )[summary.triggerMessageID]
            guard revision == activityRevision, requestedTriggerRunDetailIDs.contains(runID),
                  selectedAgentID == summary.agentID else { return }
            triggerRunDetailsByID[runID] = TriggerRunDetails(
                run: run,
                triggerMessage: message
            )
        } catch {
            guard !Task.isCancelled, revision == activityRevision else { return }
            errorMessage = error.localizedDescription
        }
    }

    func releaseTriggerRunDetails(_ runID: UUID) {
        requestedTriggerRunDetailIDs.remove(runID)
        triggerRunDetailsByID.removeValue(forKey: runID)
    }

    func resumeRun(deliveryID: String, projectID: String) async {
        guard !runActionDeliveryIDs.contains(deliveryID) else { return }
        runActionDeliveryIDs = runActionDeliveryIDs.union([deliveryID])
        defer { runActionDeliveryIDs = runActionDeliveryIDs.subtracting([deliveryID]) }
        do {
            let result = try await scheduler.resumeDelivery(
                ownerUserID: ownerUserID,
                projectID: projectID,
                deliveryID: deliveryID
            )
            await loadTriggerRuns()
            if result.outcome != .completed {
                errorMessage = result.detail ?? "Agent Run 尚未完成。"
            }
        } catch {
            await loadTriggerRuns()
            errorMessage = error.localizedDescription
        }
    }

    func retryInterruptedRun(deliveryID: String, projectID: String) async {
        guard !runActionDeliveryIDs.contains(deliveryID) else { return }
        runActionDeliveryIDs = runActionDeliveryIDs.union([deliveryID])
        defer { runActionDeliveryIDs = runActionDeliveryIDs.subtracting([deliveryID]) }
        do {
            let result = try await scheduler.retryInterruptedDelivery(
                ownerUserID: ownerUserID,
                projectID: projectID,
                deliveryID: deliveryID
            )
            await loadTriggerRuns()
            if result.outcome != .completed {
                errorMessage = result.detail ?? "中断步骤尚未完成。"
            }
        } catch {
            await loadTriggerRuns()
            errorMessage = error.localizedDescription
        }
    }

    func abandonRun(deliveryID: String, projectID: String) async {
        guard runActionDeliveryIDs.insert(deliveryID).inserted else { return }
        defer { runActionDeliveryIDs.remove(deliveryID) }
        do {
            try await scheduler.abandonDelivery(
                ownerUserID: ownerUserID,
                projectID: projectID,
                deliveryID: deliveryID
            )
            await loadTriggerRuns()
        } catch {
            await loadTriggerRuns()
            errorMessage = error.localizedDescription
        }
    }

    func pin(_ agent: LocalAgentProfile) async {
        do {
            let store = try await resolveStore()
            try await store.pinAgent(owner: ownerUserID, id: agent.id, pinned: directory[agent.id]?.pinned != true)
            directory = try await store.agentDirectory(owner: ownerUserID)
        } catch { errorMessage = error.localizedDescription }
    }

    func agentLabel(_ agent: LocalAgentProfile) -> String {
        guard let name = directory[agent.id]?.affiliation, !name.isEmpty else { return agent.draft.name }
        return agent.draft.name + " · " + name
    }

    func createGroup(name: String, agentIDs: [String]) async -> Bool {
        guard !isCreating else { return false }
        isCreating = true
        defer { isCreating = false }
        do {
            let store = try await resolveStore()
            let room = try await store.createGroupChat(ownerUserID: ownerUserID, name: name, agentIDs: agentIDs)
            await service.publishChange(.init(ownerUserID: ownerUserID, roomID: room.id, kind: .roomUpdated))
            await load()
            rooms = try await store.listRooms(ownerUserID: ownerUserID)
            selectedRoomID = room.id
            errorMessage = nil
            return true
        } catch {
            errorMessage = error.localizedDescription
            return false
        }
    }

    func deleteRoom(_ room: ProjectAgentRoom) async -> Bool {
        do {
            let store = try await resolveStore()
            _ = try await store.archiveRoom(
                ownerUserID: ownerUserID,
                roomID: room.id,
                nowUnixMs: Int64(Date().timeIntervalSince1970 * 1_000)
            )
            rooms = try await store.listRooms(ownerUserID: ownerUserID)
            directory = try await store.agentDirectory(owner: ownerUserID)
            if selectedRoomID == room.id { selectedRoomID = nil }
            errorMessage = nil
            await discardDraft(roomID: room.id)
            await service.publishChange(.init(
                ownerUserID: ownerUserID,
                roomID: room.id,
                kind: .roomUpdated
            ))
            return true
        } catch {
            errorMessage = error.localizedDescription
            return false
        }
    }

    private func discardDraft(roomID: String) async {
        do {
            try await AgentChatComposerState.discard(root: service.composerDraftsURL, owner: ownerUserID, room: roomID)
        } catch {
            errorMessage = "会话已删除，但未能清理本地草稿。"
        }
    }

    private func resolveStore() async throws -> PostgresAgentGroupChatStore {
        if let openedStore { return openedStore }
        let store = try await service.store()
        openedStore = store
        return store
    }
}
