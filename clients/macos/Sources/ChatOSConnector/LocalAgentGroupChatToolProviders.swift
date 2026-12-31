import ChatOSAgentRuntime
import ChatOSCore

/// A conversation supplies a delivery and its grants, never a different Agent.
/// Providers share one assembly path and recheck dynamic grants when invoked.
enum AgentMessageTool: Sendable {
    case conversation, roomMembers, workspace
    case projectRead, tasks, taskExecution, terminal, personalTools, projectManagement, plugins, privateLogin
}

extension LocalAgentChatRunContext {
    var pluginWorkspaceID: String {
        guard isGroupChat else { return roomID }
        return "group-" + NativePluginManifestLoader.sha256(roomID + "\n" + agentID)
    }

    var messageTools: Set<AgentMessageTool> {
        guard lane == .manager else { return [] }
        // Legacy team jobs do not carry a message project snapshot.
        guard let selection = selectedProjects else {
            return isGroupChat ? [.conversation, .roomMembers] : [.conversation, .workspace, .projectManagement]
        }
        var tools: Set<AgentMessageTool> = [.conversation, .plugins, .tasks]
        if isGroupChat {
            tools.insert(.roomMembers)
        } else if projectID == "direct:" + roomID {
            tools.formUnion([.workspace, .terminal, .personalTools, .projectManagement, .privateLogin])
        } else {
            return [.conversation, .workspace]
        }
        if !selection.isEmpty { tools.insert(.projectRead) }
        if tools.contains(.projectRead) || tools.contains(.terminal) { tools.insert(.taskExecution) }
        return tools
    }
}

extension PostgresAgentGroupChatStore {
    /// Recheck the stored run, trigger and membership together on the store actor.
    func directMessageGrants(_ context: LocalAgentChatRunContext) throws -> [String]? {
        let owner = context.ownerUserID
        guard try hasMessageGrant(.personalTools, context: context),
              try readRun(ownerUserID: owner, deliveryID: context.deliveryID)?.checkpoint.toolVisibility != nil
        else { return nil }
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
            let store = try await agentGroupChatService.store()
            let grants = runContext.messageTools
            if grants.contains(.tasks), let directProjectTasks {
                providers.append(LocalAgentTaskTools(context: runContext, connector: localConnectorService,
                    productSkills: productSkillSession, taskService: directProjectTasks,
                    computerFileGrant: profile.draft.permissionIDs.contains(LocalAgentPermission.computerFileReadWrite)))
            }
            if grants.contains(.projectRead) || grants.contains(.personalTools) {
                providers.append(LocalAgentDirectProjectTools(
                    context: runContext, projectsService: localProjectsService, connector: localConnectorService,
                    productSkills: productSkillSession, workspaceID: {
                        try await directProjectTasks?.workspaceConversationID(owner: runContext.ownerUserID, room: runContext.roomID)
                    }, groupStore: store
                ))
            }
            if grants.contains(.personalTools), let selection = runContext.selectedProjects {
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
