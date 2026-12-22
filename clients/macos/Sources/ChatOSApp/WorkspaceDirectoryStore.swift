import ChatOSConnector
import ChatOSCore
import Combine
import Foundation
import Observation

/// Owns the account-scoped registry and its remote enrichment. Navigation
/// stays in AppModel and runs only after a current snapshot is accepted.
@MainActor
@Observable
final class WorkspaceDirectoryStore {
    private let workspaceLoad = AccountLoadCoordinator(WorkspaceLoadState())
    private var account: WorkspaceResourceStore.Account?
    private let projectChanges = CurrentValueSubject<[ResourceItem], Never>([])
    private let contactChanges = CurrentValueSubject<[ResourceItem], Never>([])
    var projectsPublisher: AnyPublisher<[ResourceItem], Never> { projectChanges.eraseToAnyPublisher() }
    var contactsPublisher: AnyPublisher<[ResourceItem], Never> { contactChanges.eraseToAnyPublisher() }

    private(set) var contacts: [ResourceItem] = [] {
        didSet { contactChanges.send(contacts) }
    }
    private(set) var projects: [ResourceItem] = [] {
        didSet { projectChanges.send(projects) }
    }
    private(set) var workspaceProjects: [WorkspaceProject] = []
    private(set) var workspaceContacts: [WorkspaceContact] = []
    private(set) var workspaceConversations: [WorkspaceConversation] = []
    private(set) var isWorkspaceLoading = false
    private(set) var workspaceError: String?

    func bind(_ next: WorkspaceResourceStore.Account?) {
        stop()
        defer { account = next }
        guard next?.ownerUserID != account?.ownerUserID else { return }
        workspaceProjects = []
        workspaceContacts = []
        workspaceConversations = []
        contacts = []
        projects = []
    }

    func clearError() { workspaceError = nil }

    func stop() {
        workspaceLoad.stop()
        isWorkspaceLoading = false
        workspaceError = nil
    }

    func register(_ project: WorkspaceProject, contactName: String?) {
        if let index = workspaceProjects.firstIndex(where: { $0.id == project.id }) {
            workspaceProjects[index] = project
        } else {
            workspaceProjects.append(project)
        }
        let resource = ResourceItem(
            id: project.id,
            title: project.name,
            subtitle: project.displayRootPath ?? project.rootPath,
            conversationID: project.latestConversationID,
            contactName: contactName
        )
        if let index = projects.firstIndex(where: { $0.id == project.id }) {
            projects[index] = resource
        } else {
            projects.append(resource)
            projects.sort { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
        }
    }

    func removeProject(_ id: String) -> Set<String> {
        // A workspace refresh may already be in flight. Invalidate it so an
        // older response cannot resurrect the project after deletion.
        stop()

        let conversationIDs = Set(
            workspaceProjects
                .filter { $0.id == id }
                .compactMap(\.latestConversationID)
        )
        workspaceProjects.removeAll { $0.id == id }
        projects.removeAll { $0.id == id }
        return conversationIDs
    }

    func attach(_ conversationID: String, projectID: String, contactName: String) {
        if let index = workspaceProjects.firstIndex(where: { $0.id == projectID }) {
            workspaceProjects[index].latestConversationID = conversationID
        }
        if let index = projects.firstIndex(where: { $0.id == projectID }) {
            let existing = projects[index]
            projects[index] = ResourceItem(
                id: existing.id,
                title: existing.title,
                subtitle: existing.subtitle,
                conversationID: conversationID,
                contactName: contactName
            )
        }
    }

    func refresh(
        localProjectsService: NativeLocalProjectsService,
        workspaceService: NativeLocalAgentWorkspaceService?,
        projectRunService: NativeProjectRunService,
        canRefreshRemote: @escaping @MainActor (String) -> Bool,
        onApply: @escaping @MainActor () -> Void
    ) {
        guard let account else { return }
        let ownerUserID = account.ownerUserID
        isWorkspaceLoading = true
        workspaceError = nil
        workspaceLoad.load(ownerUserID: ownerUserID, accountGeneration: account.generation) { [weak self] token in
            guard let workspaceService else {
                throw LocalConnectorCompanionResourceError.unavailable
            }
            let registry = try await localProjectsService.registry()
            try Task.checkCancellation()
            let loader = try ClientOwnedWorkspaceLoader(registry: registry, remote: workspaceService, ownerUserID: ownerUserID)
            // Publish the Postgres registry before asking the Connector actor for pairing
            // metadata. Its network connection or reconnect work must never block the
            // client-owned project list.
            let local = try await loader.loadLocal(deviceID: nil)
            try Task.checkCancellation()
            // This first registry-only snapshot intentionally has no device metadata yet.
            // Keep any values already resolved by project creation or a previous refresh so
            // the UI does not briefly lose its directory/conversation while pairing loads.
            guard let localSnapshot = self?.prepareLocalWorkspaceSnapshot(
                local,
                token: token
            ) else { return }
            await projectRunService.updateProjects(localSnapshot.projects)
            try Task.checkCancellation()
            guard self?.applyWorkspaceSnapshot(localSnapshot, token: token) == true else { return }
            onApply()
            guard self?.workspaceLoadAccepts(token) == true, canRefreshRemote(ownerUserID) else { return }
            let deviceID = try? await localProjectsService.deviceID(ownerUserID: ownerUserID)
            try Task.checkCancellation()
            guard self?.workspaceLoadAccepts(token) == true else { return }
            // Never hide durable projects behind filesystem/grant repair. A stale or
            // unavailable workspace can make path reauthorization slow, while the registry
            // itself remains immediately useful for navigation and project management.
            try? await localProjectsService.repairRootWorkspaceBindings(ownerUserID: ownerUserID)
            try Task.checkCancellation()
            guard self?.workspaceLoadAccepts(token) == true else { return }
            let result = try await loader.refresh(deviceID: deviceID)
            try Task.checkCancellation()
            guard let snapshot = self?.prepareRemoteWorkspaceSnapshot(
                result.snapshot,
                preservingRelations: result.remoteError != nil,
                token: token
            ) else { return }
            await projectRunService.updateProjects(snapshot.projects)
            try Task.checkCancellation()
            guard self?.applyWorkspaceSnapshot(snapshot, token: token) == true else { return }
            self?.workspaceError = result.remoteError
            onApply()
        } completion: { [weak self] result in
            if case let .failure(error) = result, !(error is CancellationError) {
                self?.workspaceError = error.localizedDescription
            }
            self?.isWorkspaceLoading = false
        }
    }

    private func workspaceLoadAccepts(_ token: WorkspaceLoadToken) -> Bool {
        workspaceLoad.accepts(
            token,
            ownerUserID: account?.ownerUserID,
            accountGeneration: account?.generation ?? 0
        )
    }

    private func prepareLocalWorkspaceSnapshot(
        _ snapshot: WorkspaceSnapshot,
        token: WorkspaceLoadToken
    ) -> WorkspaceSnapshot? {
        guard workspaceLoadAccepts(token) else { return nil }
        var snapshot = snapshot
        snapshot.preserveUnavailableProjectMetadata(from: workspaceProjects)
        snapshot.contacts = workspaceContacts
        snapshot.conversations = workspaceConversations
        return snapshot
    }

    private func prepareRemoteWorkspaceSnapshot(
        _ snapshot: WorkspaceSnapshot,
        preservingRelations: Bool,
        token: WorkspaceLoadToken
    ) -> WorkspaceSnapshot? {
        guard workspaceLoadAccepts(token) else { return nil }
        guard preservingRelations else { return snapshot }
        var snapshot = snapshot
        snapshot.contacts = workspaceContacts
        snapshot.conversations = workspaceConversations
        return snapshot
    }

    @discardableResult
    private func applyWorkspaceSnapshot(
        _ snapshot: WorkspaceSnapshot,
        token: WorkspaceLoadToken
    ) -> Bool {
        guard workspaceLoadAccepts(token) else { return false }
        workspaceProjects = snapshot.projects
        workspaceContacts = snapshot.contacts
        workspaceConversations = snapshot.conversations
        let resources = WorkspaceResourceResolver.resolve(snapshot)
        contacts = resources.contacts
        projects = resources.projects
        return true
    }
}
