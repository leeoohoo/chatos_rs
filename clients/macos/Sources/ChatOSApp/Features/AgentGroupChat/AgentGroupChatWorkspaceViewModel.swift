import ChatOSAgentRuntime
import ChatOSConnector
import ChatOSCore
import Foundation

struct AgentWorkspaceRefreshPlan: Equatable {
    private(set) var reloadWorkspace = false
    private(set) var reloadTriggerRuns = false
    private(set) var updatedRunIDs: Set<UUID> = []

    mutating func record(_ change: NativeAgentGroupChatChange) {
        switch change.kind {
        case .deliveryClaimed, .runUpdated:
            if let runID = change.runID {
                updatedRunIDs.insert(runID)
            } else {
                reloadTriggerRuns = true
            }
        case .roomUpdated:
            reloadWorkspace = true
            reloadTriggerRuns = true
        }
    }

    mutating func take() -> Self {
        let plan = self
        self = .init()
        return plan
    }
}

@MainActor
final class AgentGroupChatWorkspaceViewModel: ObservableObject {
    struct TriggerRunPresentation: Identifiable {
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
    @Published private(set) var isLoading = false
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
    private var changeObservationTask: Task<Void, Never>?
    private var changeRefreshCoalescer: AgentChangeRefreshCoalescer?
    private var pendingRefreshPlan = AgentWorkspaceRefreshPlan()
    private var triggerRunsReloadRequested = false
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
        startChangeObservation()
        guard !hasLoadedInitialSnapshot else { return }
        await load()
    }

    private func startChangeObservation() {
        guard changeObservationTask == nil else { return }
        let service = service
        let ownerUserID = ownerUserID
        let refreshCoalescer = AgentChangeRefreshCoalescer { [weak self] in
            await self?.refreshPendingChanges()
        }
        changeRefreshCoalescer = refreshCoalescer
        changeObservationTask = Task { [weak self] in
            let changes = await service.changes(ownerUserID: ownerUserID)
            defer { refreshCoalescer.cancel() }
            for await change in changes {
                guard !Task.isCancelled else { break }
                guard change.kind == .roomUpdated
                        || change.kind == .deliveryClaimed
                        || change.kind == .runUpdated else {
                    continue
                }
                if change.kind != .roomUpdated,
                   let changedAgentID = change.agentID,
                   changedAgentID != self?.selectedAgentID {
                    continue
                }
                self?.pendingRefreshPlan.record(change)
                refreshCoalescer.signal()
            }
        }
    }

    private func refreshPendingChanges() async {
        guard !isLoading, !isLoadingTriggerRuns else {
            changeRefreshCoalescer?.signal()
            return
        }
        let plan = pendingRefreshPlan.take()
        if plan.reloadWorkspace {
            await load()
        }
        if plan.reloadTriggerRuns {
            await loadTriggerRuns()
        } else if !plan.updatedRunIDs.isEmpty {
            await refreshTriggerRuns(plan.updatedRunIDs)
        }
    }

    func load() async {
        guard !isLoading else { return }
        isLoading = true
        defer { isLoading = false }
        do {
            let store = try await resolveStore()
            let rooms = try await store.listRooms(ownerUserID: ownerUserID)
            let directConversations = try await store.listDirectConversations(
                ownerUserID: ownerUserID,
                includeArchived: false
            )
            let agents = try await store.listAgents(ownerUserID: ownerUserID, includeArchived: false)
            self.rooms = rooms
            self.directConversations = directConversations
            self.directory = try await store.agentDirectory(owner: ownerUserID)
            self.agents = agents
            hasLoadedInitialSnapshot = true
            if let selectedAgentID,
               !agents.contains(where: { $0.id == selectedAgentID }) {
                self.selectedAgentID = nil
                triggerRuns = []
                triggerRunDetailsByID = [:]
                requestedTriggerRunDetailIDs = []
            }
            if let selectedRoomID, rooms.contains(where: { $0.id == selectedRoomID }) {
                self.selectedRoomID = selectedRoomID
            } else {
                self.selectedRoomID = nil
            }
            // Passive room/delivery refreshes may arrive immediately after a run action reports
            // an error. Keep that error visible until the Human dismisses it or a later explicit
            // action succeeds; otherwise the SwiftUI alert closes itself before it can be read.
        } catch {
            errorMessage = error.localizedDescription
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
            let store = try await resolveStore()
            let conversation = try await store.openHumanAgentDirect(
                ownerUserID: ownerUserID,
                agentID: agent.id
            )
            directConversations = try await store.listDirectConversations(
                ownerUserID: ownerUserID,
                includeArchived: false
            )
            errorMessage = nil
            return conversation
        } catch {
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
            await load()
            errorMessage = nil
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
        if selectedAgentID != agentID {
            triggerRunDetailsByID = [:]
            requestedTriggerRunDetailIDs = []
            triggerRuns = []
        }
        selectedAgentID = agentID
        await loadTriggerRuns()
    }

    func loadTriggerRuns() async {
        guard selectedAgentID != nil else { return }
        if isLoadingTriggerRuns {
            triggerRunsReloadRequested = true
            return
        }
        isLoadingTriggerRuns = true
        defer { isLoadingTriggerRuns = false }
        repeat {
            triggerRunsReloadRequested = false
            guard let selectedAgentID else { return }
            do {
                let store = try await resolveStore()
                let summaries = try await store.listAgentRunHistorySummaries(
                    ownerUserID: ownerUserID,
                    agentID: selectedAgentID,
                    limit: 100
                )
                let deliveriesByID = try await store.deliveries(
                    ownerUserID: ownerUserID,
                    deliveryIDs: summaries.map(\.deliveryID)
                )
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
                guard self.selectedAgentID == selectedAgentID else { continue }
                triggerRuns = presentations
                let summariesByID = Dictionary(uniqueKeysWithValues: summaries.map { ($0.id, $0) })
                triggerRunDetailsByID = triggerRunDetailsByID.filter { runID, details in
                    summariesByID[runID]?.updatedAtUnixMs == details.run.updatedAtUnixMs
                }
            } catch {
                errorMessage = error.localizedDescription
            }
        } while triggerRunsReloadRequested
    }

    private func refreshTriggerRuns(_ runIDs: Set<UUID>) async {
        guard let selectedAgentID else { return }
        do {
            let store = try await resolveStore()
            let roomsByID = Dictionary(uniqueKeysWithValues:
                (rooms + directConversations).map { ($0.id, $0) }
            )
            for runID in runIDs.sorted(by: { $0.uuidString < $1.uuidString }) {
                guard self.selectedAgentID == selectedAgentID,
                      let run = try await store.run(ownerUserID: ownerUserID, runID: runID),
                      run.context.agentID == selectedAgentID,
                      let delivery = try await store.delivery(
                          ownerUserID: ownerUserID,
                          deliveryID: run.context.deliveryID
                      ) else { continue }
                let summary = LocalAgentRunHistorySummary(
                    run: run,
                    triggerKind: delivery.triggerKind
                )
                let presentation = TriggerRunPresentation(
                    summary: summary,
                    delivery: delivery,
                    room: roomsByID[summary.roomID]
                )
                if let index = triggerRuns.firstIndex(where: { $0.id == runID }) {
                    triggerRuns[index] = presentation
                } else {
                    triggerRuns.append(presentation)
                }
                if triggerRunDetailsByID[runID]?.run.updatedAtUnixMs
                    != summary.updatedAtUnixMs {
                    triggerRunDetailsByID.removeValue(forKey: runID)
                }
            }
            triggerRuns.sort {
                if $0.summary.updatedAtUnixMs != $1.summary.updatedAtUnixMs {
                    return $0.summary.updatedAtUnixMs > $1.summary.updatedAtUnixMs
                }
                return $0.id.uuidString > $1.id.uuidString
            }
            if triggerRuns.count > 100 {
                let removedIDs = Set(triggerRuns.dropFirst(100).map(\.id))
                triggerRuns.removeSubrange(100...)
                for runID in removedIDs {
                    triggerRunDetailsByID.removeValue(forKey: runID)
                    requestedTriggerRunDetailIDs.remove(runID)
                }
            }
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func loadTriggerRunDetails(_ runID: UUID) async {
        requestedTriggerRunDetailIDs.insert(runID)
        guard triggerRunDetailsByID[runID] == nil,
              let summary = triggerRuns.first(where: { $0.id == runID })?.summary,
              selectedAgentID == summary.agentID else { return }
        guard loadingTriggerRunDetailIDs.insert(runID).inserted else { return }
        defer { loadingTriggerRunDetailIDs.remove(runID) }
        do {
            let store = try await resolveStore()
            guard let run = try await store.run(ownerUserID: ownerUserID, runID: runID),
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
            guard requestedTriggerRunDetailIDs.contains(runID),
                  selectedAgentID == summary.agentID else { return }
            triggerRunDetailsByID[runID] = TriggerRunDetails(
                run: run,
                triggerMessage: message
            )
        } catch {
            guard selectedAgentID == summary.agentID else { return }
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

    func createRoom(
        projectID: String, name: String, goal: String, projectManagerAgentID: String? = nil, deliveryModelID: String? = nil,
        requestKey: String = UUID().uuidString.lowercased(), reuseArchived: Bool = false
    ) async -> Bool {
        guard !isCreating else { return false }
        isCreating = true
        defer { isCreating = false }
        do {
            let store = try await resolveStore()
            let draft = ProjectAgentRoomDraft(
                name: name.trimmingCharacters(in: .whitespacesAndNewlines),
                goal: goal.trimmingCharacters(in: .whitespacesAndNewlines)
            )
            let room: ProjectAgentRoom
            if let deliveryModelID {
                guard await refreshModelCatalog(reportErrors: true) else { return false }
                guard availableModels.contains(where: { $0.id == deliveryModelID }) else {
                    throw LocalAgentBuilderError.modelUnavailable
                }
                room = try await store.createDeliveryTeam(
                    ownerUserID: ownerUserID, projectID: projectID, draft: draft, modelConfigID: deliveryModelID,
                    requestKey: requestKey, reuseArchived: reuseArchived
                )
                await service.publishChange(.init(ownerUserID: ownerUserID, roomID: room.id, kind: .roomUpdated))
                await load()
            } else if let projectManagerAgentID {
                room = try await store.createManagedRoom(
                    ownerUserID: ownerUserID, projectID: projectID, draft: draft,
                    projectManagerAgentID: projectManagerAgentID
                )
            } else {
                room = try await store.createRoom(ownerUserID: ownerUserID, projectID: projectID, draft: draft)
            }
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

    private func resolveStore() async throws -> PostgresAgentGroupChatStore {
        if let openedStore { return openedStore }
        let store = try await service.store()
        openedStore = store
        return store
    }
}
