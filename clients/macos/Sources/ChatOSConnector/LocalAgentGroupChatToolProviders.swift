import ChatOSAgentRuntime
import ChatOSCore

/// A conversation supplies a delivery and its grants, never a different Agent.
/// Providers share one assembly path and recheck dynamic grants when invoked.
enum AgentMessageTool: Sendable {
    case projectRead, tasks, terminal, personalTools, projectManagement, plugins, privateLogin
}

extension LocalAgentChatRunContext {
    var pluginWorkspaceID: String {
        guard isGroupChat else { return roomID }
        return "group-" + NativePluginManifestLoader.sha256(roomID + "\n" + agentID)
    }

    var messageTools: Set<AgentMessageTool> {
        guard lane == .manager else { return [] }
        guard let selection = selectedProjects else { return [.projectManagement] }
        var tools: Set<AgentMessageTool> = selection.isEmpty ? [] : [.projectRead]
        let personal = projectID == "direct:" + roomID
        guard personal || isGroupChat else { return tools }
        tools.insert(.plugins)
        if personal { tools.formUnion([.terminal, .personalTools, .projectManagement, .privateLogin]) }
        if tools.contains(.projectRead) || tools.contains(.terminal) { tools.insert(.tasks) }
        return tools
    }
}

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
            let grants = runContext.messageTools
            if grants.contains(.tasks), let directProjectTasks {
                providers.append(LocalAgentTaskTools(context: runContext, connector: localConnectorService,
                    productSkills: productSkillSession, taskService: directProjectTasks))
            }
            if grants.contains(.projectRead) || grants.contains(.personalTools) {
                let store = try await agentGroupChatService.store()
                providers.append(LocalAgentDirectProjectTools(
                    context: runContext, projectsService: localProjectsService, connector: localConnectorService,
                    productSkills: productSkillSession, workspaceID: {
                        try await directProjectTasks?.workspaceConversationID(owner: runContext.ownerUserID, room: runContext.roomID)
                    }, groupStore: store
                ))
            }
            if grants.contains(.personalTools), let selection = runContext.selectedProjects {
                let store = try await agentGroupChatService.store()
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
            if grants.contains(.projectManagement),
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
