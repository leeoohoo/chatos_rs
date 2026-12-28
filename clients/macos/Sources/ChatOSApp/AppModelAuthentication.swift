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
    func requestConnectorSettings(_ tab: LocalConnectorControlTab) {
        requestedConnectorSettingsTab = tab
    }

    func consumeConnectorSettingsRequest() {
        requestedConnectorSettingsTab = nil
    }

    func applyAuthenticationPhase(_ phase: AuthenticationViewModel.Phase) {
        switch phase {
        case let .authenticated(session):
            cancelAccountScopedBackgroundTasks()
            if let previous = authenticatedUserID, previous != session.user.id {
                stopLocalAgentHost()
                clearAccountResources()
            }
            resources.bindOwner(session.user.id)
            hostLifecycle.bind(ownerUserID: session.user.id, accountGeneration: workspaceAccountGeneration)
            restartTemporaryFileMaintenance(ownerUserID: session.user.id)
            // Authentication and Local Connector pairing can be restored in either order.
            // Always bootstrap the local control plane after the Host starts so a connector
            // status value emitted before `authenticatedUserID` was installed cannot leave
            // conversation settings permanently unconfigured.
            startLocalAgentHost(ownerUserID: session.user.id)
            restartAgentHeartbeatCoordinator()
            restartAgentArtifactStorageCoordinator()
            mediaStudio.bindAccount(userID: session.user.id)
            languages.bind(owner: session.user.id)
            localConnectorControl.activate(
                pairIfNeeded: true,
                expectedOwnerUserID: session.user.id
            )
            refreshPluginApplications()
        case .signedOut:
            cancelAccountScopedBackgroundTasks()
            resources.bindOwner(nil)
            restartTemporaryFileMaintenance()
            stopLocalAgentHost()
            localConnectorControl.resetForSignedOut()
            mediaStudio.resetForSignedOut()
            clearAccountResources()
        case .restoring, .authenticating:
            break
        }
    }

    private func clearAccountResources() {
        requirementPanel = nil
        requestedRequirementSurvey = nil
        requirementDrafts.removeAll()
        globalUtilityCoordinator.resetAccountSearch()
        terminalWorkspace.closeAllTerminals()
        remoteConnectionWorkspaceStore.removeAllWorkspaces()
        agentWorkspaceViewModels.removeAll()
        conversations.deactivateAll()
    }

    func restartTemporaryFileMaintenance(ownerUserID: String? = nil) {
        temporaryFileCoordinator.restart(ownerUserID: ownerUserID, projects: localProjectsService)
    }

    func prepareForApplicationTermination() {
        machineResourcePressureMonitor.stop()
        Task { await machineConcurrencyAllocator.stop() }
        cancelAccountScopedBackgroundTasks()
        temporaryFileCoordinator.stop()
        stopLocalAgentHost()
        conversations.deactivateAll()
        stopVisualSessionMonitoring()
        globalUtilityCoordinator.stop()
        localConnectorService.terminatePluginApplicationsForHostExit()
        terminalWorkspace.closeAllTerminals()
        remoteConnectionWorkspaceStore.removeAllWorkspaces()
    }

    private func startLocalAgentHost(ownerUserID: String, afterSystemWake: Bool = false) {
        guard let generation = hostLifecycle.beginLaunch(
            ownerUserID: ownerUserID, afterSystemWake: afterSystemWake
        ) else { return }
        directory.clearError()
        conversations.sessions.values.forEach {
            $0.localAgentRuntimeDidBecomeUnavailable()
        }
        guard let localAgentHost else {
            hostLifecycle.fail(
                localized("任务组件缺失，请重新安装应用。", english: "The Task component is missing. Please reinstall the app."),
                ownerUserID: ownerUserID, generation: generation
            )
            return
        }
        let serviceConfigurationFactory = makeLocalAgentServiceConfigurationFactory()
        let launchPort = AppLocalAgentHostLaunchAdapter(
            host: localAgentHost,
            eventHub: localAgentEventHub,
            apiClient: apiClient,
            localConnectorService: localConnectorService,
            serviceConfigurationFactory: serviceConfigurationFactory,
            workspaceService: workspaceService,
            projectConversationService: projectConversationService,
            notepadService: notepadService,
            remoteConnectionMetadataService: remoteConnectionMetadataService,
            isCurrent: { [weak self] in
                !Task.isCancelled && self?.hostLifecycle.accepts(ownerUserID, generation: generation) == true
            }
        )
        let launchUseCase = LocalAgentHostLaunchUseCase()
        hostLifecycle.launch(generation: generation) { [weak self] in
            do {
                try await launchUseCase.execute(
                    ownerUserID: ownerUserID,
                    port: launchPort,
                    isCurrent: { [weak self] in
                        !Task.isCancelled && self?.hostLifecycle.accepts(ownerUserID, generation: generation) == true
                    },
                    onTransition: { [weak self] transition in
                        guard let self else { throw CancellationError() }
                        try hostLifecycle.transition(transition, ownerUserID: ownerUserID, generation: generation)
                        if transition == .restoredServicesReady { notifySessionsReady() }
                    }
                )
                guard self?.hostLifecycle.accepts(ownerUserID, generation: generation) == true else { return }
                self?.refreshWorkspace()
                self?.refreshRemoteConnections()
                self?.refreshLocalAgentControlPlane(ownerUserID: ownerUserID)
            } catch is CancellationError {
                guard self?.hostLifecycle.generation == generation else { return }
                await localAgentHost.stop()
            } catch {
                guard self?.authenticatedUserID == ownerUserID,
                      self?.hostLifecycle.generation == generation else { return }
                self?.hostLifecycle.fail(error.localizedDescription, ownerUserID: ownerUserID, generation: generation)
                self?.recoverLocalAgentHostAfterUnexpectedExit()
            }
        }
    }

    func recoverLocalAgentHostAfterSystemWake() {
        guard let ownerUserID = authenticatedUserID else { return }
        startLocalAgentHost(ownerUserID: ownerUserID, afterSystemWake: true)
    }

    func recoverLocalAgentHostIfNeeded() {
        guard let host = localAgentHost as? NativeLocalAgentHostLifecycle else { return }
        hostLifecycle.checkHealth(probe: { await host.isRunning }) { [weak self] owner in
            self?.startLocalAgentHost(ownerUserID: owner)
        }
    }

    private func cancelAccountScopedBackgroundTasks() {
        resources.stop()
        connectorLifecycle.stop()
        prepareProjectConversationUseCase?.cancelAll()
        conversations.cancelPreparations()
        languages.stop()
        agentRuntimeCoordinator.stop()
        artifactStorageCoordinator.stop()
    }

    func recoverLocalAgentHostAfterUnexpectedExit() {
        hostLifecycle.scheduleRestart { [weak self] owner in
            self?.startLocalAgentHost(ownerUserID: owner)
        }
    }

    private func stopLocalAgentHost() {
        let port = localAgentHost.map { host in
            NativeLocalAgentServiceShutdownAdapter(
                commandService: commandService,
                petActivityService: petActivityService,
                messageTaskGraphService: messageTaskGraphService,
                askUserPromptService: askUserPromptService,
                turnProcessService: turnProcessService,
                runtimeSettingsService: runtimeSettingsService,
                platformToolWorker: platformToolWorker,
                workspaceService: workspaceService,
                projectConversationService: projectConversationService,
                notepadService: notepadService,
                remoteConnectionMetadataService: remoteConnectionMetadataService,
                host: host,
                teamExecutor: localAgentTeamExecutor
            )
        }
        hostLifecycle.stop {
            if let port { await LocalAgentServiceShutdownUseCase().execute(port: port) }
        }
        directory.stop()
        conversations.sessions.values.forEach {
            $0.localAgentRuntimeDidBecomeUnavailable()
        }
    }

    func refreshLocalAgentControlPlane(ownerUserID: String, force: Bool = false) {
        guard let host = localAgentHost as? NativeLocalAgentHostLifecycle else { return }
        let factory = makeLocalAgentServiceConfigurationFactory()
        hostLifecycle.configure(ownerUserID: ownerUserID, force: force) {
            [weak hostLifecycle, apiClient, localConnectorService] token in
            let isCurrent = { !Task.isCancelled && hostLifecycle?.accepts(token) == true }
            let port = AppLocalAgentControlPlaneBootstrapAdapter(
                host: host, apiClient: apiClient, localConnectorService: localConnectorService,
                serviceConfigurationFactory: factory, isCurrent: isCurrent,
                shouldStopInvalidatedHost: {
                    hostLifecycle?.accepts(token) == true
                }
            )
            try await LocalAgentControlPlaneBootstrapUseCase().execute(
                ownerUserID: ownerUserID, port: port, isCurrent: isCurrent
            )
        } completion: { [weak self] _, error in
            if error == nil { self?.notifySessionsReady() }
        }
    }

    private func makeLocalAgentServiceConfigurationFactory() -> NativeLocalAgentServiceConfigurationFactory {
        NativeLocalAgentServiceConfigurationFactory(
            localConnectorService: localConnectorService,
            runtimeSettingsService: runtimeSettingsService,
            petActivityService: petActivityService,
            commandService: commandService,
            messageTaskGraphService: messageTaskGraphService,
            askUserPromptService: askUserPromptService,
            turnProcessService: turnProcessService,
            platformToolWorker: platformToolWorker,
            teamExecutor: localAgentTeamExecutor
        )
    }

    private func notifySessionsReady() {
        conversations.sessions.values.forEach {
            $0.localAgentRuntimeDidBecomeReady()
        }
    }
}
