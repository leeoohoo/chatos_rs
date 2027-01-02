import ChatOSAgentRuntime
import ChatOSCore
import Foundation

/// One identity-bound session on the local Relay MCP. Tool arguments can never select another
/// account, project, room, Agent, delivery or Memory identity.
public struct LocalAgentChatToolProvider: AgentToolProvider, Sendable {
    public static let bootstrapToolName = "relay_bootstrap"
    public static let workspaceSnapshotToolName = "agent_workspace_snapshot"
    public static let getTriggerToolName = "chat_get_trigger"
    public static let listMembersToolName = "chat_list_members"
    public static let readUnreadToolName = "chat_read_unread"
    public static let readAllUnreadToolName = "chat_read_all_unread"
    public static let inboxToolName = "chat_read_inbox"
    public static let readMessagesToolName = "chat_read_messages"
    public static let readAttachmentToolName = "chat_read_attachment"
    public static let createMediaToolName = "chat_media_create"
    public static let createDocumentToolName = "chat_document_create"
    public static let markReadToolName = "chat_mark_read"
    public static let proposeMemberToolName = "agent_propose_member"
    public static let proposeExistingMemberToolName = "agent_propose_existing_member"
    public static let proposeMemberRemovalToolName = "agent_propose_member_removal"
    public static let deleteAgentToolName = "agent_delete"
    public static let sendMessageToolName = "chat_send_message"
    public static let completeHeartbeatToolName = "chat_heartbeat_complete"
    public static let completeManagerCycleToolName = "agent_cycle_complete"
    public static let todoListToolName = "todo_list"
    public static let todoScheduleStateToolName = "todo_schedule_state"
    public static let todoStartNextToolName = "todo_start_next"
    public static let todoAddToolName = "todo_add"
    public static let todoUpdateToolName = "todo_update"
    public static let todoReorderToolName = "todo_reorder"
    public static let todoExecutionOptionsToolName = "todo_execution_options"
    public static let todoDependencyOptionsToolName = "todo_dependency_options"
    public static let todoGetContextToolName = "todo_get_context"
    public static let todoProgressAppendToolName = "todo_progress_append"
    public static let todoReadProgressToolName = "todo_read_progress"
    public static let todoCompleteToolName = "todo_complete"
    public static let todoBlockToolName = "todo_block"
    public static let teamAssetListToolName = "team_asset_list"
    public static let teamAssetGetToolName = "team_asset_get"
    public static let teamAssetCreateToolName = "team_asset_create"
    public static let teamAssetUpdateToolName = "team_asset_update"
    public static let teamAssetArchiveToolName = "team_asset_archive"
    public static let teamAssetReviewListToolName = "team_asset_review_list"
    public static let teamAssetReviewResolveToolName = "team_asset_review_resolve"
    public static let projectDashboardGetToolName = "project_dashboard_get"
    public static let projectDashboardUpdateToolName = "project_dashboard_update"
    public static let agentSkillActivateToolName = "agent_skill_activate"
    public static let agentSkillReadResourceToolName = "agent_skill_read_resource"
    let store: any AgentGroupChatStore
    let context: LocalAgentChatRunContext
    let limits: AgentGroupChatRoutingLimits
    let now: @Sendable () -> Int64
    let references: LocalAgentRunReferenceVault
    var projectFiles: LocalAgentDirectProjectTools?
    var documentPlugin: ChatAttachmentDocument.Plugin?
    let todoPluginOptions: [LocalAgentTodoPluginOption]
    let todoCancellationHandler: @Sendable (String) async -> Void
    let roomChangeHandler: @Sendable (String) async -> Void
    let productSkills: ProductToolSkillSession
    let managerInboxSession: LocalAgentManagerInboxSession
    let progressiveCommunication: Bool

    func prompt(_ key: LocalAgentPromptTemplate, values: [String: String] = [:]) -> String {
        LocalAgentPromptCatalog.render(key, language: productSkills.promptLanguage, values: values)
    }

    static func inboxName(progressive: Bool) -> String { progressive ? inboxToolName : readAllUnreadToolName }
    var inboxToolForRun: String { Self.inboxName(progressive: progressiveCommunication) }

    public init(
        store: any AgentGroupChatStore,
        context: LocalAgentChatRunContext,
        progressiveCommunication: Bool = false,
        productSkillSession: ProductToolSkillSession = .init(),
        todoPluginOptions: [LocalAgentTodoPluginOption] = [],
        limits: AgentGroupChatRoutingLimits = .init(),
        todoCancellationHandler: @escaping @Sendable (String) async -> Void = { _ in },
        roomChangeHandler: @escaping @Sendable (String) async -> Void = { _ in },
        documentDraftDirectoryURL: URL,
        now: @escaping @Sendable () -> Int64 = {
            Int64(Date().timeIntervalSince1970 * 1_000)
        }
    ) throws {
        try limits.validate()
        self.store = store
        self.context = context
        self.productSkills = productSkillSession
        self.progressiveCommunication = progressiveCommunication
        self.managerInboxSession = LocalAgentManagerInboxSession()
        self.limits = limits
        self.now = now
        self.references = LocalAgentRunReferenceVault(
            documentDraftDirectoryURL: documentDraftDirectoryURL,
            runContext: context,
            pluginOptions: todoPluginOptions
        )
        self.todoPluginOptions = todoPluginOptions
        self.todoCancellationHandler = todoCancellationHandler
        self.roomChangeHandler = roomChangeHandler
    }

    /// Use the same grant for discovery and invocation, including calls restored from a checkpoint.
    private func permitsCommunicationTool(_ name: String, grants: Set<AgentMessageTool>) -> Bool {
        switch name {
        case Self.listMembersToolName:
            return grants.contains(.roomMembers) || context.selectedProjects == nil
        case Self.bootstrapToolName, Self.readUnreadToolName, Self.markReadToolName:
            return context.selectedProjects == nil && grants.contains(.workspace)
        case Self.readAllUnreadToolName, Self.inboxToolName:
            return grants.contains(.conversation) && (name == inboxToolForRun || context.selectedProjects == nil)
        case Self.sendMessageToolName, Self.completeManagerCycleToolName, Self.readMessagesToolName,
             Self.readAttachmentToolName, Self.createDocumentToolName, Self.createMediaToolName,
             Self.agentSkillActivateToolName, Self.agentSkillReadResourceToolName:
            return grants.contains(.conversation)
        default:
            return grants.contains(.workspace)
        }
    }

    public func definitions() async throws -> [AgentToolDefinition] {
        var definitions = Self.toolDefinitions(language: productSkills.promptLanguage)
        guard let delivery = try await store.delivery(
            ownerUserID: context.ownerUserID,
            deliveryID: context.deliveryID
        ) else { throw AgentGroupChatError.notFound }
        if context.isGroupChat, delivery.lane != .manager { throw AgentGroupChatError.permissionDenied }
        if delivery.lane == .executor {
            let executorTools: Set<String> = [
                Self.todoGetContextToolName,
                Self.todoProgressAppendToolName,
                Self.todoCompleteToolName,
                Self.todoBlockToolName,
                Self.teamAssetListToolName,
                Self.teamAssetGetToolName,
                Self.agentSkillActivateToolName,
                Self.agentSkillReadResourceToolName,
            ]
            return try await skillBoundDefinitions(
                definitions.filter { executorTools.contains($0.name) }
            )
        }
        if progressiveCommunication {
            definitions.removeAll { [Self.completeHeartbeatToolName, Self.todoScheduleStateToolName].contains($0.name) }
            if let index = definitions.firstIndex(where: { $0.name == Self.readAllUnreadToolName }) {
                definitions[index].name = Self.inboxToolName
                definitions[index].description = prompt(.progressiveInbox)
            }
            if let index = definitions.firstIndex(where: { $0.name == Self.agentSkillActivateToolName }) {
                definitions[index].description = prompt(.progressiveActivate)
                definitions[index].schema = Data(#"{"type":"object","properties":{"skill_ref":{"type":"string","minLength":1,"maxLength":240},"tool_names":{"type":"array","items":{"type":"string","minLength":1,"maxLength":120}}},"required":["skill_ref"],"additionalProperties":false}"#.utf8)
            }
            definitions.append(try historyDefinition())
        }
        definitions.append(try mediaDefinition(canReadFiles: projectFiles != nil))
        let grants = context.messageTools
        if grants.contains(.roomMembers) {
            definitions.append(.init(
                name: Self.listMembersToolName,
                description: prompt(.groupMembers),
                schema: Data(#"{"type":"object","properties":{},"additionalProperties":false}"#.utf8)
            ))
        }
        definitions.removeAll { !permitsCommunicationTool($0.name, grants: grants) }
        if grants.contains(.roomMembers) { definitions = try definitions.map(groupDefinition) }
        if context.selectedProjects != nil, grants.contains(.tasks),
           let index = definitions.firstIndex(where: { $0.name == Self.completeManagerCycleToolName }) {
            definitions[index].description = prompt(.messageComplete)
            definitions[index].schema = AgentRequestReport.receiptSchema
            definitions[index].modelSchema = AgentRequestReport.cycleSchema
        }
        if grants.contains(.personalTools), projectFiles != nil, context.selectedProjects?.isEmpty == false,
           let index = definitions.firstIndex(where: { $0.name == Self.createDocumentToolName }) {
            definitions[index] = try projectDocumentDefinition(definitions[index])
        }
        if grants.contains(.workspace) {
            definitions = try await workspaceDefinitions(definitions, delivery: delivery)
        }
        return try await skillBoundDefinitions(definitions)
    }

    private func workspaceDefinitions(
        _ tools: [AgentToolDefinition], delivery: ProjectAgentDelivery
    ) async throws -> [AgentToolDefinition] {
        var definitions = tools
        let executorOnly: Set<String> = [
            Self.todoGetContextToolName,
            Self.todoProgressAppendToolName,
            Self.todoCompleteToolName,
            Self.todoBlockToolName,
        ]
        definitions.removeAll { executorOnly.contains($0.name) }
        if delivery.triggerKind != .heartbeat {
            definitions.removeAll { $0.name == Self.completeHeartbeatToolName }
        }
        if !(try await canManageStaff()) {
            definitions = definitions.filter {
                $0.name != Self.proposeMemberToolName
                    && $0.name != Self.proposeExistingMemberToolName
                    && $0.name != Self.proposeMemberRemovalToolName
                    && $0.name != Self.deleteAgentToolName
            }
        } else {
            definitions.removeAll { $0.name == Self.proposeMemberToolName }
            definitions.append(try memberProposalDefinition())
            if try await store.room(
                ownerUserID: context.ownerUserID,
                roomID: context.roomID
            )?.conversationKind.isDirect == true {
                definitions = definitions.filter { $0.name != Self.proposeMemberRemovalToolName }
            }
        }
        if !(try await managesAnyProjectTeam()) {
            let projectManagerOnly: Set<String> = [
                Self.todoAddToolName,
                Self.todoUpdateToolName,
                Self.todoReorderToolName,
                Self.todoExecutionOptionsToolName,
                Self.todoDependencyOptionsToolName,
                Self.teamAssetCreateToolName,
                Self.teamAssetUpdateToolName,
                Self.teamAssetArchiveToolName,
                Self.teamAssetReviewListToolName,
                Self.teamAssetReviewResolveToolName,
                Self.projectDashboardUpdateToolName,
            ]
            definitions.removeAll { projectManagerOnly.contains($0.name) }
        }
        return definitions
    }

    public func execute(_ call: AgentToolCall) async throws -> AgentToolOutcome {
        do {
            if context.lane == .manager {
                guard permitsCommunicationTool(call.name, grants: context.messageTools) else {
                    throw AgentGroupChatError.permissionDenied
                }
            } else if context.isGroupChat {
                throw AgentGroupChatError.permissionDenied
            }
            if let failure = try await productSkillGateFailure(for: call.name) {
                return failure
            }
            return try await executeIdentityBound(call)
        } catch let error as AgentGroupChatError {
            // Validation, authorization and optimistic-concurrency failures are known to have
            // rolled back locally. Returning them as tool failures lets the model correct its
            // plan instead of misclassifying a deterministic rejection as an unknown side effect.
            // Storage failures remain interruptions because COMMIT/I/O outcome can be uncertain.
            guard case .storage = error else {
                return Self.structuredFailure(
                    code: Self.errorCode(error),
                    field: Self.errorField(error),
                    message: error.localizedDescription,
                    retryable: error != .permissionDenied
                )
            }
            throw error
        }
    }

    /// Executes a team Executor tool after the Rust Host has already applied its immutable
    /// run-bound Product Skill policy. The native bridge still applies every identity, Todo,
    /// and optimistic-concurrency check owned by this provider.
    func executeFromNativeTeamExecutor(_ call: AgentToolCall) async throws -> AgentToolOutcome {
        guard NativeLocalAgentPlatformToolCatalog.teamExecutorToolNames.contains(call.name) else {
            return Self.structuredFailure(
                code: "team_executor_tool_not_allowed",
                field: "tool",
                message: "当前 Host Run 未授权这个团队执行工具。",
                retryable: false
            )
        }
        do {
            return try await executeIdentityBound(call)
        } catch let error as AgentGroupChatError {
            guard case .storage = error else {
                return Self.structuredFailure(
                    code: Self.errorCode(error),
                    field: Self.errorField(error),
                    message: error.localizedDescription,
                    retryable: error != .permissionDenied
                )
            }
            throw error
        }
    }

    private func executeIdentityBound(_ call: AgentToolCall) async throws -> AgentToolOutcome {
        switch call.name {
        case Self.bootstrapToolName:
            return try await bootstrap(call)
        case Self.workspaceSnapshotToolName:
            return try await workspaceSnapshot(call)
        case Self.getTriggerToolName:
            return try await getTrigger(call)
        case Self.listMembersToolName:
            return try await listMembers(call)
        case Self.readUnreadToolName:
            return try await readUnread(call)
        case Self.readAllUnreadToolName, Self.inboxToolName:
            return try await readAllUnread(call)
        case Self.readMessagesToolName:
            return try await readMessages(call)
        case Self.readAttachmentToolName:
            return try await readAttachment(call)
        case Self.createMediaToolName:
            return try await createMedia(call)
        case Self.createDocumentToolName:
            return try await createDocument(call)
        case Self.markReadToolName:
            return try await markRead(call)
        case Self.proposeMemberToolName:
            return try await proposeMember(call)
        case Self.proposeExistingMemberToolName:
            return try await proposeExistingMember(call)
        case Self.proposeMemberRemovalToolName:
            return try await proposeMemberRemoval(call)
        case Self.deleteAgentToolName:
            return try await deleteAgent(call)
        case Self.sendMessageToolName:
            return try await sendMessage(call)
        case Self.completeHeartbeatToolName:
            return try await completeHeartbeat(call)
        case Self.completeManagerCycleToolName:
            return try await completeManagerCycle(call)
        case Self.todoListToolName:
            return try await listTodos(call)
        case Self.todoScheduleStateToolName:
            return try await todoScheduleState(call)
        case Self.todoStartNextToolName:
            return try await startNextTodo(call)
        case Self.todoAddToolName:
            return try await addTodo(call)
        case Self.todoUpdateToolName:
            return try await updateTodo(call)
        case Self.todoReorderToolName:
            return try await reorderTodos(call)
        case Self.todoExecutionOptionsToolName:
            return try await todoExecutionOptions(call)
        case Self.todoDependencyOptionsToolName:
            return try await todoDependencyOptions(call)
        case Self.todoGetContextToolName:
            return try await todoGetContext(call)
        case Self.todoProgressAppendToolName:
            return try await appendTodoProgress(call)
        case Self.todoReadProgressToolName:
            return try await readTodoProgress(call)
        case Self.todoCompleteToolName:
            return try await completeTodo(call)
        case Self.todoBlockToolName:
            return try await blockTodo(call)
        case Self.teamAssetListToolName:
            return try await listTeamAssets(call)
        case Self.teamAssetGetToolName:
            return try await getTeamAsset(call)
        case Self.teamAssetCreateToolName:
            return try await createTeamAsset(call)
        case Self.teamAssetUpdateToolName:
            return try await updateTeamAsset(call)
        case Self.teamAssetArchiveToolName:
            return try await archiveTeamAsset(call)
        case Self.teamAssetReviewListToolName:
            return try await listTeamAssetReviews(call)
        case Self.teamAssetReviewResolveToolName:
            return try await resolveTeamAssetReview(call)
        case Self.projectDashboardGetToolName:
            return try await getProjectDashboard(call)
        case Self.projectDashboardUpdateToolName:
            return try await updateProjectDashboard(call)
        case Self.agentSkillActivateToolName:
            return try await activateAgentSkill(call)
        case Self.agentSkillReadResourceToolName:
            return try await readAgentSkillResource(call)
        default:
            return .failure("群聊工具不可用：\(call.name)")
        }
    }



    private func memberProposalDefinition() throws -> AgentToolDefinition {
        let schema: [String: Any] = [
            "type": "object",
            "properties": [
                "name": ["type": "string", "minLength": 1, "maxLength": 120],
                "role": ["type": "string", "minLength": 1, "maxLength": 160],
                "responsibility": ["type": "string", "maxLength": 8_000],
                "role_prompt": ["type": "string", "minLength": 1, "maxLength": 32_000],
                "thinking_level": [
                    "type": "string",
                    "enum": LocalAgentThinkingLevelCatalog.allValues.sorted(),
                    "description": prompt(.memberThinking),
                ],
                "rationale": ["type": "string", "maxLength": 4_000],
            ],
            "required": ["name", "role", "role_prompt"],
            "additionalProperties": false,
        ]
        return .init(
            name: Self.proposeMemberToolName,
            description: prompt(.memberProposal),
            schema: try JSONSerialization.data(withJSONObject: schema, options: [.sortedKeys]),
            effect: .write
        )
    }

    private func skillBoundDefinitions(
        _ definitions: [AgentToolDefinition]
    ) async throws -> [AgentToolDefinition] {
        var result: [AgentToolDefinition] = []
        var registeredBindingIDs = Set<String>()
        for var definition in definitions {
            guard let bindingID = Self.skillBindingID(for: definition.name) else {
                result.append(definition)
                continue
            }
            definition.providerID = ProductToolProviderID.localAgentChat
            definition.skillBindingID = bindingID
            result.append(definition)
            registeredBindingIDs.insert(bindingID)
        }
        for bindingID in registeredBindingIDs.sorted() {
            try await productSkills.register(
                providerID: ProductToolProviderID.localAgentChat,
                skillBindingID: bindingID
            )
        }
        return result
    }

    private func productSkillGateFailure(
        for toolName: String
    ) async throws -> AgentToolOutcome? {
        guard let bindingID = Self.skillBindingID(for: toolName),
              await productSkills.isRegistered(
                providerID: ProductToolProviderID.localAgentChat,
                skillBindingID: bindingID
              ) else { return nil }
        let missing = try await productSkills.missingSkills(
            providerID: ProductToolProviderID.localAgentChat,
            skillBindingID: bindingID
        )
        guard !missing.isEmpty else { return nil }
        let references = missing.map {
            ProductToolSkillSession.referencePrefix + $0
        }
        return .failure(
            "调用 \(toolName) 前必须先用 agent_skill_activate 激活 Skill："
                + references.joined(separator: ", ")
        )
    }

    private static func skillBindingID(for toolName: String) -> String? {
        switch toolName {
        case agentSkillActivateToolName, agentSkillReadResourceToolName:
            ProductToolSkillBindingID.agentSkillControlPlane
        case bootstrapToolName, workspaceSnapshotToolName, getTriggerToolName,
             listMembersToolName, readUnreadToolName, readAllUnreadToolName, inboxToolName,
             readMessagesToolName, readAttachmentToolName:
            ProductToolSkillBindingID.relayContext
        case createDocumentToolName, createMediaToolName, markReadToolName, sendMessageToolName,
             completeHeartbeatToolName, completeManagerCycleToolName:
            ProductToolSkillBindingID.collaborationMessaging
        case proposeMemberToolName, proposeExistingMemberToolName,
             proposeMemberRemovalToolName, deleteAgentToolName:
            ProductToolSkillBindingID.agentStaffing
        case todoListToolName, todoScheduleStateToolName, todoStartNextToolName,
             todoAddToolName, todoUpdateToolName, todoReorderToolName,
             todoExecutionOptionsToolName, todoDependencyOptionsToolName:
            ProductToolSkillBindingID.todoPlanning
        case todoGetContextToolName, todoProgressAppendToolName,
             todoReadProgressToolName,
             todoCompleteToolName, todoBlockToolName:
            ProductToolSkillBindingID.todoExecution
        case teamAssetListToolName, teamAssetGetToolName, teamAssetCreateToolName,
             teamAssetUpdateToolName, teamAssetArchiveToolName,
             teamAssetReviewListToolName, teamAssetReviewResolveToolName:
            ProductToolSkillBindingID.teamKnowledge
        case projectDashboardGetToolName, projectDashboardUpdateToolName:
            ProductToolSkillBindingID.projectDashboard
        default:
            nil
        }
    }

    public static func skillCoverageReport() -> ToolSkillCoverageReport {
        let names = Self.toolDefinitions.map(\.name) + [Self.createMediaToolName]
        return ToolSkillCoverageCatalog.product.audit(names.map {
            .init(
                providerID: ProductToolProviderID.localAgentChat,
                toolName: $0,
                skillBindingID: skillBindingID(for: $0)
            )
        })
    }
}
