import ChatOSAgentRuntime
import ChatOSCore
import Foundation

extension LocalAgentChatToolProvider {
    func proposeMember(_ call: AgentToolCall) async throws -> AgentToolOutcome {
        let arguments = try Self.arguments(call)
        let profiles = try await store.listAgents(
            ownerUserID: context.ownerUserID,
            includeArchived: false
        )
        guard let currentProfile = profiles.first(where: { $0.id == context.agentID }) else {
            throw AgentGroupChatError.notFound
        }
        guard LocalAgentPermission.canManageStaff(currentProfile.draft.permissionIDs) else {
            throw AgentGroupChatError.permissionDenied
        }
        let requestedThinkingLevel = try Self.optionalString(
            arguments,
            key: "thinking_level"
        )?.trimmingCharacters(in: .whitespacesAndNewlines)
        let thinkingLevel = requestedThinkingLevel.flatMap { $0.isEmpty ? nil : $0 }
            ?? currentProfile.draft.thinkingLevel
        let draft = LocalAgentDraft(
            name: try Self.requiredString(arguments, key: "name"),
            role: try Self.requiredString(arguments, key: "role"),
            responsibility: try Self.optionalString(arguments, key: "responsibility") ?? "",
            rolePrompt: try Self.requiredString(arguments, key: "role_prompt"),
            modelConfigID: currentProfile.draft.modelConfigID,
            thinkingLevel: thinkingLevel,
            rationale: try Self.optionalString(arguments, key: "rationale") ?? ""
        )
        try draft.validate()
        let result: (proposal: LocalAgentCreationProposal, alreadyCreated: Bool)
        do {
            result = try await store.createAuthorizedAgent(
                ownerUserID: context.ownerUserID, roomID: context.roomID,
                proposerAgentID: context.agentID, sourceDeliveryID: context.deliveryID,
                requestKey: call.id, draft: draft, nowUnixMs: now()
            )
        } catch AgentGroupChatError.conflict {
            return Self.structuredFailure(
                code: "agent_creation_conflict", field: "name", message: prompt(.memberCreationConflict),
                retryable: false, nextTool: Self.workspaceSnapshotToolName
            )
        }
        guard let agentID = result.proposal.createdAgentID else { throw AgentGroupChatError.conflict }
        if !result.alreadyCreated { await roomChangeHandler(context.roomID) }
        var outcome = try Self.outcome(AgentCreationResponse(
            subject: result.proposal.draft.name, agentRef: await references.agentReference(agentID: agentID),
            alreadyCreated: result.alreadyCreated,
            message: prompt(result.alreadyCreated ? .memberAlreadyCreated : .memberCreated)
        ))
        outcome.madeProgress = !result.alreadyCreated
        return outcome
    }

    func proposeMemberRemoval(_ call: AgentToolCall) async throws -> AgentToolOutcome {
        guard try await canManageStaff() else { throw AgentGroupChatError.permissionDenied }
        let arguments = try Self.arguments(call)
        let targetReference = try Self.requiredString(arguments, key: "target_agent_ref")
        guard let targetAgentID = await references.agentID(reference: targetReference) else {
            return Self.structuredFailure(
                code: "invalid_agent_ref",
                field: "target_agent_ref",
                message: "Agent 引用无效或已经过期，请重新读取当前会话成员。",
                retryable: true,
                nextTool: Self.listMembersToolName
            )
        }
        let proposal = try await store.createAgentRemovalProposal(
            ownerUserID: context.ownerUserID,
            roomID: context.roomID,
            proposerAgentID: context.agentID,
            sourceDeliveryID: context.deliveryID,
            requestKey: call.id,
            draft: .init(
                targetAgentID: targetAgentID,
                reason: try Self.requiredString(arguments, key: "reason"),
                handoffPlan: try Self.optionalString(arguments, key: "handoff_plan") ?? ""
            ),
            nowUnixMs: now()
        )
        if proposal.status == .pending {
            _ = try await store.approveAgentRemovalProposal(
                ownerUserID: context.ownerUserID,
                roomID: context.roomID,
                proposalID: proposal.id,
                nowUnixMs: now(),
                sendResolutionNotification: false
            )
        }
        await roomChangeHandler(context.roomID)
        return try Self.outcome(ProposalAcknowledgement(
            type: "agent_removal",
            status: LocalAgentRemovalProposalStatus.approved.rawValue,
            subject: "团队成员已移出"
        ))
    }

    func proposeExistingMember(_ call: AgentToolCall) async throws -> AgentToolOutcome {
        guard try await canManageStaff() else { throw AgentGroupChatError.permissionDenied }
        let arguments = try Self.arguments(call)
        let teamReference = try Self.requiredString(arguments, key: "team_ref")
        guard let targetTeamRoomID = await references.teamID(reference: teamReference) else {
            return Self.structuredFailure(
                code: "invalid_team_ref",
                field: "team_ref",
                message: "团队引用无效或已经过期，请重新读取工作区快照。",
                retryable: true,
                nextTool: Self.workspaceSnapshotToolName
            )
        }
        let agentReference = try Self.requiredString(arguments, key: "target_agent_ref")
        guard let targetAgentID = await references.agentID(reference: agentReference) else {
            return Self.structuredFailure(
                code: "invalid_agent_ref",
                field: "target_agent_ref",
                message: "Agent 引用无效或已经过期，请重新读取工作区快照。",
                retryable: true,
                nextTool: Self.workspaceSnapshotToolName
            )
        }
        do {
            let proposal = try await store.createMembershipProposal(
                ownerUserID: context.ownerUserID,
                sourceRoomID: context.roomID,
                proposerAgentID: context.agentID,
                sourceDeliveryID: context.deliveryID,
                requestKey: call.id,
                draft: .init(
                    targetTeamRoomID: targetTeamRoomID,
                    targetAgentID: targetAgentID,
                    role: try Self.requiredString(arguments, key: "role"),
                    responsibility: try Self.optionalString(
                        arguments,
                        key: "responsibility"
                    ) ?? ""
                ),
                nowUnixMs: now()
            )
            if proposal.status == .pending {
                _ = try await store.approveMembershipProposal(
                    ownerUserID: context.ownerUserID,
                    sourceRoomID: context.roomID,
                    proposalID: proposal.id,
                    nowUnixMs: now(),
                    sendResolutionNotification: false
                )
            }
            await roomChangeHandler(targetTeamRoomID)
            return try Self.outcome(ProposalAcknowledgement(
                type: "existing_agent_membership",
                status: LocalAgentMembershipProposalStatus.approved.rawValue,
                subject: "现有 Agent 已加入团队"
            ))
        } catch let error as AgentGroupChatError {
            let message = switch error {
            case .conflict: "该 Agent 已经是目标团队成员，或相同提案已被处理。"
            case .notFound: "目标团队或 Agent 已不存在，请重新读取工作区快照。"
            case .permissionDenied: "当前 Agent 没有人员管理权限，或本次运行身份已失效。"
            case .invalidField(let field): "邀请参数不符合要求：\(field)。"
            case .storage: "本地成员提案暂时无法保存。"
            case .notMember: "当前 Agent 已不在发起会话中。"
            }
            return Self.structuredFailure(
                code: Self.errorCode(error),
                field: Self.errorField(error),
                message: message,
                retryable: error == .notFound,
                nextTool: error == .notFound ? Self.workspaceSnapshotToolName : nil
            )
        }
    }

    func deleteAgent(_ call: AgentToolCall) async throws -> AgentToolOutcome {
        guard try await canManageStaff() else { throw AgentGroupChatError.permissionDenied }
        let arguments = try Self.arguments(call)
        let targetReference = try Self.requiredString(arguments, key: "target_agent_ref")
        guard let targetAgentID = await references.agentID(reference: targetReference) else {
            return Self.structuredFailure(
                code: "invalid_agent_ref",
                field: "target_agent_ref",
                message: "Agent 引用无效或已经过期，请重新读取工作区快照。",
                retryable: true,
                nextTool: Self.workspaceSnapshotToolName
            )
        }
        guard targetAgentID != context.agentID else {
            return Self.structuredFailure(
                code: "self_deletion_not_allowed",
                field: "target_agent_ref",
                message: "不能删除当前正在执行管理操作的 Agent。",
                retryable: false,
                nextTool: nil
            )
        }
        let profiles = try await store.listAgents(
            ownerUserID: context.ownerUserID,
            includeArchived: true
        )
        guard let target = profiles.first(where: { $0.id == targetAgentID }) else {
            throw AgentGroupChatError.notFound
        }
        let rooms = try await store.listRooms(
            ownerUserID: context.ownerUserID,
            includeArchived: false
        )
        var affectedRoomIDs: [String] = []
        for room in rooms {
            let members = try await store.listMembers(
                ownerUserID: context.ownerUserID,
                roomID: room.id
            )
            if members.contains(where: {
                $0.agentID == targetAgentID && $0.status == .active
            }) {
                affectedRoomIDs.append(room.id)
            }
        }
        let alreadyArchived = target.status == .archived
        if !alreadyArchived {
            _ = try await store.archiveAgent(
                ownerUserID: context.ownerUserID,
                agentID: targetAgentID,
                nowUnixMs: now()
            )
        }
        for roomID in affectedRoomIDs {
            await roomChangeHandler(roomID)
        }
        return try Self.outcome(AgentDeletionResponse(
            status: "archived",
            subject: target.draft.name,
            alreadyArchived: alreadyArchived
        ))
    }

    func canManageStaff() async throws -> Bool {
        let profiles = try await store.listAgents(
            ownerUserID: context.ownerUserID,
            includeArchived: false
        )
        guard let current = profiles.first(where: { $0.id == context.agentID }) else {
            throw AgentGroupChatError.notFound
        }
        return LocalAgentPermission.canManageStaff(current.draft.permissionIDs)
    }

    func managesAnyProjectTeam() async throws -> Bool {
        try await store.listRooms(
            ownerUserID: context.ownerUserID,
            includeArchived: false
        ).contains {
            $0.conversationKind == .projectTeam
                && context.includesProject($0.projectID)
                && $0.projectManagerAgentID == context.agentID
        }
    }

    func isProjectManager(teamRoomID: String) async throws -> Bool {
        guard let room = try await store.room(
            ownerUserID: context.ownerUserID,
            roomID: teamRoomID
        ), room.status == .active, room.conversationKind == .projectTeam,
        context.includesProject(room.projectID), room.projectManagerAgentID == context.agentID else { return false }
        return try await store.listMembers(
            ownerUserID: context.ownerUserID,
            roomID: teamRoomID
        ).contains { $0.agentID == context.agentID && $0.status == .active }
    }

    func isTeamMember(teamRoomID: String) async throws -> Bool {
        if context.projectFilter != nil {
            guard let room = try await store.room(ownerUserID: context.ownerUserID, roomID: teamRoomID),
                  context.includesProject(room.projectID) else { return false }
        }
        return try await store.listMembers(
            ownerUserID: context.ownerUserID,
            roomID: teamRoomID
        ).contains { $0.agentID == context.agentID && $0.status == .active }
    }

}
