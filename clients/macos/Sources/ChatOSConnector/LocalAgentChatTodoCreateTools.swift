import ChatOSAgentRuntime
import ChatOSCore
import Foundation

extension LocalAgentChatToolProvider {
    func addTodo(_ call: AgentToolCall) async throws -> AgentToolOutcome {
        let arguments = try Self.arguments(call)
        let teamReference = try Self.requiredString(arguments, key: "team_ref")
        guard let teamID = await references.teamID(reference: teamReference) else {
            return Self.structuredFailure(
                code: "invalid_team_ref",
                field: "team_ref",
                message: "团队选项无效或已经过期。请重新调用 todo_execution_options。",
                retryable: true,
                nextTool: Self.todoExecutionOptionsToolName
            )
        }
        guard try await isProjectManager(teamRoomID: teamID) else {
            return Self.structuredFailure(
                code: "project_manager_required",
                field: "team_ref",
                message: "只有该团队明确指定的项目经理可以创建和分配团队任务。",
                retryable: false
            )
        }
        let assigneeID: String
        if let assigneeReference = try Self.optionalString(arguments, key: "assignee_ref") {
            guard let authority = await references.assigneeAuthority(
                reference: assigneeReference
            ), authority.teamRoomID == teamID else {
                return Self.structuredFailure(
                    code: "invalid_assignee_ref",
                    field: "assignee_ref",
                    message: "负责人选项无效、已过期或不属于所选团队。请重新读取执行选项。",
                    retryable: true,
                    nextTool: Self.todoExecutionOptionsToolName
                )
            }
            assigneeID = authority.agentID
        } else {
            assigneeID = context.agentID
        }
        let teamMembers = try await store.listMembers(
            ownerUserID: context.ownerUserID,
            roomID: teamID
        )
        guard let assigneeMember = teamMembers.first(where: {
            $0.agentID == assigneeID && $0.status == .active
        }) else {
            return Self.structuredFailure(
                code: "invalid_assignee_ref",
                field: "assignee_ref",
                message: "负责人已不再是该团队的活跃成员，请重新读取执行选项。",
                retryable: true,
                nextTool: Self.todoExecutionOptionsToolName
            )
        }
        let profiles = try await store.listAgents(
            ownerUserID: context.ownerUserID,
            includeArchived: false
        )
        guard let assigneeProfile = profiles.first(where: { $0.id == assigneeID }) else {
            throw AgentGroupChatError.notFound
        }
        let dependencyReferences = try Self.optionalStringArray(
            arguments,
            key: "depends_on_todo_refs"
        )
        var dependencies: [LocalAgentTodoDependencyDraft] = []
        var dependencyIDs = Set<String>()
        for (index, reference) in dependencyReferences.enumerated() {
            guard let authority = await references.todoAuthority(reference: reference) else {
                return Self.structuredFailure(
                    code: "invalid_dependency_todo_ref",
                    field: "depends_on_todo_refs[\(index)]",
                    message: "前置任务引用无效或已经过期。请重新读取团队前置任务选项。",
                    retryable: true,
                    nextTool: Self.todoDependencyOptionsToolName
                )
            }
            guard authority.teamRoomID == teamID else {
                return Self.structuredFailure(
                    code: "cross_team_dependency",
                    field: "depends_on_todo_refs[\(index)]",
                    message: "前置任务必须与当前任务属于同一个项目团队。",
                    retryable: true,
                    nextTool: Self.todoDependencyOptionsToolName
                )
            }
            guard dependencyIDs.insert(authority.todoID).inserted else { continue }
            dependencies.append(.init(
                prerequisiteTodoID: authority.todoID,
                prerequisiteAgentID: authority.agentID
            ))
        }
        var sourceReferences = try Self.optionalStringArray(
            arguments,
            key: "source_message_refs"
        )
        // The current team's already-read human trigger is unambiguous. Never
        // substitute it for an invalid reference, a cross-room handoff or a wake.
        if sourceReferences.isEmpty, teamID == context.roomID, context.lane == .manager,
           let issued = await references.issuedMessageReference(roomID: teamID, messageID: context.triggerMessageID),
           let delivery = try await store.delivery(ownerUserID: context.ownerUserID, deliveryID: context.deliveryID),
           delivery.status == .running, delivery.roomID == teamID, delivery.targetAgentID == context.agentID,
           delivery.messageID == context.triggerMessageID,
           let trigger = try await store.message(ownerUserID: context.ownerUserID, roomID: teamID,
                                                 messageID: context.triggerMessageID),
           trigger.senderKind == .human, trigger.senderID == context.ownerUserID {
            sourceReferences = [issued]
        }
        guard !sourceReferences.isEmpty else {
            return Self.structuredFailure(
                code: "missing_source_messages",
                field: "source_message_refs",
                message: "Todo 必须关联至少一条本轮已经读取的来源消息。",
                retryable: true,
                nextTool: inboxToolForRun
            )
        }
        var sources: [LocalAgentTodoSourceDraft] = []
        var seenSources = Set<String>()
        for reference in sourceReferences where seenSources.insert(reference).inserted {
            guard let source = await references.messageAuthority(reference: reference) else {
                return Self.structuredFailure(
                    code: "invalid_source_message_ref",
                    field: "source_message_refs",
                    message: "来源消息引用不是当前 Run 的工具签发值、已损坏，或不属于当前 Agent。请调用 \(progressiveCommunication ? Self.inboxToolName : Self.getTriggerToolName) 核对来源，使用返回的 message_ref。",
                    retryable: true,
                    nextTool: progressiveCommunication ? Self.inboxToolName : Self.getTriggerToolName
                )
            }
            sources.append(.init(roomID: source.roomID, messageID: source.messageID))
        }
        let plan: LocalAgentTodoExecutionPlan
        switch try await resolveTodoPlan(arguments, previous: nil, assigneeProfile: assigneeProfile,
                                         assigneeMember: assigneeMember) {
        case .resolved(let value): plan = value
        case .rejected(let error): return error
        }
        let expectedOutputs = try Self.optionalStringArray(arguments, key: "expected_outputs")
        let executionContract = LocalAgentTodoExecutionContract(
            objective: try Self.optionalString(arguments, key: "objective") ?? "",
            scope: try Self.optionalString(arguments, key: "scope") ?? "",
            expectedOutputs: expectedOutputs,
            constraints: try Self.optionalStringArray(arguments, key: "constraints")
        )
        let createdAt = now()
        do {
            let primary = sources[0]
            let todo = try await store.createAgentTodo(
                ownerUserID: context.ownerUserID,
                agentID: assigneeID,
                requestKey: call.id,
                draft: .init(
                    title: try Self.requiredString(arguments, key: "title"),
                    detail: try Self.optionalString(arguments, key: "detail") ?? "",
                    priority: Int(try Self.optionalInteger(arguments, key: "priority") ?? 50),
                    teamRoomID: teamID,
                    sourceRoomID: primary.roomID,
                    sourceMessageID: primary.messageID,
                    additionalSources: Array(sources.dropFirst()),
                    dependencies: dependencies,
                    executionPlan: plan,
                    executionContract: executionContract,
                    creatorAgentID: context.agentID
                ),
                nowUnixMs: createdAt
            )
            if assigneeID != context.agentID {
                _ = try await store.enqueueAgentTodoReady(
                    ownerUserID: context.ownerUserID,
                    agentID: assigneeID,
                    todoID: todo.id,
                    nowUnixMs: createdAt
                )
            }
            return try Self.outcome(try await todoResponse(todo))
        } catch let error as AgentGroupChatError {
            return Self.structuredFailure(
                code: Self.errorCode(error),
                field: Self.errorField(error),
                message: error.localizedDescription,
                retryable: error != .permissionDenied
            )
        }
    }

}
