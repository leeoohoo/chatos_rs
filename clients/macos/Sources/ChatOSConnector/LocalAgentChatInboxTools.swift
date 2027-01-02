import ChatOSAgentRuntime
import ChatOSCore
import Foundation

extension LocalAgentChatToolProvider {
    func bootstrap(_ call: AgentToolCall) async throws -> AgentToolOutcome {
        _ = try Self.arguments(call)
        guard let room = try await store.room(
            ownerUserID: context.ownerUserID,
            roomID: context.roomID
        ), room.id == context.roomID,
           let trigger = try await store.message(
            ownerUserID: context.ownerUserID,
            roomID: context.roomID,
            messageID: context.triggerMessageID
           ) else { throw AgentGroupChatError.notFound }
        let members = try await store.listMembers(
            ownerUserID: context.ownerUserID,
            roomID: context.roomID
        )
        guard let currentMember = members.first(where: { $0.agentID == context.agentID }) else {
            throw AgentGroupChatError.notMember
        }
        let agents = try await store.listAgents(
            ownerUserID: context.ownerUserID,
            includeArchived: false
        )
        let profiles = Dictionary(uniqueKeysWithValues: agents.map { ($0.id, $0) })
        guard let currentProfile = profiles[context.agentID] else {
            throw AgentGroupChatError.notFound
        }
        let unread = try await store.listUnreadMessages(
            ownerUserID: context.ownerUserID,
            roomID: context.roomID,
            agentID: context.agentID,
            limit: 20
        )
        let conversationReference = await references.conversationReference(roomID: room.id)
        var memberResponses: [MemberResponse] = []
        for member in members {
            memberResponses.append(MemberResponse(
                agentReference: await references.agentReference(agentID: member.agentID),
                name: profiles[member.agentID]?.draft.name ?? "Agent",
                role: member.draft.role,
                responsibility: member.draft.responsibility,
                isProjectManager: room.projectManagerAgentID == member.agentID
            ))
        }
        return try Self.outcome(BootstrapResponse(
            agent: .init(
                agentReference: await references.agentReference(agentID: currentProfile.id),
                name: currentProfile.draft.name,
                role: currentMember.draft.role,
                responsibility: currentMember.draft.responsibility,
                isProjectManager: room.projectManagerAgentID == currentProfile.id
            ),
            conversationReference: conversationReference,
            roomName: room.draft.name,
            roomGoal: room.draft.goal,
            trigger: await messageResponse(trigger, profiles: profiles),
            unread: await unreadResponse(unread, profiles: profiles),
            members: memberResponses
        ))
    }

    /// Account-local discovery is deliberately separate from `relay_bootstrap`: bootstrap is
    /// scoped to the current conversation, while this snapshot answers organization questions
    /// without exposing durable database identifiers to the model.
    func workspaceSnapshot(_ call: AgentToolCall) async throws -> AgentToolOutcome {
        _ = try Self.arguments(call)
        let profiles = try await store.listAgents(
            ownerUserID: context.ownerUserID,
            includeArchived: false
        )
        let profilesByID = Dictionary(uniqueKeysWithValues: profiles.map { ($0.id, $0) })
        // A team is created empty. The creating turn can verify it and invite members
        // without turning the creator into a member or granting it access to chat history.
        var createdTeams = Set<String>()
        if context.selectedProjects != nil, let agent = profilesByID[context.agentID],
           LocalAgentPermission.canAccessLocalProjects(agent.draft.permissionIDs) {
            let approvals = try await store.listTeamProposals(
                ownerUserID: context.ownerUserID, sourceRoomID: context.roomID, status: .approved
            )
            for approval in approvals where approval.proposerAgentID == context.agentID
                && approval.sourceDeliveryID == context.deliveryID {
                if let roomID = approval.createdRoomID { createdTeams.insert(roomID) }
            }
        }
        let rooms = try await store.listRooms(
            ownerUserID: context.ownerUserID,
            includeArchived: false
        )
        let activeMembers = try await store.listActiveMembers(ownerUserID: context.ownerUserID)
        let membersByRoomID = Dictionary(grouping: activeMembers, by: \.roomID)
        var teamResponses: [WorkspaceTeamResponse] = []
        var teamNamesByAgentID: [String: [String]] = [:]
        for room in rooms {
            let members = membersByRoomID[room.id] ?? []
            let isMember = members.contains { $0.agentID == context.agentID }
            guard context.includesProject(room.projectID) || createdTeams.contains(room.id) else { continue }
            if context.selectedProjects?.isEmpty == true, !isMember, !createdTeams.contains(room.id) { continue }
            var memberResponses: [WorkspaceTeamMemberResponse] = []
            for member in members {
                let profile = profilesByID[member.agentID]
                teamNamesByAgentID[member.agentID, default: []].append(room.draft.name)
                memberResponses.append(.init(
                    agentReference: await references.agentReference(agentID: member.agentID),
                    name: profile?.draft.name ?? "Agent",
                    role: member.draft.role,
                    responsibility: member.draft.responsibility,
                    isProjectManager: room.projectManagerAgentID == member.agentID
                ))
            }
            teamResponses.append(.init(
                teamReference: await references.teamReference(teamID: room.id),
                conversationReference: isMember ? await references.conversationReference(roomID: room.id) : nil,
                isCurrentAgentMember: isMember,
                projectReference: room.isGroupChat ? nil : await references.projectReference(projectID: room.projectID),
                name: room.draft.name,
                goal: room.draft.goal,
                hasProjectManager: room.projectManagerAgentID != nil,
                projectManager: room.projectManagerAgentID.flatMap {
                    profilesByID[$0]?.draft.name
                },
                members: memberResponses
            ))
        }
        var agentResponses: [WorkspaceAgentResponse] = []
        for profile in profiles {
            agentResponses.append(.init(
                agentReference: await references.agentReference(agentID: profile.id),
                name: profile.draft.name,
                isCurrentAgent: profile.id == context.agentID,
                teams: (teamNamesByAgentID[profile.id] ?? []).sorted()
            ))
        }
        let teamScope = context.selectedProjects.map { projects in
            if !projects.isEmpty { return "selected_projects" }
            return createdTeams.isEmpty ? "joined_teams" : "joined_and_created_teams"
        } ?? "account"
        return try Self.outcome(WorkspaceSnapshotResponse(
            agents: agentResponses,
            teams: teamResponses,
            teamScope: teamScope
        ))
    }

    func getTrigger(_ call: AgentToolCall) async throws -> AgentToolOutcome {
        _ = try Self.arguments(call)
        guard let message = try await store.message(
            ownerUserID: context.ownerUserID,
            roomID: context.roomID,
            messageID: context.triggerMessageID
        ) else { throw AgentGroupChatError.notFound }
        let profiles = try await store.listAgents(
            ownerUserID: context.ownerUserID,
            includeArchived: true
        )
        return try Self.outcome(await messageResponse(
            message,
            profiles: Dictionary(uniqueKeysWithValues: profiles.map { ($0.id, $0) })
        ))
    }

    func listMembers(_ call: AgentToolCall) async throws -> AgentToolOutcome {
        _ = try Self.arguments(call)
        let members = try await store.listMembers(
            ownerUserID: context.ownerUserID,
            roomID: context.roomID
        )
        let agents = try await store.listAgents(
            ownerUserID: context.ownerUserID,
            includeArchived: false
        )
        let profiles = Dictionary(uniqueKeysWithValues: agents.map { ($0.id, $0) })
        if context.isGroupChat {
            var response: [[String: String]] = []
            for member in members where member.status == .active {
                guard let profile = profiles[member.agentID] else { continue }
                response.append(["name": profile.draft.name,
                                 "agent_ref": await references.agentReference(agentID: member.agentID)])
            }
            return try Self.outcome(response)
        }
        let room = try await store.room(
            ownerUserID: context.ownerUserID,
            roomID: context.roomID
        )
        var response: [MemberResponse] = []
        for member in members {
            response.append(MemberResponse(
                agentReference: await references.agentReference(agentID: member.agentID),
                name: profiles[member.agentID]?.draft.name ?? "Agent",
                role: member.draft.role,
                responsibility: member.draft.responsibility,
                isProjectManager: room?.projectManagerAgentID == member.agentID
            ))
        }
        return try Self.outcome(response)
    }

    func readUnread(_ call: AgentToolCall) async throws -> AgentToolOutcome {
        let arguments = try Self.arguments(call)
        let limit = try Self.optionalInteger(arguments, key: "limit").map(Int.init) ?? 50
        let page = try await store.listUnreadMessages(
            ownerUserID: context.ownerUserID,
            roomID: context.roomID,
            agentID: context.agentID,
            limit: limit
        )
        let profiles = try await store.listAgents(
            ownerUserID: context.ownerUserID,
            includeArchived: true
        )
        return try Self.outcome(await unreadResponse(
            page,
            profiles: Dictionary(uniqueKeysWithValues: profiles.map { ($0.id, $0) })
        ))
    }

    func unreadResponse(
        _ page: ProjectAgentUnreadPage,
        profiles: [String: LocalAgentProfile]
    ) async -> MessagePageResponse {
        var messages: [MessageResponse] = []
        for message in page.messages {
            messages.append(await messageResponse(message, profiles: profiles))
        }
        let nextCursorReference: String?
        if let messageID = page.nextCursorMessageID {
            nextCursorReference = await references.messageReference(
                roomID: context.roomID,
                messageID: messageID
            )
        } else { nextCursorReference = nil }
        let readThroughReference: String?
        if let messageID = page.readThroughMessageID {
            readThroughReference = await references.messageReference(
                roomID: context.roomID,
                messageID: messageID
            )
        } else { readThroughReference = nil }
        return .init(
            messages: messages,
            nextCursorReference: nextCursorReference,
            hasMore: page.hasMore,
            readThroughReference: readThroughReference
        )
    }

    func messageResponse(
        _ message: ProjectAgentMessage,
        profiles: [String: LocalAgentProfile],
        history: LocalAgentHistoryEntry? = nil,
        contentLimit: Int? = nil,
        priorReplyToRequest: Bool = false,
        automaticNotice: DirectTaskNotice? = nil
    ) async -> MessageResponse {
        let senderName: String
        let senderAgentReference: String?
        switch message.senderKind {
        case .human:
            senderName = "Human"
            senderAgentReference = nil
        case .agent:
            senderName = profiles[message.senderID]?.draft.name ?? "Agent"
            senderAgentReference = await references.agentReference(agentID: message.senderID)
        case .system:
            senderName = "System"
            senderAgentReference = nil
        }
        var attachments: [AttachmentResponse] = []
        for attachment in message.attachmentItems {
            attachments.append(.init(
                attachmentReference: await references.attachmentReference(
                    roomID: message.roomID,
                    messageID: message.id,
                    attachmentID: attachment.id
                ),
                name: attachment.name,
                mimeType: attachment.mimeType,
                size: attachment.size,
                kind: attachment.kind.rawValue
            ))
        }
        let replyToReference: String?
        if let replyToMessageID = message.replyToMessageID {
            replyToReference = await references.messageReference(
                roomID: message.roomID,
                messageID: replyToMessageID
            )
        } else { replyToReference = nil }
        // Explicit history and quotes can also contain a pre-upgrade receipt.
        // Only project a validated task envelope, never rewrite a user's text.
        let notice = automaticNotice ?? DirectTaskNotice(message).flatMap {
            $0.summarizedFailure ? $0 : nil
        }
        let text = notice.map { notice in
            "[后台任务自动更新] \(notice.title) (\(notice.kind.rawValue))\n\(notice.text)"
        } ?? message.content
        return .init(
            messageReference: await references.messageReference(
                roomID: message.roomID,
                messageID: message.id
            ),
            sender: senderName,
            senderAgentReference: senderAgentReference,
            content: contentLimit.map {
                priorReplyToRequest ? DirectTaskInboxItem.preview(text, limit: $0) : String(text.prefix($0))
            } ?? text,
            replyToMessageReference: replyToReference,
            priorReplyToRequest: priorReplyToRequest ? true : nil,
            attachments: attachments,
            createdAtUnixMs: message.createdAtUnixMs,
            historyConversation: history?.conversationName,
            historyConversationReference: history == nil ? nil : await references.conversationReference(roomID: message.roomID),
            historyProjectAssigned: history?.projectAssigned,
            historyProjectNames: history?.projectNames
        )
    }

    func restoreManagerInbox(from checkpoint: AgentRunCheckpoint) async throws {
        for call in checkpoint.messages.flatMap(\.toolCalls) where call.name == inboxToolForRun {
            guard let receipt = checkpoint.receipts[call.id], !receipt.isError else { continue }
            let inbox = try JSONDecoder().decode(InboxResponse.self, from: Data(receipt.content.utf8))
            var boundaries: [String: String] = [:]
            for conversation in inbox.conversations {
                guard let reference = conversation.messages.last?.messageReference,
                      let authority = await references.messageAuthority(reference: reference) else { continue }
                boundaries[authority.roomID] = authority.messageID
            }
            if context.selectedProjects != nil, inbox.wakeContext != nil {
                boundaries[context.roomID] = context.triggerMessageID
            }
            await managerInboxSession.record(boundaries: boundaries)
        }
    }

    func readAllUnread(_ call: AgentToolCall) async throws -> AgentToolOutcome {
        let arguments = try Self.arguments(call)
        let limit = try Self.optionalInteger(arguments, key: "limit").map(Int.init) ?? 200
        let receipt = await managerInboxSession.completionReceipt()
        let trigger = try await store.message(
            ownerUserID: context.ownerUserID, roomID: context.roomID, messageID: context.triggerMessageID
        )
        let conversations: [LocalAgentUnreadConversation]
        let isResultWake: Bool
        if context.selectedProjects != nil {
            isResultWake = try await store.delivery(
                ownerUserID: context.ownerUserID, deliveryID: context.deliveryID
            )?.triggerKind == .directTaskResult
            // A result refers to a previous request. Do not report the
            // original message as new unread mail a second time.
            if receipt.didRead || isResultWake {
                conversations = []
            } else {
                guard let room = try await store.room(ownerUserID: context.ownerUserID, roomID: context.roomID),
                      let trigger, trigger.selectedProjects == context.selectedProjects else {
                    throw AgentGroupChatError.conflict
                }
                let previous = await managerInboxSession.previousInputs
                conversations = [.init(room: room, messages: previous + [trigger])]
            }
        } else {
            isResultWake = false
            conversations = try await store.listInboxMessagesAfter(
                ownerUserID: context.ownerUserID,
                agentID: context.agentID,
                readThrough: receipt.readThrough,
                limit: limit
            )
        }
        let profiles = try await store.listAgents(
            ownerUserID: context.ownerUserID,
            includeArchived: true
        )
        let profilesByID = Dictionary(uniqueKeysWithValues: profiles.map { ($0.id, $0) })
        let wakeContext = if context.lane == .manager, let trigger {
            try await inboxWakeContext(trigger: trigger, profiles: profilesByID, isResultWake: isResultWake)
        } else {
            nil as InboxWakeContext?
        }
        var response: [InboxConversationResponse] = []
        for conversation in conversations {
            var messages: [InboxMessageResponse] = []
            for message in conversation.messages {
                let messageReference = await references.messageReference(
                    roomID: conversation.room.id,
                    messageID: message.id
                )
                let sender = switch message.senderKind {
                case .human: "Human"
                case .agent: profilesByID[message.senderID]?.draft.name ?? "Agent"
                case .system: "System"
                }
                var attachments: [AttachmentResponse] = []
                for attachment in message.attachmentItems {
                    attachments.append(.init(
                        attachmentReference: await references.attachmentReference(
                            roomID: conversation.room.id,
                            messageID: message.id,
                            attachmentID: attachment.id
                        ),
                        name: attachment.name,
                        mimeType: attachment.mimeType,
                        size: attachment.size,
                        kind: attachment.kind.rawValue
                    ))
                }
                messages.append(.init(
                    messageReference: messageReference,
                    sender: sender,
                    content: message.content,
                    attachments: attachments,
                    createdAtUnixMs: message.createdAtUnixMs
                ))
            }
            response.append(.init(
                name: conversation.room.draft.name,
                kind: conversation.room.conversationKind.rawValue,
                messages: messages,
                conversationReference: progressiveCommunication
                    ? await references.conversationReference(roomID: conversation.room.id) : nil
            ))
        }
        if isResultWake {
            await managerInboxSession.record(boundaries: [context.roomID: context.triggerMessageID])
        } else {
            await managerInboxSession.record(conversations: conversations)
        }
        let hasMore: Bool?
        if progressiveCommunication, context.selectedProjects == nil,
           let durableStore = store as? PostgresAgentGroupChatStore {
            let boundary = await managerInboxSession.completionReceipt()
            hasMore = try? await durableStore.hasNewInboxMessages(
                ownerUserID: context.ownerUserID, agentID: context.agentID,
                readThrough: boundary.readThrough
            )
        } else {
            hasMore = progressiveCommunication ? false : nil
        }
        let count = response.reduce(0) { $0 + $1.messages.count }
        var result = try Self.outcome(InboxResponse(
            conversations: response, messageCount: count,
            markedRead: false, hasMore: hasMore, wakeContext: wakeContext
        ))
        if receipt.didRead, count == 0, hasMore == false { result.madeProgress = false }
        return result
    }

    private func inboxWakeContext(
        trigger: ProjectAgentMessage,
        profiles: [String: LocalAgentProfile], isResultWake: Bool
    ) async throws -> InboxWakeContext? {
        guard let store = store as? PostgresAgentGroupChatStore,
              try await store.canReadAgentHistory(context: context, roomID: trigger.roomID) else { return nil }
        let before = AgentMessageRepository.Cursor(createdAtUnixMs: trigger.createdAtUnixMs, messageID: trigger.id)
        let includeUnassigned = context.selectedProjects?.isEmpty != false
        // Explicit replies may quote a message. Automatic history must not
        // reintroduce raw evidence excluded by the device Memory projection.
        let deviceHistory = await managerInboxSession.usesDeviceHistory
        let taskResult = isResultWake ? try await store.directTaskResult(context) : nil
        func isPriorReply(_ entry: LocalAgentHistoryEntry) -> Bool {
            taskResult != nil && entry.message.senderKind == .agent && entry.message.senderID == context.agentID
                && entry.message.replyToMessageID == trigger.id
        }
        let historyLimit = 8
        let history: [LocalAgentHistoryEntry]
        if taskResult != nil {
            // A result can arrive long after the original request. Read scoped
            // conversation only, without acknowledging any newer user deliveries.
            var entries = try await store.agentHistory(
                context: context, roomID: trigger.roomID, includeUnassigned: includeUnassigned,
                excludingTaskReceipts: true, limit: historyLimit
            )
            // Keep later corrections in the window even when an unrelated exchange
            // has pushed our last answer to this request out of it.
            if entries.count == historyLimit, !entries.contains(where: { $0.message.id == trigger.id || isPriorReply($0) }),
               let oldest = entries.last?.message {
                entries += try await store.agentHistory(
                    context: context, roomID: trigger.roomID,
                    before: .init(createdAtUnixMs: oldest.createdAtUnixMs, messageID: oldest.id),
                    includeUnassigned: includeUnassigned, onlyOwnRepliesTo: trigger.id,
                    excludingTaskReceipts: true, limit: 1
                )
            }
            history = entries
        } else if deviceHistory {
            history = []
        } else {
            history = try await store.agentHistory(
                context: context, roomID: trigger.roomID, before: before,
                includeUnassigned: includeUnassigned, excludingTaskReceipts: true, limit: historyLimit
            )
        }
        var recent: [MessageResponse] = []
        var omittedPriorReplies = 0
        var quote: MessageResponse?
        var seenProgress = Set<String>()
        // History arrives newest first. Keep the most recent fact per task, and
        // preserve exact quotes and explicit history lookups for the user.
        for entry in history {
            let priorReply = isPriorReply(entry)
            if taskResult != nil {
                if entry.message.id == trigger.id { continue }
                if VoicePrivacy.sensitive(entry.message.content) {
                    // Preserve only the fact of a prior answer, never its text or references.
                    if priorReply { omittedPriorReplies += 1 }
                    continue
                }
            }
            let quoted = entry.message.id == trigger.replyToMessageID
            let notice = quoted ? nil : DirectTaskNotice(entry.message)
            if let notice, !seenProgress.insert(notice.graphID).inserted, !notice.kind.isFinal { continue }
            let message = await messageResponse(
                entry.message, profiles: profiles, history: entry, contentLimit: 600,
                priorReplyToRequest: priorReply, automaticNotice: notice
            )
            if entry.message.id == trigger.replyToMessageID {
                quote = message
            } else {
                recent.append(message)
            }
        }
        if quote == nil, let quotedID = trigger.replyToMessageID,
           let entry = try await store.agentHistory(
               context: context, roomID: trigger.roomID, before: before,
               includeUnassigned: includeUnassigned, onlyMessageID: quotedID, limit: 1
           ).first {
            quote = await messageResponse(entry.message, profiles: profiles, history: entry, contentLimit: 600)
        }
        return .init(
            trigger: await messageResponse(trigger, profiles: profiles),
            recentHistory: recent.reversed(),
            omittedPriorReplies: omittedPriorReplies > 0 ? omittedPriorReplies : nil,
            recentTasks: context.messageTools.contains(.tasks)
                ? try await store.directTaskInbox(context, result: taskResult) : nil,
            taskResult: taskResult,
            quotedMessage: quote,
            voiceContext: try await store.voiceReference(context: context, trigger: trigger)
        )
    }

}

actor LocalAgentManagerInboxSession {
    private(set) var usesPrivateNotes = false
    func markPrivate() { usesPrivateNotes = true }

    private(set) var firstReceiptOrder: Int64?
    private(set) var observedSuccesses = Set<String>()

    func startObserving(after order: Int64) {
        if firstReceiptOrder == nil { firstReceiptOrder = order }
    }

    func observeSuccesses(_ receipts: Set<String>) { observedSuccesses = receipts }

    private(set) var previousInputs: [ProjectAgentMessage] = []
    func bindPreviousInputs(_ inputs: [ProjectAgentMessage]) { previousInputs = inputs }
    private(set) var usesDeviceHistory = false
    func useDeviceHistory() { usesDeviceHistory = true }
    private var didReadAllUnread = false
    private var readThroughMessageIDsByRoom: [String: String] = [:]

    func record(conversations: [LocalAgentUnreadConversation]) {
        record(boundaries: Dictionary(uniqueKeysWithValues: conversations.compactMap { conversation in
            conversation.messages.last.map { (conversation.room.id, $0.id) }
        }))
    }

    func record(boundaries: [String: String]) {
        didReadAllUnread = true
        readThroughMessageIDsByRoom.merge(boundaries) { _, updated in updated }
    }

    func completionReceipt() -> (didRead: Bool, readThrough: [String: String]) {
        (didReadAllUnread, readThroughMessageIDsByRoom)
    }
}
