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
            guard self.room?.id == room.id else { return }
            await returnToLatest()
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

    var mentionRoster: [String: Set<String>] {
        var roster: [String: Set<String>] = [:]
        for item in activeMembers {
            guard let name = item.profile?.draft.name.trimmingCharacters(in: .whitespacesAndNewlines),
                  !name.isEmpty else { continue }
            let key = name.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
            roster[key, default: []].insert(item.member.agentID)
        }
        return roster
    }

    func resolvedMentionAgentIDs(in content: String) -> Set<String>? {
        guard selectedMentionAgentIDs.isSubset(of: members.map(\.agentID)) else {
            errorMessage = "已选的 @ 成员已离开群聊，请移除或重新选择后再发送。"
            return nil
        }
        var result = selectedMentionAgentIDs
        let roster = mentionRoster
        let original = composerState.typedTargets
        let parsed = AgentChatMentionSyntax.parse(content, candidates: Array(Set(roster.keys).union(original.keys)))
        guard !parsed.unresolved else {
            errorMessage = "有 @ 成员无法识别，请重新选择或移除后再发送。"
            return nil
        }
        for name in parsed.names {
            guard let ids = roster[name], original[name] == nil || original[name] == ids else {
                errorMessage = "“@\(name)”对应的成员已变更，请重新选择或移除后再发送。"
                return nil
            }
            if ids.count == 1 {
                result.formUnion(ids)
            } else if result.isDisjoint(with: ids) {
                errorMessage = "群聊中有多个 Agent 名为“\(name)”，请从 @ 候选列表选择具体成员。"
                return nil
            }
        }
        return result
    }

    func resumeRun(deliveryID: String) async {
        guard activity.executing == 0, !isStoppingTeam, runActionDeliveryIDs.insert(deliveryID).inserted else { return }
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
        guard activity.executing == 0, !isStoppingTeam, runActionDeliveryIDs.insert(deliveryID).inserted else { return }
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
        guard activity.executing == 0, !isStoppingTeam, runActionDeliveryIDs.insert(deliveryID).inserted else { return }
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

    func interruptReply(_ reply: AgentRoomActivity.Reply) async {
        guard let room, room.isGroupChat, activity.replies.contains(reply),
              interruptingReplies.insert(reply.id).inserted else { return }
        defer { interruptingReplies.remove(reply.id) }
        do {
            try await scheduler.interruptReply(ownerUserID: ownerUserID, roomID: room.id, reply: reply)
            if let issue = schedulerIssues.first(where: { $0.deliveryID == reply.id }) { dismissSchedulerIssue(issue) }
            startScheduler()
        } catch AgentGroupChatError.conflict {
            // The reply finished between opening the menu and choosing it.
        } catch {
            errorMessage = error.localizedDescription
        }
        await refreshActivity(roomID: room.id)
    }

    func stopLegacyTeam() async {
        guard let room, !room.isGroupChat, !isStoppingTeam else { return }
        isStoppingTeam = true
        defer { isStoppingTeam = false }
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
        guard room != nil else { return }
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
                guard let roomID = self?.room?.id else { return }
                self?.communicationSchedulerNeedsAnotherPass = false
                do {
                    let pass = try await AgentChatSchedulerPass.run(
                        scheduler: scheduler, service: service, owner: ownerUserID, roomID: roomID
                    )
                    if !pass.receipts.isEmpty {
                        if self?.room?.id == roomID {
                            await self?.refreshActivity(roomID: roomID)
                            self?.applySchedulerResults(pass.receipts, roomIDByDeliveryID: pass.rooms, roomID: roomID)
                        }
                        NotificationCenter.default.post(name: .agentGroupChatRoomsDidChange, object: nil)
                    }
                } catch is CancellationError {
                    break
                } catch {
                    if self?.room?.id == roomID { self?.errorMessage = error.localizedDescription }
                }
            } while self?.communicationSchedulerNeedsAnotherPass == true && !Task.isCancelled
        }
    }
}
