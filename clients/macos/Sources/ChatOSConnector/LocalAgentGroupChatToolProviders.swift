import ChatOSAgentRuntime
import ChatOSCore

extension LocalAgentGroupChatScheduler {
    public static func additionalProviders(
        agentGroupChatService: NativeAgentGroupChatService,
        localProjectsService: NativeLocalProjectsService,
        localConnectorService: NativeLocalConnectorService,
        notepadService: NativeLocalAgentNotepadService,
        directProjectTasks: NativeLocalAgentDirectProjectTasks?
    ) -> AdditionalToolProviderFactory {
        { profile, member, runContext, productSkillSession in
            var providers: [any AgentToolProvider] = []
            if runContext.lane == .manager, runContext.selectedProjects?.isEmpty == false {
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
            if runContext.lane == .manager, runContext.selectedProjects != nil {
                providers.append(LocalAgentDirectNotepadTools(
                    context: runContext, store: try await agentGroupChatService.store(),
                    service: notepadService, productSkills: productSkillSession
                ))
            }
            // Project management requires an explicit grant even when file tools are available.
            if runContext.lane == .manager,
               LocalAgentPermission.canAccessLocalProjects(profile.draft.permissionIDs) {
                let store = try await agentGroupChatService.store()
                let registry = try await localProjectsService.registry()
                let projects = try await registry.list(
                    ownerUserID: runContext.ownerUserID,
                    includeInactive: false
                )
                providers.append(LocalAgentProjectToolProvider(
                    store: store,
                    projects: projects,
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
    }
}
