import ChatOSAgentRuntime
import ChatOSCore

extension PostgresAgentGroupChatStore {
    /// Recheck the stored run, trigger and membership together on the store actor.
    func directMessageGrants(_ context: LocalAgentChatRunContext) throws -> [String]? {
        let owner = context.ownerUserID
        guard context.lane == .manager, context.selectedProjects != nil,
              let delivery = try delivery(ownerUserID: owner, deliveryID: context.deliveryID),
              delivery.status == .running, delivery.lane == .manager, delivery.roomID == context.roomID,
              delivery.targetAgentID == context.agentID, delivery.messageID == context.triggerMessageID,
              let trigger = try message(ownerUserID: owner, roomID: context.roomID, messageID: delivery.messageID),
              trigger.senderKind == .human, trigger.senderID == owner, trigger.selectedProjects == context.selectedProjects,
              let run = try run(ownerUserID: owner, deliveryID: context.deliveryID),
              run.context == context, run.checkpoint.toolVisibility != nil else { return nil }
        return try activeDirectProfile(owner: owner, room: context.roomID, agent: context.agentID).draft.permissionIDs
    }
}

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
            if runContext.isGroupChat {
                guard runContext.lane == .manager, let selection = runContext.selectedProjects,
                      !selection.isEmpty else { return [] }
                let store = try await agentGroupChatService.store()
                return [LocalAgentDirectProjectTools(context: runContext, projectsService: localProjectsService,
                    connector: localConnectorService, productSkills: productSkillSession, groupStore: store)]
            }
            if runContext.lane == .manager, let selection = runContext.selectedProjects {
                let store = try await agentGroupChatService.store()
                providers.append(LocalAgentDirectProjectTools(
                    context: runContext,
                    projectsService: localProjectsService,
                    connector: localConnectorService,
                    productSkills: productSkillSession,
                    taskService: directProjectTasks
                ))
                if selection.isEmpty,
                   profile.draft.permissionIDs.contains(LocalAgentPermission.computerFileReadWrite) {
                    providers.append(LocalAgentDirectComputerFiles(
                        context: runContext, store: store, connector: localConnectorService, productSkills: productSkillSession
                    ))
                }
                providers.append(LocalAgentDirectNotepadTools(
                    context: runContext, store: store,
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
