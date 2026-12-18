import ChatOSCore
import Foundation
import Observation

/// Lists and in-flight reads belong to one signed-in workspace. Navigation
/// and the lifetime of open terminals remain with AppModel.
@MainActor
@Observable
final class WorkspaceResourceStore {
    struct Account: Equatable {
        let ownerUserID: String
        let generation: UInt64
    }

    let directory = WorkspaceDirectoryStore()
    private(set) var generation: UInt64 = 0
    private(set) var account: Account?
    private(set) var remoteConnections: [RemoteConnection] = []
    private(set) var isRemoteConnectionsLoading = false
    private(set) var remoteConnectionsError: String?
    private(set) var pluginApplications: [LocalConnectorPluginApplication] = []
    private(set) var isPluginApplicationsLoading = false
    private(set) var pluginApplicationsError: String?

    private let remotes = AccountLoadCoordinator(RemoteConnectionsLoadState())
    private let applications = AccountLoadCoordinator(PluginApplicationsLoadState())
    private let capabilities = AccountLoadCoordinator(PluginApplicationsLoadState())
    private let listRemotes: @Sendable (String) async throws -> [RemoteConnection]
    private let listApplications: @Sendable (String) async throws -> [LocalConnectorPluginApplication]
    private let listCapabilities: @Sendable (String) async throws -> [ComposerCapabilityCandidate]
    private(set) var pluginCandidates: [ComposerCapabilityCandidate] = []
    private(set) var capabilityError: String?
    private enum CapabilityState { case unused, loading, loaded, retry }
    @ObservationIgnored private var capabilityState = CapabilityState.unused

    init(
        remotes: @escaping @Sendable (String) async throws -> [RemoteConnection],
        applications: @escaping @Sendable (String) async throws -> [LocalConnectorPluginApplication],
        capabilities: @escaping @Sendable (String) async throws -> [ComposerCapabilityCandidate]
    ) {
        listRemotes = remotes
        listApplications = applications
        listCapabilities = capabilities
    }

    func bindOwner(_ owner: String?) {
        bind(owner.map { Account(ownerUserID: $0, generation: generation &+ 1) })
    }

    func bind(_ next: Account?) {
        stop()
        generation = next?.generation ?? (generation &+ 1)
        directory.bind(next)
        if account?.ownerUserID != next?.ownerUserID {
            remoteConnections = []
            pluginApplications = []
            remoteConnectionsError = nil
            pluginApplicationsError = nil
            pluginCandidates = []
            capabilityError = nil
            capabilityState = .unused
        }
        account = next
    }

    func stop() {
        directory.stop()
        remotes.stop()
        applications.stop()
        capabilities.stop()
        if capabilityState == .loading { capabilityState = .retry }
        isRemoteConnectionsLoading = false
        isPluginApplicationsLoading = false
    }

    @discardableResult
    func refreshRemotes() -> Task<Void, Never>? {
        guard let account else { return nil }
        isRemoteConnectionsLoading = true
        remoteConnectionsError = nil
        return remotes.load(ownerUserID: account.ownerUserID, accountGeneration: account.generation) { [listRemotes] _ in
            try await listRemotes(account.ownerUserID)
        } completion: { [weak self] result in
            guard let self else { return }
            isRemoteConnectionsLoading = false
            switch result {
            case .success(let values):
                if remoteConnections != values { remoteConnections = values }
            case .failure(let error):
                if !(error is CancellationError) { remoteConnectionsError = error.localizedDescription }
            }
        }
    }

    @discardableResult
    func saveRemote(_ connection: RemoteConnection) -> Task<Void, Never>? {
        guard account != nil else { return nil }
        var updated = remoteConnections.filter { $0.id != connection.id }
        updated.append(connection)
        updated.sort { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        if remoteConnections != updated { remoteConnections = updated }
        // A read started before the save can omit this connection. Supersede
        // it with a fresh listing so other connections are still discovered.
        return isRemoteConnectionsLoading ? refreshRemotes() : nil
    }

    @discardableResult
    func removeRemote(id: String) -> Task<Void, Never>? {
        guard account != nil else { return nil }
        remoteConnections.removeAll { $0.id == id }
        return isRemoteConnectionsLoading ? refreshRemotes() : nil
    }

    @discardableResult
    func refreshPlugins(onLoaded: @escaping @MainActor () -> Void) -> Task<Void, Never>? {
        guard let account else { return nil }
        isPluginApplicationsLoading = true
        pluginApplicationsError = nil
        // Plugins without a UI can be installed or disabled without changing
        // the application IDs. Refresh their candidates on configuration changes.
        if capabilityState != .unused { refreshCapabilities() }
        return applications.load(ownerUserID: account.ownerUserID, accountGeneration: account.generation) { [listApplications] _ in
            try await listApplications(account.ownerUserID)
        } completion: { [weak self] result in
            guard let self else { return }
            isPluginApplicationsLoading = false
            switch result {
            case .success(let values):
                if pluginApplications != values { pluginApplications = values }
                onLoaded()
            case .failure(let error):
                if !(error is CancellationError) { pluginApplicationsError = error.localizedDescription }
            }
        }
    }

    @discardableResult
    func loadCapabilitiesIfNeeded() -> Task<Void, Never>? {
        guard capabilityState == .unused || capabilityState == .retry else { return nil }
        return refreshCapabilities()
    }

    @discardableResult
    private func refreshCapabilities() -> Task<Void, Never>? {
        guard let account else { return nil }
        capabilityState = .loading
        capabilityError = nil
        return capabilities.load(ownerUserID: account.ownerUserID, accountGeneration: account.generation) { [listCapabilities] _ in
            try await listCapabilities(account.ownerUserID)
        } completion: { [weak self] result in
            guard let self else { return }
            switch result {
            case .success(let values):
                capabilityState = .loaded
                if pluginCandidates != values { pluginCandidates = values }
            case .failure(let error):
                capabilityState = .retry
                pluginCandidates = []
                if !(error is CancellationError) { capabilityError = error.localizedDescription }
            }
        }
    }
}
