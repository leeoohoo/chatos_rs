import ChatOSAPI
import ChatOSAgentRuntime
import ChatOSConnector
import ChatOSCore
import AppKit
import Combine
import Foundation
import SwiftUI

@MainActor
extension AppModel {
    func refreshWorkspace() {
        directory.refresh(
            localProjectsService: localProjectsService,
            workspaceService: workspaceService,
            projectRunService: projectRunService,
            canRefreshRemote: { [weak hostLifecycle] owner in hostLifecycle?.workspaceOwnerUserID == owner },
            onApply: { [weak self] in
                self?.reconcileSelection()
                self?.attachSelectedConversationIfNeeded()
            }
        )
    }

    private func attachSelectedConversationIfNeeded() {
        // A valid selection does not emit a new Combine value. Attach a conversation that only
        // became available in the authoritative snapshot, without reactivating an unchanged
        // session during both phases of every workspace refresh.
        switch selection {
        case let .project(id):
            let conversationID = projects.first(where: { $0.id == id })?.conversationID
            if projectConversation?.sessionID != conversationID {
                activateConversation(for: selection)
            } else if conversationID == nil {
                prepareProjectConversationIfNeeded(projectID: id)
            }
        case let .contact(id):
            let conversationID = contacts.first(where: { $0.id == id })?.conversationID
            if contactConversation?.sessionID != conversationID {
                activateConversation(for: selection)
            }
        default:
            if projectConversation != nil || contactConversation != nil {
                activateConversation(for: selection)
            }
        }
    }

    var localProjectCreator: AccountLocalProjectCreator? {
        authenticatedUserID.map { AccountLocalProjectCreator(ownerUserID: $0, service: localProjectsService) }
    }

    var localProjectOwnerUserID: String? { authenticatedUserID }

    func renameLocalProject(id: String, name: String) async throws {
        guard let owner = authenticatedUserID else { throw CancellationError() }
        let registry = try await localProjectsService.registry()
        guard let old = try await registry.get(ownerUserID: owner, id: id) else { throw ProjectRegistryError.notFound }
        guard owner == authenticatedUserID else { throw CancellationError() }
        try await localProjectsService.rename(ownerUserID: owner, id: id, name: name, expectedRevision: old.revision)
        guard owner == authenticatedUserID else { return }
        refreshWorkspace()
    }

    func refreshAllResources() {
        refreshWorkspace()
        refreshRemoteConnections()
        refreshPluginApplications()
        localConnectorControl.refreshStatus()
    }

    func refreshPluginApplications() {
        resources.refreshPlugins { [weak self] in
            self?.reconcilePluginApplicationSelection()
        }
    }

    func pluginApplication(pluginID: String, componentKey: String) -> LocalConnectorPluginApplication? {
        resources.pluginApplications.first {
            $0.pluginID == pluginID && $0.componentKey == componentKey
        }
    }

    func makePluginApplicationHostViewModel(
        application: LocalConnectorPluginApplication
    ) -> PluginApplicationHostViewModel? {
        guard let ownerUserID = authenticatedUserID else { return nil }
        return PluginApplicationHostViewModel(
            application: application,
            ownerUserID: ownerUserID,
            accountGeneration: workspaceAccountGeneration,
            useCase: PluginApplicationLaunchUseCase(
                contextProvider: localProjectsService,
                launcher: localConnectorService
            )
        )
    }

    func reconcilePluginApplicationSelection() {
        guard case let .pluginApplication(pluginID, componentKey) = selection else { return }
        if pluginApplication(pluginID: pluginID, componentKey: componentKey) == nil {
            selection = .applications
        }
    }

    func recoverLocalConnector(forceReconnect: Bool) {
        connectorLifecycle.recover(service: localConnectorService, forceReconnect: forceReconnect) { [weak self] in
            self?.localConnectorControl.refreshStatus()
        }
    }

    func prepareLocalConnectorForSystemSleep() {
        connectorLifecycle.prepareForSleep(service: localConnectorService)
    }

}

enum LocalConnectorRecoveryPolicy {
    static let minimumRecoveryInterval: TimeInterval = 60

    static func shouldStart(
        forceReconnect: Bool,
        hasLiveTask: Bool,
        secondsSinceLastRecovery: TimeInterval?
    ) -> Bool {
        if forceReconnect { return true }
        if hasLiveTask { return false }
        guard let secondsSinceLastRecovery else { return true }
        return secondsSinceLastRecovery >= minimumRecoveryInterval
    }
}

extension WorkspaceSnapshot {
    mutating func preserveUnavailableProjectMetadata(from existingProjects: [WorkspaceProject]) {
        let existingByID = Dictionary(uniqueKeysWithValues: existingProjects.map { ($0.id, $0) })
        projects = projects.map { project in
            guard let existing = existingByID[project.id] else { return project }
            var merged = project
            merged.rootPath = project.rootPath ?? existing.rootPath
            merged.displayRootPath = project.displayRootPath ?? existing.displayRootPath
            merged.latestConversationID = project.latestConversationID ?? existing.latestConversationID
            merged.projectContext = project.projectContext ?? existing.projectContext
            return merged
        }
    }
}
