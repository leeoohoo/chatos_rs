import ChatOSAPI
import ChatOSAgentRuntime
import ChatOSConnector
import ChatOSCore
import ChatOSWorkerRuntime
import AppKit
import Combine
import Foundation
import SwiftUI

@MainActor
final class AppModel: ObservableObject, LocalConnectorCompanionRuntimeProviding {
    @Published var selection: SidebarSelection?
    @Published var requestedRequirementSurvey: RequirementSurveyNavigationTarget?
    @Published var requestedAgentTeamNavigation: AgentTeamNavigationTarget?
    @Published var projectTab: ProjectWorkspaceTab = .messages
    @Published var isNotepadPresented = false
    @Published var navigationSplitVisibility: NavigationSplitViewVisibility = .all
    @Published var requestedConnectorSettingsTab: LocalConnectorControlTab?
    var projectConversation: ConversationSessionViewModel? {
        get { conversations.projectConversation }
        set { conversations.projectConversation = newValue }
    }
    var contactConversation: ConversationSessionViewModel? {
        get { conversations.contactConversation }
        set { conversations.contactConversation = newValue }
    }
    var directory: WorkspaceDirectoryStore { resources.directory }
    var contacts: [ResourceItem] { directory.contacts }
    var projects: [ResourceItem] { directory.projects }
    var workspaceProjects: [WorkspaceProject] { directory.workspaceProjects }
    var workspaceContacts: [WorkspaceContact] { directory.workspaceContacts }
    var workspaceConversations: [WorkspaceConversation] { directory.workspaceConversations }
    var isWorkspaceLoading: Bool { directory.isWorkspaceLoading }
    var workspaceError: String? { directory.workspaceError }
    var localAgentHostError: String? { hostLifecycle.lastError }
    var localAgentRuntimeState: LocalAgentRuntimeState { hostLifecycle.runtimeState }
    var historyStore: ConversationHistoryStore { conversations.historyStore }

    let memorySync = DeviceSyncController()
    let apiClient: ChatOSAPIClient
    let authentication: AuthenticationViewModel
    let localConnectorControl: LocalConnectorControlCenterViewModel
    let mediaStudio: MediaStudioViewModel
    let visualSessionStore = VisualSessionPresentationStore()
    let petPreferences = PetPreferencesStore()
    let petDefaultFileHandlerPrompt = PetDefaultFileHandlerPromptController()
    let petOverlayStore = PetOverlayStore()
    let globalUtilityPreferences = GlobalUtilityPreferencesStore()
    let terminalWorkspace: TerminalWorkspaceViewModel
    private(set) lazy var globalUtilityCoordinator = GlobalUtilityCompanionClient(
        model: self,
        preferences: globalUtilityPreferences
    )
    var conversationSessionFactory: ConversationSessionFactory {
        ConversationSessionFactory(
            historyStore: historyStore,
            remoteService: conversationService,
            realtimeService: conversationService,
            commandService: commandService,
            turnProcessService: turnProcessService,
            messageTaskGraphService: messageTaskGraphService,
            runtimeSettingsService: runtimeSettingsService,
            askUserPromptService: askUserPromptService
        )
    }

    var terminals: [ResourceItem] {
        [
            ResourceItem(
                id: "terminal-local",
                title: localized("本机终端", english: "Local Terminal"),
                subtitle: localized("可用", english: "Available"),
                conversationID: nil,
                contactName: nil
            ),
        ]
    }

    let conversationService: NativeLocalAgentConversationService?
    let commandService: NativeLocalAgentConversationService?
    let petActivityService: NativeLocalAgentPetActivityService?
    let turnProcessService: NativeLocalAgentTurnProcessService?
    let messageTaskGraphService: NativeLocalAgentMessageTaskGraphService?
    let runtimeSettingsService: NativeLocalAgentConversationRuntimeSettingsService?
    let askUserPromptService: NativeLocalAgentAskUserPromptService?
    let requirementSurveyClient: NativeLocalAgentRequirementSurveyClient?
    let platformToolWorker: NativeLocalAgentPlatformToolWorker?
    let localAgentTeamExecutor: NativeLocalAgentTeamExecutor?
    let workspaceService: NativeLocalAgentWorkspaceService?
    let localConnectorService: NativeLocalConnectorService
    let resources: WorkspaceResourceStore
    let localAgentHost: (any LocalAgentHostClientServicing)?
    let localAgentEventHub: NativeLocalAgentEventHub?
    let projectConversationService: NativeLocalAgentProjectConversationService?
    let prepareProjectConversationUseCase: PrepareProjectConversationUseCase?
    let localProjectsService: NativeLocalProjectsService
    let remoteConnectionMetadataService: NativeLocalAgentRemoteConnectionMetadataService
    let remoteConnectionService: NativeRemoteConnectionService
    let remoteFileService: NativeRemoteFileService
    let remoteConnectionWorkspaceStore: RemoteConnectionWorkspaceStore
    let projectFilesystemService: NativeProjectFilesystemService
    let projectCodeNavigationService: NativeProjectCodeNavigationService
    let projectGitService: NativeProjectGitService
    let projectRunService: NativeProjectRunService
    let agentGroupChatService: NativeAgentGroupChatService
    let agentServices: any AgentServiceProviding
    let agentSkillLibrary: LocalAgentSkillLibrary
    let agentGroupChatScheduler: LocalAgentGroupChatScheduler
    let machineResourceSnapshotProvider: NativeClientMachineResourceSnapshotProvider
    let machineResourcePressureMonitor: ClientMachineResourcePressureMonitor
    let machineConcurrencyAllocator: ClientMachineConcurrencyAllocator
    let agentGroupChatBuilderService: LocalAgentBuilderService
    let notepadService: NativeLocalAgentNotepadService
    let wechatCompanionService: ChatOSWeChatCompanionService
    let languages = LanguagePreferencesStore()
    var interfaceLanguage: ChatOSLanguage { languages.interfaceLanguage }
    let conversations = ConversationCoordinator()
    var agentWorkspaceViewModels: [String: AgentGroupChatWorkspaceViewModel] = [:]
    var visualSessionExpansion: [String: Bool] = [:]
    var visualSessionSelection: [String: String] = [:]
    let visualSessionMonitor = VisualSessionMonitor()
    var petOverlayCoordinator: PetOverlayCoordinator?
    let localPreferences = LocalPreferences()
    let lifecycleObservers = ApplicationLifecycleObservers()
    var authenticatedUserID: String? { resources.account?.ownerUserID }
    var workspaceAccountGeneration: UInt64 { resources.generation }
    let agentRuntimeCoordinator = AgentRuntimeCoordinator()
    let artifactStorageCoordinator = AgentArtifactStorageCoordinator()
    let temporaryFileCoordinator = TemporaryFileMaintenanceCoordinator()
    let directProjectTasks: NativeLocalAgentDirectProjectTasks?
    let connectorLifecycle = ConnectorLifecycleCoordinator()
    let hostLifecycle = AgentHostLifecycleCoordinator()
    var mainWindowPresentationHandler: (() -> Void)?
    var settingsWindowPresentationHandler: (() -> Void)?

    init(authenticationService injectedAuthenticationService: (any AuthenticationServicing)? = nil) throws {
        let credentialStore = KeychainCredentialStore()
        let apiClient = ChatOSAPIClient(
            configuration: .init(baseURL: RuntimeConfiguration.apiBaseURL),
            credentialStore: credentialStore
        )
        let localAgentHostConfiguration = RuntimeConfiguration.localAgentHostConfiguration
        let localAgentHost = localAgentHostConfiguration.map {
            NativeLocalAgentHostLifecycle(configuration: $0)
        }
        let authenticationService: any AuthenticationServicing = injectedAuthenticationService
            ?? ChatOSAuthenticationService(
                client: apiClient,
                credentialStore: credentialStore
            )
        let connectorTicketProvider = ChatOSLocalConnectorPairingTicketProvider(client: apiClient)
        let remoteConnectionMetadataService = NativeLocalAgentRemoteConnectionMetadataService(
            host: localAgentHost
        )
        let remoteConnectionService = NativeRemoteConnectionService(
            upstream: remoteConnectionMetadataService,
            connectorStateURL: RuntimeConfiguration.nativeConnectorStateURL
        )
        let deviceModels = NativeDeviceModelReader()
        let mediaService = ChatOSMediaGenerationService(client: apiClient, deviceModels: deviceModels)
        let remoteAgentServices = ChatOSStoryPlanningService(
            client: apiClient, deviceModels: deviceModels,
            deviceMemory: { scope in
                guard let localAgentHost else { throw AgentContextError.unavailable }
                return NativeDeviceAgentMemory(host: localAgentHost, scope: scope)
            }
        )
        let localConnectorService = try NativeLocalConnectorService(
            configuration: .init(
                gatewayBaseURL: RuntimeConfiguration.localConnectorCloudBaseURL,
                stateURL: RuntimeConfiguration.nativeConnectorStateURL,
                deploymentIdentifier: RuntimeConfiguration.deployment.identifier
            ),
            ticketProvider: connectorTicketProvider,
            scoutMedia: .init(service: mediaService, reviewer: remoteAgentServices),
            approvalMemoryProviderFactory: { tenantID, projectID, runID, runtimeScope in
                let scope = try AgentMemoryScope(
                    tenantID: tenantID, profile: "approval", projectID: projectID,
                    runID: runID, runtimeScope: runtimeScope
                )
                let memory = try await remoteAgentServices.makeAgentMemory(scope: scope)
                return AgentMemoryContextProvider(scope: scope, service: memory)
            }
        )
        deviceModels.connector = localConnectorService
        let localProjectsService = NativeLocalProjectsService(
            connector: localConnectorService,
            databaseURL: RuntimeConfiguration.nativeConnectorStateURL.deletingLastPathComponent()
                .appendingPathComponent("Projects.sqlite3")
        )
        let agentGroupChatService = NativeAgentGroupChatService(
            databaseURL: RuntimeConfiguration.nativeConnectorStateURL.deletingLastPathComponent()
                .appendingPathComponent("AgentGroupChat.sqlite3"),
            agentArtifactStore: localAgentHost.flatMap { host in
                localAgentHostConfiguration.map { configuration in
                    NativeLocalAgentArtifactClient(
                        host: host,
                        artifactDirectoryURL: configuration.databaseURL
                            .deletingPathExtension()
                            .appendingPathExtension("artifacts"),
                        stagingDirectoryURL: configuration.databaseURL
                            .deletingPathExtension()
                            .appendingPathExtension("artifact-staging")
                    )
                }
            }
        )

        self.apiClient = apiClient
        self.terminalWorkspace = TerminalWorkspaceViewModel(
            useCase: LocalTerminalUseCase(
                provider: NativeLocalTerminalSessionProvider()
            )
        )
        self.authentication = AuthenticationViewModel(service: authenticationService)
        self.localConnectorControl = LocalConnectorControlCenterViewModel(
            service: localConnectorService
        )
        let agentServices: any AgentServiceProviding = remoteAgentServices
        self.agentServices = agentServices
        self.mediaStudio = MediaStudioViewModel(
            service: mediaService,
            storyPlanner: remoteAgentServices,
            textGenerator: remoteAgentServices
        )
        self.localConnectorService = localConnectorService
        let localAgentRuntimeSettingsService: NativeLocalAgentConversationRuntimeSettingsService?
        let localAgentConversationService: NativeLocalAgentConversationService?
        let localAgentPlatformToolWorker: NativeLocalAgentPlatformToolWorker?
        let localAgentTeamExecutor: NativeLocalAgentTeamExecutor?
        let localAgentEventHub: NativeLocalAgentEventHub?
        if let localAgentHost {
            let attachmentRootURL = RuntimeConfiguration.nativeConnectorStateURL
                .deletingLastPathComponent()
                .appendingPathComponent("LocalAgent/Attachments", isDirectory: true)
            let settings = NativeLocalAgentConversationRuntimeSettingsService(host: localAgentHost)
            let eventHub = NativeLocalAgentEventHub(host: localAgentHost)
            let worker = NativeLocalAgentPlatformToolWorker(
                host: localAgentHost,
                attachmentRootURL: attachmentRootURL,
                projects: localProjectsService,
                connector: localConnectorService,
                agentGroupChatService: agentGroupChatService,
                remoteConnectionProvider: remoteConnectionService,
                eventHub: eventHub,
                maximumConcurrentClaims: RuntimeConfiguration
                    .localAgentMaximumConcurrentWorkItems
            )
            localAgentRuntimeSettingsService = settings
            localAgentEventHub = eventHub
            localAgentPlatformToolWorker = worker
            localAgentTeamExecutor = NativeLocalAgentTeamExecutor(
                host: localAgentHost,
                groupChatService: agentGroupChatService,
                platformToolWorker: worker
            )
            localAgentConversationService = NativeLocalAgentConversationService(
                host: localAgentHost,
                attachmentRootURL: attachmentRootURL,
                runtimeSettings: settings,
                platformToolWorker: worker,
                eventHub: eventHub
            )
        } else {
            localAgentRuntimeSettingsService = nil
            localAgentEventHub = nil
            localAgentConversationService = nil
            localAgentPlatformToolWorker = nil
            localAgentTeamExecutor = nil
        }
        self.localAgentHost = localAgentHost
        self.localAgentEventHub = localAgentEventHub
        self.conversationService = localAgentConversationService
        self.petActivityService = localAgentHost.flatMap { host in
            localAgentEventHub.map {
                NativeLocalAgentPetActivityService(
                    host: host,
                    eventHub: $0,
                    terminalActivities: { runIDs in
                        await localAgentPlatformToolWorker?.terminalActivities(runIDs: runIDs) ?? [:]
                    }
                )
            }
        }
        let localMessageTaskGraphService = localAgentHost.map {
            NativeLocalAgentMessageTaskGraphService(
                host: $0,
                beforeRetry: { runID in
                    await localAgentPlatformToolWorker?.releaseRun(runID)
                },
                afterRetry: {
                    await localAgentPlatformToolWorker?.wake()
                },
                afterCancel: { runID in
                    await localAgentPlatformToolWorker?.releaseRun(runID)
                },
                pluginActivities: { runIDs in
                    await localConnectorService.agentPluginActivities(runIDs: runIDs)
                },
                terminalActivities: { runIDs in
                    await localAgentPlatformToolWorker?.terminalActivities(runIDs: runIDs) ?? [:]
                }
            )
        }
        self.messageTaskGraphService = localMessageTaskGraphService
        self.turnProcessService = localAgentHost.map {
            NativeLocalAgentTurnProcessService(host: $0)
        }
        let localAskUserPromptService = localAgentHost.map {
            NativeLocalAgentAskUserPromptService(host: $0)
        }
        self.askUserPromptService = localAskUserPromptService
        self.requirementSurveyClient = localAgentHost.map {
            NativeLocalAgentRequirementSurveyClient(host: $0)
        }
        self.platformToolWorker = localAgentPlatformToolWorker
        self.localAgentTeamExecutor = localAgentTeamExecutor
        let workspaceService = localAgentHost.map {
            NativeLocalAgentWorkspaceService(host: $0)
        }
        self.workspaceService = workspaceService
        let projectConversationService = localAgentHost.flatMap { host in
            workspaceService.map {
                NativeLocalAgentProjectConversationService(host: host, workspace: $0)
            }
        }
        self.projectConversationService = projectConversationService
        let directProjectTasks = localAgentHost.flatMap { host in
            projectConversationService.map { conversations in
                NativeLocalAgentDirectProjectTasks(
                    host: host, conversations: conversations, projects: localProjectsService,
                    groupChat: agentGroupChatService, wakeWorker: { await localAgentPlatformToolWorker?.wake() }
                )
            }
        }
        self.directProjectTasks = directProjectTasks
        self.prepareProjectConversationUseCase = projectConversationService.map {
            PrepareProjectConversationUseCase(
                contextLoader: localProjectsService,
                projectConversationPort: $0
            )
        }
        self.localProjectsService = localProjectsService
        let remoteList = RemoteConnectionListUseCase(service: remoteConnectionService)
        let applicationList = PluginApplicationListUseCase(service: localConnectorService)
        self.resources = WorkspaceResourceStore(
            remotes: { owner in
                let scope = try await remoteConnectionMetadataService.scope(for: owner)
                let connections = try await remoteList.load()
                guard try await remoteConnectionMetadataService.scope(for: owner) == scope else {
                    throw CancellationError()
                }
                return connections
            },
            applications: { owner in try await applicationList.load(ownerUserID: owner) },
            capabilities: { owner in
                try await localConnectorService.installedAgentPlugins(ownerUserID: owner).map { plugin in
                    ComposerCapabilityCandidate(
                        selection: .plugin(
                            key: plugin.pluginKey,
                            componentKey: plugin.componentKey,
                            displayName: plugin.displayName
                        ),
                        subtitle: plugin.description
                    )
                }
            }
        )
        let agentSkillLibrary = LocalAgentSkillLibrary(
            fileURL: RuntimeConfiguration.nativeConnectorStateURL.deletingLastPathComponent()
                .appendingPathComponent("AgentSkillOverrides.json")
        )
        self.agentGroupChatService = agentGroupChatService
        self.agentSkillLibrary = agentSkillLibrary
        let agentGroupChatScheduler = LocalAgentGroupChatScheduler(
            service: agentGroupChatService,
            services: agentServices,
            runtime: AgentWorkerProcessClient(),
            nativeExecutor: localAgentTeamExecutor,
            directPluginConnector: localConnectorService,
            directProjectTasks: directProjectTasks,
            progressiveCommunication: true,
            maximumConcurrentExecutions: RuntimeConfiguration.swiftAgentMaximumConcurrentRuns,
            machineResourceGovernor: .shared,
            projectTypeKeyProvider: { ownerUserID, projectID in
                try await localProjectsService.registry().get(
                    ownerUserID: ownerUserID,
                    id: projectID
                )?.draft.projectTypeKey
            },
            professionProvider: { ownerUserID, key in
                agentSkillLibrary.profession(ownerUserID: ownerUserID, key: key)
            },
            projectTypeProvider: { ownerUserID, key in
                agentSkillLibrary.projectType(ownerUserID: ownerUserID, key: key)
            },
            professionCatalogProvider: { ownerUserID in
                agentSkillLibrary.professions(ownerUserID: ownerUserID)
            },
            todoPluginCatalogProvider: { ownerUserID in
                try await localConnectorService.installedAgentPlugins(
                    ownerUserID: ownerUserID
                ).map {
                    LocalAgentTodoPluginOption(
                        pluginID: $0.pluginID,
                        componentKey: $0.componentKey,
                        displayName: $0.displayName,
                        description: $0.description,
                        pluginKey: $0.pluginKey,
                        releaseID: $0.releaseID,
                        version: $0.version,
                        artifactSHA256: $0.artifactSHA256
                    )
                }
            },
            contextLanguageProvider: { _ in
                ChatOSLanguage(normalizing: UserDefaults.standard.string(
                    forKey: LanguagePreferencesStore.contextKey
                ))
            },
            teamHookContextProvider: { ownerUserID, projectID, roomID, runID, lane, prompt in
                guard let localAgentHost else { return [] }
                let projectContext = try await localProjectsService.pluginContext(
                    ownerUserID: ownerUserID,
                    projectID: projectID
                )
                guard let projectRoot = projectContext.projectRoot else {
                    throw NativeConnectorError.workspaceUnavailable
                }
                let resolvedRoot = try await localConnectorService.conversationFileRoot(
                    ownerUserID: ownerUserID,
                    conversationID: roomID,
                    projectRootPath: projectRoot
                )
                return try await NativeLocalAgentHookBundleClient(host: localAgentHost)
                    .resolveAgentTeamContext(
                        ownerUserID: ownerUserID,
                        sessionID: roomID,
                        runID: runID,
                        prompt: prompt,
                        lane: lane,
                        workspaceRoot: resolvedRoot
                    )
            },
            additionalToolProviders: { profile, member, runContext, productSkillSession in
                var providers: [any AgentToolProvider] = []
                if runContext.selectedProjects?.isEmpty == false {
                    providers.append(LocalAgentDirectProjectTools(
                        context: runContext,
                        projectsService: localProjectsService,
                        connector: localConnectorService,
                        productSkills: productSkillSession,
                        startTask: directProjectTasks.map { taskService in
                            { @Sendable context, project, call in
                                try await taskService.start(context: context, project: project, call: call)
                            }
                        }
                    ))
                }
                if runContext.selectedProjects != nil { return providers }
                if runContext.lane == .manager,
                   LocalAgentPermission.canAccessLocalProjects(profile.draft.defaultSkillIDs) {
                    let store = try await agentGroupChatService.store()
                    let registry = try await localProjectsService.registry()
                    let projects = try await registry.list(
                        ownerUserID: runContext.ownerUserID,
                        includeInactive: false
                    )
                    providers.append(LocalAgentProjectToolProvider(
                        store: store,
                        projects: projects,
                        projectTypes: agentSkillLibrary.projectTypes(
                            ownerUserID: runContext.ownerUserID
                        ),
                        projectsService: localProjectsService,
                        context: runContext,
                        productSkillSession: productSkillSession,
                        roomChangeHandler: { roomID in
                            await agentGroupChatService.publishChange(.init(
                                ownerUserID: runContext.ownerUserID,
                                roomID: roomID,
                                agentID: runContext.agentID,
                                kind: .roomUpdated
                            ))
                        }
                    ))
                }
                if runContext.lane == .executor {
                    let store = try await agentGroupChatService.store()
                    guard let todo = try await store.todoForDelivery(
                        ownerUserID: runContext.ownerUserID,
                        deliveryID: runContext.deliveryID
                    ), todo.agentID == profile.id,
                    todo.teamRoomID == member.roomID,
                    !runContext.projectID.hasPrefix("direct:") else {
                        throw AgentGroupChatError.conflict
                    }
                    let projectContext = try await localProjectsService.pluginContext(
                        ownerUserID: runContext.ownerUserID,
                        projectID: runContext.projectID
                    )
                    providers.append(try await localConnectorService.makeAgentCapabilityToolProvider(
                        ownerUserID: runContext.ownerUserID,
                        runContext: runContext,
                        projectContext: projectContext,
                        executionPlan: todo.executionPlan
                    ))
                }
                return providers
            }
        )
        self.agentGroupChatScheduler = agentGroupChatScheduler
        self.machineResourceSnapshotProvider = NativeClientMachineResourceSnapshotProvider(
            scheduler: agentGroupChatScheduler,
            logicalJobBudget: RuntimeConfiguration.clientResourceBudget,
            machineResourceGovernor: .shared,
            hostSnapshot: {
                await localAgentHost?.resourceSnapshot()
            }
        )
        self.machineResourcePressureMonitor = ClientMachineResourcePressureMonitor(
            governor: .shared,
            hostPressureUpdate: { level in
                await localAgentHost?.updateResourcePressure(level)
            }
        )
        self.machineConcurrencyAllocator = ClientMachineConcurrencyAllocator(
            budget: RuntimeConfiguration.clientResourceBudget,
            governor: .shared,
            hostSnapshot: {
                await localAgentHost?.resourceSnapshot()
            },
            hostTargetUpdate: { target in
                await localAgentHost?.updateConcurrencyTarget(target) ?? false
            }
        )
        self.agentGroupChatBuilderService = LocalAgentBuilderService(
            groupChatService: agentGroupChatService,
            projectsService: localProjectsService,
            connectorService: localConnectorService,
            agentServices: agentServices,
            skillLibrary: agentSkillLibrary
        )
        let remoteFileService = NativeRemoteFileService(runtime: remoteConnectionService)
        self.remoteConnectionMetadataService = remoteConnectionMetadataService
        self.remoteConnectionService = remoteConnectionService
        self.remoteFileService = remoteFileService
        self.remoteConnectionWorkspaceStore = RemoteConnectionWorkspaceStore(
            terminalService: remoteConnectionService,
            fileService: remoteFileService
        )
        self.projectFilesystemService = NativeProjectFilesystemService(connector: localConnectorService)
        self.projectCodeNavigationService = NativeProjectCodeNavigationService(connector: localConnectorService)
        self.projectGitService = NativeProjectGitService(connector: localConnectorService)
        self.notepadService = NativeLocalAgentNotepadService(host: localAgentHost)
        self.wechatCompanionService = ChatOSWeChatCompanionService(client: apiClient)
        self.projectRunService = NativeProjectRunService(
            connector: localConnectorService,
            preferencesURL: RuntimeConfiguration.nativeConnectorStateURL
                .deletingLastPathComponent()
                .appendingPathComponent("ProjectRunSettings.json")
        )
        self.commandService = localAgentConversationService
        self.runtimeSettingsService = localAgentRuntimeSettingsService
        lifecycleObservers.bind(self)
        startVisualSessionMonitoring()
        restartTemporaryFileMaintenance()
        let connectorServicePreparationTask = Task { [weak self, localConnectorService] in
            await localConnectorService.setLocalAgentCompanionServices(
                host: localAgentHost,
                conversation: localAgentConversationService,
                messageTasks: localMessageTaskGraphService,
                askUser: localAskUserPromptService
            )
            await localConnectorService.setAgentGroupChatService(agentGroupChatService)
            await localConnectorService.setAgentGroupChatScheduler(agentGroupChatScheduler)
            await localConnectorService.setPluginConfigurationChangedHandler { [weak self] in
                await MainActor.run {
                    guard let self, let ownerUserID = self.authenticatedUserID else { return }
                    self.refreshLocalAgentControlPlane(ownerUserID: ownerUserID, force: true)
                    self.refreshPluginApplications()
                }
            }
            guard let self else { return }
            await localConnectorService.setCompanionRuntime(self)
        }
        localConnectorControl.setServicePreparationTask(connectorServicePreparationTask)
        localConnectorControl.setModelConfigurationChangedHandler { [weak self] in
            guard let self, let ownerUserID = authenticatedUserID else { return }
            mediaStudio.reloadModels()
            refreshLocalAgentControlPlane(ownerUserID: ownerUserID, force: true)
        }
        localConnectorControl.setPluginConfigurationChangedHandler { [weak self] in
            guard let self, let ownerUserID = authenticatedUserID else { return }
            refreshLocalAgentControlPlane(ownerUserID: ownerUserID, force: true)
        }
        machineResourcePressureMonitor.start()
        Task { await machineConcurrencyAllocator.start() }
        authentication.start()
        Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(60)) } catch { return }
                guard let self else { return }
                await memorySync.run(self, .automatic)
            }
        }
    }

}
