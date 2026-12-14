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
    public static let todoAcceptanceUpdateToolName = "todo_acceptance_update"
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
    let professions: [LocalAgentProfessionDefinition]
    let limits: AgentGroupChatRoutingLimits
    let now: @Sendable () -> Int64
    let references: LocalAgentRunReferenceVault
    let todoPluginOptions: [LocalAgentTodoPluginOption]
    let todoCancellationHandler: @Sendable (String) async -> Void
    let roomChangeHandler: @Sendable (String) async -> Void
    let progressiveSkills: LocalAgentProgressiveSkillSession
    let productSkills: ProductToolSkillSession
    let managerInboxSession: LocalAgentManagerInboxSession
    let progressiveCommunication: Bool
    var inboxToolForRun: String { progressiveCommunication ? Self.inboxToolName : Self.readAllUnreadToolName }

    public init(
        store: any AgentGroupChatStore,
        context: LocalAgentChatRunContext,
        professions: [LocalAgentProfessionDefinition] = LocalAgentSkillCatalog.professions,
        progressiveSkillSnapshot: LocalAgentProgressiveSkillSnapshot? = nil,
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
        self.professions = professions
        self.progressiveSkills = LocalAgentProgressiveSkillSession(
            snapshot: progressiveSkillSnapshot
        )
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

    public func definitions() async throws -> [AgentToolDefinition] {
        var definitions = Self.toolDefinitions
        guard let delivery = try await store.delivery(
            ownerUserID: context.ownerUserID,
            deliveryID: context.deliveryID
        ) else { throw AgentGroupChatError.notFound }
        if delivery.lane == .executor {
            let executorTools: Set<String> = [
                Self.todoGetContextToolName,
                Self.todoProgressAppendToolName,
                Self.todoAcceptanceUpdateToolName,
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
        let executorOnly: Set<String> = [
            Self.todoGetContextToolName,
            Self.todoProgressAppendToolName,
            Self.todoAcceptanceUpdateToolName,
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
        if progressiveCommunication {
            definitions.removeAll { [Self.completeHeartbeatToolName, Self.todoScheduleStateToolName].contains($0.name) }
            if let index = definitions.firstIndex(where: { $0.name == Self.readAllUnreadToolName }) {
                definitions[index].name = Self.inboxToolName
                definitions[index].description = "分页读取本轮待处理收件箱。wake_context 返回触发消息及当前会话范围内的近期历史和引用摘录；历史正文按原发送者和时间提供。分页读完后仍可通过 wake_context 查看本轮触发消息。"
            }
            if let index = definitions.firstIndex(where: { $0.name == Self.agentSkillActivateToolName }) {
                definitions[index].description = "打开能力目录中指定的 Skill。提供 tool_names 来展开本次需要的工具。省略时读取 Skill 说明。"
                definitions[index].schema = Data(#"{"type":"object","properties":{"skill_ref":{"type":"string","minLength":1,"maxLength":240},"tool_names":{"type":"array","minItems":1,"maxItems":4,"uniqueItems":true,"items":{"type":"string","minLength":1,"maxLength":120}}},"required":["skill_ref"],"additionalProperties":false}"#.utf8)
            }
            definitions.append(.init(
                name: Self.readMessagesToolName,
                description: "读取聊天历史，包括已读消息。默认当前会话。scope=accessible 可发现和搜索自己有权读取的会话，包括 Agent 私聊。可用 conversation_ref 打开具体会话。query 只用于搜索消息正文。首次省略 cursor 和 before_message_ref。翻页时只传上一页返回的 next_cursor 作为 cursor，并保持同一查询。",
                schema: Data(#"{"type":"object","properties":{"scope":{"type":"string","enum":["current","accessible"]},"conversation_ref":{"type":"string","minLength":1,"maxLength":600},"query":{"type":"string","minLength":1,"maxLength":240},"cursor":{"type":"string","minLength":1,"maxLength":1500},"before_message_ref":{"type":"string","minLength":1,"maxLength":600},"limit":{"type":"integer","minimum":1,"maximum":200}},"additionalProperties":false}"#.utf8)
            ))
        }
        if context.selectedProjects != nil {
            let legacyInboxTools = [Self.bootstrapToolName, Self.readUnreadToolName, Self.markReadToolName]
            definitions.removeAll { legacyInboxTools.contains($0.name) }
        }
        return try await skillBoundDefinitions(definitions)
    }

    public func execute(_ call: AgentToolCall) async throws -> AgentToolOutcome {
        do {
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
    /// acceptance and optimistic-concurrency check owned by this provider.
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
        case Self.todoAcceptanceUpdateToolName:
            return try await updateTodoAcceptance(call)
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
                    "description": "省略时继承当前 Agent 的思考等级；创建时会按实际模型能力重新校验。",
                ],
                "profession_key": [
                    "type": "string",
                    "enum": professions.map(\.key),
                    "description": professions.map { "\($0.key)=\($0.label)" }.joined(separator: "；"),
                ],
                "rationale": ["type": "string", "maxLength": 4_000],
            ],
            "required": ["name", "role", "role_prompt", "profession_key"],
            "additionalProperties": false,
        ]
        return .init(
            name: Self.proposeMemberToolName,
            description: "使用已授予的人员管理权限直接创建新 Agent，同时保留已批准的审计记录，不再等待 Human 逐项确认。必须从客户端目录选择职业；模型配置由客户端继承并透传，AI 不填写模型 ID；thinking_level 省略时继承当前 Agent。",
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
        case createDocumentToolName, markReadToolName, sendMessageToolName,
             completeHeartbeatToolName, completeManagerCycleToolName:
            ProductToolSkillBindingID.collaborationMessaging
        case proposeMemberToolName, proposeExistingMemberToolName,
             proposeMemberRemovalToolName, deleteAgentToolName:
            ProductToolSkillBindingID.agentStaffing
        case todoListToolName, todoScheduleStateToolName, todoStartNextToolName,
             todoAddToolName, todoUpdateToolName, todoReorderToolName,
             todoExecutionOptionsToolName, todoDependencyOptionsToolName:
            ProductToolSkillBindingID.todoPlanning
        case todoGetContextToolName, todoProgressAppendToolName, todoAcceptanceUpdateToolName,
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
        ToolSkillCoverageCatalog.product.audit(Self.toolDefinitions.map {
            .init(
                providerID: ProductToolProviderID.localAgentChat,
                toolName: $0.name,
                skillBindingID: skillBindingID(for: $0.name)
            )
        })
    }
}
