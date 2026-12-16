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
            workspaceAccountGeneration += 1
            cancelAccountScopedBackgroundTasks()
            if let previous = authenticatedUserID, previous != session.user.id {
                stopLocalAgentHost()
                clearAccountResources()
            }
            authenticatedUserID = session.user.id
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
            loadLanguagePreferences()
            localConnectorControl.activate(
                pairIfNeeded: true,
                expectedOwnerUserID: session.user.id
            )
            refreshPluginApplications()
        case .signedOut:
            workspaceAccountGeneration += 1
            cancelAccountScopedBackgroundTasks()
            authenticatedUserID = nil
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
        contacts = []
        projects = []
        workspaceProjects = []
        workspaceContacts = []
        workspaceConversations = []
        remoteConnections = []
        remoteConnectionsError = nil
        terminalWorkspace.closeAllTerminals()
        remoteConnectionWorkspaceStore.removeAllWorkspaces()
        pluginApplications = []
        pluginApplicationsError = nil
        agentWorkspaceViewModels.removeAll()
        conversations.deactivateAll()
        projectConversation = nil
        contactConversation = nil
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

    private func startLocalAgentHost(ownerUserID: String) {
        guard let generation = hostLifecycle.beginLaunch(ownerUserID: ownerUserID) else { return }
        localAgentRuntimeState.beginLaunch(
            ownerUserID: ownerUserID,
            generation: generation
        )
        localAgentWorkspaceOwnerUserID = nil
        localAgentHostError = nil
        workspaceError = nil
        conversations.sessions.values.forEach {
            $0.localAgentRuntimeDidBecomeUnavailable()
        }
        guard let localAgentHost else {
            localAgentHostError = localized("任务组件缺失，请重新安装应用。", english: "The Task component is missing. Please reinstall the app.")
            localAgentRuntimeState.becomeDegraded(
                ownerUserID: ownerUserID,
                generation: generation,
                errorMessage: localAgentHostError ?? "Local Agent Host is unavailable."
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
                        guard let self,
                              hostLifecycle.accepts(ownerUserID, generation: generation) else { throw CancellationError() }
                        switch transition {
                        case .handshaking:
                            localAgentRuntimeState.beginHandshake(
                                ownerUserID: ownerUserID,
                                generation: generation
                            )
                        case .synchronizing:
                            localAgentRuntimeState.beginSynchronization(
                                ownerUserID: ownerUserID,
                                generation: generation
                            )
                        case .restoredServicesReady:
                            guard applyConfiguredLocalAgentServices(
                                ownerUserID: ownerUserID,
                                lifecycleGeneration: generation
                            ) else { throw CancellationError() }
                        case .workspaceReady:
                            localAgentWorkspaceOwnerUserID = ownerUserID
                        }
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
                self?.localAgentHostError = error.localizedDescription
                self?.localAgentRuntimeState.becomeDegraded(
                    ownerUserID: ownerUserID,
                    generation: generation,
                    errorMessage: error.localizedDescription
                )
                self?.recoverLocalAgentHostAfterUnexpectedExit()
            }
        }
    }

    func recoverLocalAgentHostAfterSystemWake() {
        guard let ownerUserID = authenticatedUserID else { return }
        hostLifecycle.resetRestarts()
        startLocalAgentHost(ownerUserID: ownerUserID)
    }

    func recoverLocalAgentHostIfNeeded() {
        guard let host = localAgentHost as? NativeLocalAgentHostLifecycle else { return }
        hostLifecycle.checkHealth(probe: { await host.isRunning }) { [weak self] owner in
            self?.startLocalAgentHost(ownerUserID: owner)
        }
    }

    private func cancelAccountScopedBackgroundTasks() {
        workspaceLoad.stop()
        isWorkspaceLoading = false
        remoteConnectionsLoad.stop()
        isRemoteConnectionsLoading = false
        pluginApplicationsLoad.stop()
        isPluginApplicationsLoading = false
        connectorLifecycle.stop()
        prepareProjectConversationUseCase?.cancelAll()
        projectConversationPreparationState.reset()
        conversations.cancelPreparations()
        languagePreferencesCoordinator.stop()
        isLanguagePreferencesLoading = false
        isLanguagePreferencesSaving = false
        languagePreferencesError = nil
        agentRuntimeCoordinator.stop()
        artifactStorageCoordinator.stop()
    }

    func recoverLocalAgentHostAfterUnexpectedExit() {
        let result = hostLifecycle.scheduleRestart { [weak self] owner in
            self?.startLocalAgentHost(ownerUserID: owner)
        }
        switch result {
        case .ignored:
            return
        case .exhausted:
            let message = NSLocalizedString("任务服务多次启动失败，联系人和项目暂时无法加载。请重新打开应用；若仍失败，请查看诊断日志。", comment: "Local task service failed to recover")
            localAgentHostError = message
            localAgentRuntimeState.becomeDegraded(
                ownerUserID: authenticatedUserID, generation: hostLifecycle.generation, errorMessage: message
            )
        case .scheduled(let attempt):
            guard let authenticatedUserID else { return }
            localAgentRuntimeState.scheduleRestart(
                ownerUserID: authenticatedUserID, generation: hostLifecycle.generation,
                attempt: attempt, errorMessage: localAgentHostError
            )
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
        localAgentRuntimeState.stop(generation: hostLifecycle.generation)
        localAgentHostError = nil
        localAgentWorkspaceOwnerUserID = nil
        workspaceError = nil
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
        } completion: { [weak self] token, error in
            guard let self else { return }
            if let error {
                localAgentHostError = error.localizedDescription
                if !localAgentRuntimeState.isReady(for: token.ownerUserID) {
                    localAgentRuntimeState.becomeDegraded(
                        ownerUserID: token.ownerUserID, generation: token.lifecycleGeneration,
                        errorMessage: error.localizedDescription
                    )
                }
            } else if applyConfiguredLocalAgentServices(
                ownerUserID: token.ownerUserID, lifecycleGeneration: token.lifecycleGeneration
            ) {
                localAgentHostError = nil
            }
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

    @discardableResult
    private func applyConfiguredLocalAgentServices(
        ownerUserID: String,
        lifecycleGeneration: UInt64
    ) -> Bool {
        guard !Task.isCancelled,
              hostLifecycle.accepts(ownerUserID, generation: lifecycleGeneration) else { return false }
        localAgentRuntimeState.becomeReady(
            ownerUserID: ownerUserID,
            generation: lifecycleGeneration
        )
        conversations.sessions.values.forEach {
            $0.localAgentRuntimeDidBecomeReady()
        }
        return true
    }

    func loadLanguagePreferences() {
        guard let authenticatedUserID else { return }
        updateLanguagePreferences(owner: authenticatedUserID, edit: nil)
    }

    func languagePreferenceDidChange() {
        persistLanguagePreferencesLocally()
        guard !isApplyingLanguagePreferences, let authenticatedUserID else { return }
        updateLanguagePreferences(owner: authenticatedUserID, edit: UserLanguagePreferences(
            interfaceLanguage: interfaceLanguage,
            internalContextLanguage: contextLanguage
        ))
    }

    private func updateLanguagePreferences(owner: String, edit: UserLanguagePreferences?) {
        let account = workspaceAccountGeneration
        languagePreferencesCoordinator.perform(owner: owner, edit: edit) { [weak self] state in
            guard let self, workspaceAccountGeneration == account, authenticatedUserID == owner else { return }
            isLanguagePreferencesLoading = state == .loading
            isLanguagePreferencesSaving = state == .saving
            languagePreferencesError = nil
            switch state {
            case .loaded(let preferences):
                applyLanguagePreferences(preferences)
            case .failed(let message):
                languagePreferencesError = message
            case .loading, .debouncing, .saving, .idle:
                break
            }
        }
    }

    func applyLanguagePreferences(_ preferences: UserLanguagePreferences) {
        isApplyingLanguagePreferences = true
        interfaceLanguage = preferences.interfaceLanguage
        contextLanguage = preferences.internalContextLanguage
        isApplyingLanguagePreferences = false
        persistLanguagePreferencesLocally()
    }

    func persistLanguagePreferencesLocally() {
        UserDefaults.standard.set(
            interfaceLanguage.rawValue,
            forKey: "ChatOS.interfaceLanguage"
        )
        UserDefaults.standard.set(
            contextLanguage.rawValue,
            forKey: "ChatOS.internalContextLanguage"
        )
    }

}
