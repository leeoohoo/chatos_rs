import ChatOSAgentRuntime
import ChatOSConnector
import ChatOSCore
import Foundation

@MainActor
extension AgentGroupChatViewModel {
    func sendMessage() async {
        guard let room, !isSending, composerState.readyForSubmission else { return }
        let content = draftMessage.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !content.isEmpty || !attachments.isEmpty else { return }
        guard let mentionedAgentIDs = resolvedMentionAgentIDs(in: content) else { return }
        if room.isGroupChat {
            let count = mentionedAgentIDs.isEmpty ? activeMembers.count : mentionedAgentIDs.count
            guard count > 0 else { errorMessage = "请先邀请群成员。"; return }
            let limit = AgentGroupChatRoutingLimits().maximumAgentRunsPerRootMessage
            guard count <= limit else { errorMessage = "每次最多唤醒 \(limit) 位成员，请用 @ 选择。"; return }
        }
        let composer = composerState
        let submission = composer.beginSubmission(projects: selectedProjectIDs)
        isSending = true
        defer { isSending = false }
        do {
            await composer.flush()
            let store = try await resolveStore()
            let projects = room.isGroupChat ? try await selectedProjectsForSend(submission.projects) : nil
            guard self.room?.id == room.id else { throw AgentGroupChatError.conflict }
            let post = try await store.postMessage(
                ownerUserID: ownerUserID,
                roomID: room.id,
                draft: .init(
                    senderKind: .human,
                    senderID: ownerUserID,
                    content: content,
                    mentionedAgentIDs: mentionedAgentIDs.sorted(),
                    causationID: submission.causationID,
                    attachments: submission.attachments.map(ProjectAgentMessageAttachmentDraft.init),
                    selectedProjects: projects
                ),
                limits: .init()
            )
            await composer.finishSubmission()
            await load()
            scrollToLatestRequest &+= 1
            if !post.deliveries.isEmpty {
                startScheduler()
            }
        } catch {
            composer.recover(submission, currentProjects: composer.projects)
            await composer.flush()
            errorMessage = error.localizedDescription
        }
    }

    func toggleMention(agentID: String) {
        if selectedMentionAgentIDs.contains(agentID) {
            selectedMentionAgentIDs.remove(agentID)
        } else {
            selectedMentionAgentIDs.insert(agentID)
        }
    }

    func selectMention(agentID: String) {
        guard activeMembers.contains(where: { $0.member.agentID == agentID }) else { return }
        selectedMentionAgentIDs.insert(agentID)
    }

    func resolvedMentionAgentIDs(in content: String) -> Set<String>? {
        guard selectedMentionAgentIDs.isSubset(of: members.map(\.agentID)) else {
            errorMessage = "已选的 @ 成员已离开群聊，请移除或重新选择后再发送。"
            return nil
        }
        var result = selectedMentionAgentIDs
        let namedMembers = activeMembers.compactMap { item -> (String, String)? in
            guard let name = item.profile?.draft.name.trimmingCharacters(in: .whitespacesAndNewlines),
                  !name.isEmpty else { return nil }
            return (name, item.member.agentID)
        }
        let grouped = Dictionary(grouping: namedMembers) {
            $0.0.folding(
                options: [.caseInsensitive, .diacriticInsensitive],
                locale: .current
            )
        }
        let matched = AgentChatMentionSyntax.matchedNames(
            in: content, candidates: grouped.values.compactMap { $0.first?.0 }
        )
        for members in grouped.values {
            guard let name = members.first?.0, matched.contains(name) else { continue }
            if members.count == 1, let agentID = members.first?.1 {
                result.insert(agentID)
            } else if result.isDisjoint(with: Set(members.map(\.1))) {
                errorMessage = "群聊中有多个 Agent 名为“\(name)”，请从 @ 候选列表选择具体成员。"
                return nil
            }
        }
        return result
    }

    func resumeRun(deliveryID: String) async {
        guard activity.executing == 0, !isStoppingAgents, runActionDeliveryIDs.insert(deliveryID).inserted else { return }
        defer { runActionDeliveryIDs.remove(deliveryID) }
        do {
            let result = try await scheduler.resumeDelivery(
                ownerUserID: ownerUserID,
                projectID: projectID,
                deliveryID: deliveryID
            )
            await load()
            switch result.outcome {
            case .completed:
                startScheduler()
            case .suspended, .failed:
                errorMessage = result.detail ?? "Agent Run 尚未完成。"
            }
        } catch {
            await load()
            errorMessage = error.localizedDescription
        }
    }

    func retryTodoWakeup(todoID: String) async {
        guard let room else { return }
        do {
            try await scheduler.retryTodoWakeup(ownerUserID: ownerUserID, teamRoomID: room.id, todoID: todoID)
            await load()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func retryInterruptedRun(deliveryID: String) async {
        guard activity.executing == 0, !isStoppingAgents, runActionDeliveryIDs.insert(deliveryID).inserted else { return }
        defer { runActionDeliveryIDs.remove(deliveryID) }
        do {
            let result = try await scheduler.retryInterruptedDelivery(
                ownerUserID: ownerUserID,
                projectID: projectID,
                deliveryID: deliveryID
            )
            await load()
            switch result.outcome {
            case .completed:
                startScheduler()
            case .suspended, .failed:
                errorMessage = result.detail ?? "中断步骤重试后仍未完成。"
            }
        } catch {
            await load()
            errorMessage = error.localizedDescription
        }
    }

    func abandonRun(deliveryID: String) async {
        guard activity.executing == 0, !isStoppingAgents, runActionDeliveryIDs.insert(deliveryID).inserted else { return }
        defer { runActionDeliveryIDs.remove(deliveryID) }
        do {
            try await scheduler.abandonDelivery(
                ownerUserID: ownerUserID,
                projectID: projectID,
                deliveryID: deliveryID
            )
            await load()
            startScheduler()
        } catch {
            await load()
            errorMessage = error.localizedDescription
        }
    }

    func stopAllAgents() async {
        guard let room, !isStoppingAgents else { return }
        isStoppingAgents = true
        defer { isStoppingAgents = false }
        do {
            try await scheduler.stopRoom(ownerUserID: ownerUserID, roomID: room.id)
            clearStoppedIssue()
            errorMessage = nil
        } catch {
            errorMessage = error.localizedDescription
        }
        await load()
    }

    func resolveStore() async throws -> PostgresAgentGroupChatStore {
        if let openedStore { return openedStore }
        let store = try await service.store()
        openedStore = store
        return store
    }

    func startScheduler() {
        guard let roomID = room?.id else { return }
        communicationSchedulerNeedsAnotherPass = true
        guard communicationSchedulerTask == nil else { return }
        let scheduler = scheduler
        let service = service
        let ownerUserID = ownerUserID
        communicationSchedulerTask = Task { [weak self] in
            defer {
                self?.communicationSchedulerTask = nil
            }
            repeat {
                guard self != nil else { return }
                self?.communicationSchedulerNeedsAnotherPass = false
                var didProcessDelivery = false
                do {
                    let results = try await scheduler.drainCommunication(
                        ownerUserID: ownerUserID,
                        roomID: roomID
                    )
                    didProcessDelivery = !results.isEmpty
                    let roomIDs = try await AgentSchedulerIssueReducer.loadSchedulerRoomIDs(
                        receipts: results,
                        ownerUserID: ownerUserID,
                        service: service
                    )
                    guard !Task.isCancelled else { return }
                    if didProcessDelivery { await self?.refreshActivity(roomID: roomID) }
                    self?.applySchedulerResults(
                        results,
                        roomIDByDeliveryID: roomIDs,
                        roomID: roomID
                    )
                } catch is CancellationError {
                    break
                } catch {
                    self?.errorMessage = error.localizedDescription
                }
                if didProcessDelivery {
                    NotificationCenter.default.post(name: .agentGroupChatRoomsDidChange, object: nil)
                }
            } while self?.communicationSchedulerNeedsAnotherPass == true && !Task.isCancelled
        }
    }
}
