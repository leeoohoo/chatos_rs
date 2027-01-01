import ChatOSAgentRuntime
import ChatOSCore
import CryptoKit
import Foundation

extension LocalAgentChatToolProvider {
    static func sendIdentity(context: LocalAgentChatRunContext, call: AgentToolCall) -> ProjectAgentMessageSendIdentity {
        .init(
            key: NativePluginManifestLoader.sha256(context.runID + "\n" + call.id),
            signature: NativePluginManifestLoader.sha256(call.arguments)
        )
    }

    private func sendOutcome(for post: AgentGroupChatPostResult) async throws -> AgentToolOutcome {
        try Self.outcome(SendResponse(
            messageReference: await references.messageReference(roomID: post.message.roomID, messageID: post.message.id),
            completed: false, spawnedDeliveryCount: post.deliveries.count, routingStopReason: post.routingStopReason
        ))
    }

    func sendMessage(_ call: AgentToolCall) async throws -> AgentToolOutcome {
        if let replayed = await replayedSendOutcome(call) { return replayed }
        let sendIdentity = progressiveCommunication ? Self.sendIdentity(context: context, call: call) : nil
        if let sendIdentity, let durableStore = store as? PostgresAgentGroupChatStore,
           let posted = try await durableStore.replayAgentSend(ownerUserID: context.ownerUserID, identity: sendIdentity) {
            await roomChangeHandler(posted.message.roomID)
            return try await sendOutcome(for: posted)
        }
        if let feedback = Self.messagePayload(language: productSkills.promptLanguage).rejection(call.arguments) {
            return .failure(feedback)
        }
        let arguments = try Self.arguments(call)
        let content = try Self.optionalString(arguments, key: "content") ?? ""
        let lengthFailure = messageLengthFailure(content)
        await recordMessageAttempt(content, rejected: lengthFailure != nil)
        if let lengthFailure { return lengthFailure }
        let replyReference = try Self.optionalString(arguments, key: "reply_to_message_ref")
        let targetAgentReference = try Self.optionalString(arguments, key: "target_agent_ref")
        let teamReference = try Self.optionalString(arguments, key: "team_ref")
        if context.isGroupChat, teamReference != nil || targetAgentReference != nil {
            throw AgentGroupChatError.permissionDenied
        }
        let selectors = [replyReference, targetAgentReference, teamReference].compactMap { $0 }
        guard selectors.count <= 1 else {
            return Self.structuredFailure(
                code: "ambiguous_message_target",
                field: "message_target",
                message: prompt(.feedbackTarget),
                retryable: true,
                nextTool: Self.sendMessageToolName
            )
        }

        guard let delivery = try await store.delivery(
            ownerUserID: context.ownerUserID,
            deliveryID: context.deliveryID
        ), delivery.status == .running,
           delivery.roomID == context.roomID,
           delivery.targetAgentID == context.agentID,
           delivery.messageID == context.triggerMessageID,
           delivery.rootMessageID == context.rootMessageID else {
            return Self.structuredFailure(
                code: "agent_cycle_not_running",
                field: nil,
                message: prompt(.feedbackClosed),
                retryable: false
            )
        }

        let targetRoomID: String
        let replyMessage: ProjectAgentMessage?
        if let replyReference {
            guard let authority = await references.messageAuthority(reference: replyReference),
                  let message = try await store.message(
                    ownerUserID: context.ownerUserID,
                    roomID: authority.roomID,
                    messageID: authority.messageID
                  ) else {
                return Self.structuredFailure(
                    code: "invalid_message_ref",
                    field: "reply_to_message_ref",
                    message: prompt(.feedbackMessageRef),
                    retryable: true,
                    nextTool: inboxToolForRun
                )
            }
            targetRoomID = authority.roomID
            replyMessage = message
        } else if let targetAgentReference {
            guard let targetAgentID = await references.agentID(reference: targetAgentReference),
                  targetAgentID != context.agentID else {
                return Self.structuredFailure(
                    code: "invalid_agent_ref",
                    field: "target_agent_ref",
                    message: prompt(.feedbackAgentRef),
                    retryable: true,
                    nextTool: Self.workspaceSnapshotToolName
                )
            }
            do {
                let direct = try await store.openAgentDirect(
                    ownerUserID: context.ownerUserID,
                    initiatingAgentID: context.agentID,
                    targetAgentID: targetAgentID
                )
                targetRoomID = direct.id
                replyMessage = nil
            } catch AgentGroupChatError.notFound {
                return Self.structuredFailure(
                    code: "target_agent_unavailable",
                    field: "target_agent_ref",
                    message: prompt(.feedbackAgentGone),
                    retryable: true,
                    nextTool: Self.workspaceSnapshotToolName
                )
            }
        } else if let teamReference {
            guard let teamRoomID = await references.teamID(reference: teamReference),
                  let team = try await store.room(
                    ownerUserID: context.ownerUserID,
                    roomID: teamRoomID
                  ), team.status == .active, !team.isGroupChat, context.includesProject(team.projectID),
                  team.conversationKind == .projectTeam else {
                return Self.structuredFailure(
                    code: "invalid_team_ref",
                    field: "team_ref",
                    message: prompt(.feedbackTeamRef),
                    retryable: true,
                    nextTool: Self.workspaceSnapshotToolName
                )
            }
            targetRoomID = teamRoomID
            replyMessage = nil
        } else {
            guard let trigger = try await store.message(
                ownerUserID: context.ownerUserID,
                roomID: context.roomID,
                messageID: context.triggerMessageID
            ) else {
                return Self.structuredFailure(
                    code: "trigger_message_unavailable",
                    field: nil,
                    message: prompt(.feedbackTrigger),
                    retryable: true,
                    nextTool: inboxToolForRun
                )
            }
            targetRoomID = context.roomID
            replyMessage = trigger
        }

        if context.isGroupChat && targetRoomID != context.roomID { throw AgentGroupChatError.permissionDenied }
        let members = try await store.listMembers(
            ownerUserID: context.ownerUserID,
            roomID: targetRoomID
        )
        let activeMemberIDs = Set(members.filter { $0.status == .active }.map(\.agentID))
        guard activeMemberIDs.contains(context.agentID) else {
            return Self.structuredFailure(
                code: "target_conversation_not_accessible",
                field: nil,
                message: prompt(.feedbackNoAccess),
                retryable: true,
                nextTool: Self.workspaceSnapshotToolName
            )
        }
        let mentionReferences = try Self.optionalStringArray(arguments, key: "mention_agent_refs")
        var mentionAgentIDs: [String] = []
        for (index, reference) in mentionReferences.enumerated() {
            guard let agentID = await references.agentID(reference: reference) else {
                return Self.structuredFailure(
                    code: "invalid_agent_ref",
                    field: "mention_agent_refs[\(index)]",
                    message: prompt(.feedbackMentionRef),
                    retryable: true,
                    nextTool: context.isGroupChat ? Self.listMembersToolName : Self.workspaceSnapshotToolName
                )
            }
            guard activeMemberIDs.contains(agentID) else {
                return Self.structuredFailure(
                    code: "mention_not_in_target_conversation",
                    field: "mention_agent_refs[\(index)]",
                    message: context.isGroupChat
                        ? prompt(.feedbackGroupMention)
                        : prompt(.feedbackMention),
                    retryable: true,
                    nextTool: Self.sendMessageToolName
                )
            }
            if (context.isGroupChat || agentID != context.agentID), !mentionAgentIDs.contains(agentID) {
                mentionAgentIDs.append(agentID)
            }
        }

        if targetRoomID == context.roomID, !content.isEmpty,
           let feedback = try await LocalAgentCommunicationToolDisclosure.sendingSession?.checkSubmittedTasks(beforeSending: content) {
            return feedback
        }
        let resolution = try await resolveDocumentDrafts(arguments: arguments, targetRoomID: targetRoomID, callID: call.id)
        guard case let .ready(documentReferences, attachmentDrafts) = resolution else {
            if case let .failure(failure) = resolution { return failure }
            fatalError("unreachable document resolution")
        }
        let post: AgentGroupChatPostResult
        do {
            post = try await store.postMessage(
                ownerUserID: context.ownerUserID,
                roomID: targetRoomID,
                draft: .init(
                    senderKind: .agent,
                    senderID: context.agentID,
                    content: content,
                    mentionedAgentIDs: mentionAgentIDs,
                    replyToMessageID: replyMessage?.id,
                    sourceRunID: context.runID,
                    causationID: context.deliveryID,
                    // Quoting an older message cannot reset a group's routing budget.
                    rootMessageID: context.isGroupChat ? delivery.rootMessageID : replyMessage?.rootMessageID,
                    hopCount: min(64, (context.isGroupChat ? delivery.hopCount : replyMessage?.hopCount ?? context.hopCount) + 1),
                    attachments: attachmentDrafts,
                    selectedProjects: targetRoomID == context.roomID ? context.selectedProjects : nil,
                    sendIdentity: sendIdentity
                ),
                limits: limits
            )
        } catch AgentGroupChatError.notMember {
            await references.releaseDocuments(references: documentReferences, callID: call.id)
            return Self.structuredFailure(
                code: "target_conversation_not_accessible",
                field: nil,
                message: prompt(.feedbackMemberChanged),
                retryable: true,
                nextTool: inboxToolForRun
            )
        } catch {
            await references.releaseDocuments(references: documentReferences, callID: call.id)
            throw error
        }
        await references.consumeDocuments(references: documentReferences, callID: call.id)
        await recordSuccessfulMessage(content, documentCount: attachmentDrafts.count)
        await roomChangeHandler(targetRoomID)
        if context.selectedProjects == nil, let replyMessage {
            _ = try? await store.markMessagesRead(
                ownerUserID: context.ownerUserID,
                roomID: targetRoomID,
                agentID: context.agentID,
                throughMessageID: replyMessage.id,
                nowUnixMs: now()
            )
        }
        let outcome = try await sendOutcome(for: post)
        await recordSendOutcome(outcome, call: call)
        return outcome
    }

}
