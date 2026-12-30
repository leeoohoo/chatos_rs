import ChatOSAgentRuntime
import ChatOSConnector
import ChatOSCore
import Foundation

@MainActor
extension AgentGroupChatViewModel {
    func prepareAgentEditor() async -> Bool {
        let task: Task<LocalAgentBuilderResources, Error>
        if let modelLoadTask {
            task = modelLoadTask
        } else {
            let builderService = builderService
            let ownerUserID = ownerUserID
            let created = Task {
                try await builderService.loadResources(ownerUserID: ownerUserID, refresh: true)
            }
            modelLoadTask = created
            task = created
        }
        isLoadingModels = true
        defer {
            isLoadingModels = false
            modelLoadTask = nil
        }
        do {
            availableModels = try await task.value.models
            guard !availableModels.isEmpty else {
                errorMessage = LocalAgentBuilderError.noAvailableModel.localizedDescription
                return false
            }
            return true
        } catch {
            errorMessage = error.localizedDescription
            return false
        }
    }

    @discardableResult
    func loadOlderMessages() async -> String? {
        guard !isLoadingOlderMessages,
              let room,
              let firstMessageID = olderCursor else { return nil }
        isLoadingOlderMessages = true
        defer { isLoadingOlderMessages = false }
        do {
            let store = try await resolveStore()
            let page = try await store.pageRecentMessages(
                ownerUserID: ownerUserID,
                roomID: room.id,
                beforeMessageID: firstMessageID,
                limit: messagePageSize
            )
            guard self.room?.id == room.id, olderCursor == firstMessageID else { return nil }
            messages = AgentChatHistory.merge(messages, with: page.messages)
            olderCursor = page.historyCursor
            let attachmentPlan = AgentAttachmentThumbnailCachePolicy.loadPlan(messages: messages)
            let retainedAttachmentThumbnails = AgentAttachmentThumbnailCachePolicy.retainedThumbnails(
                attachmentThumbnailsByID,
                for: attachmentPlan
            )
            let loadedAttachmentThumbnails = try await AgentMessageAttachmentThumbnailLoader.load(
                requests: AgentAttachmentThumbnailCachePolicy.missingRequests(
                    in: attachmentPlan,
                    cachedThumbnailsByID: retainedAttachmentThumbnails
                ),
                roomID: room.id,
                ownerUserID: ownerUserID,
                store: store,
                maximumMemoryCost: AgentAttachmentThumbnailCachePolicy.remainingMemoryCost(
                    after: retainedAttachmentThumbnails
                )
            )
            var nextAttachmentThumbnails = retainedAttachmentThumbnails
            nextAttachmentThumbnails.merge(loadedAttachmentThumbnails) { _, new in new }
            guard self.room?.id == room.id else { return nil }
            attachmentThumbnailsByID = nextAttachmentThumbnails
            errorMessage = nil
            return firstMessageID
        } catch {
            errorMessage = error.localizedDescription
            return nil
        }
    }

    func activate() async {
        await startChangeObservation()
        await load()
        if !selectedProjectIDs.isEmpty { await refreshProjectOptions() }
        if room != nil {
            startScheduler()
        }
    }

    func startChangeObservation() async {
        guard changeObservationTask == nil else { return }
        let changes = await service.changes(ownerUserID: ownerUserID, roomID: scope.roomID)
        guard changeObservationTask == nil else { return }
        changeObservationTask = Task { [weak self] in
            let refreshCoalescer = AgentChangeRefreshCoalescer { [weak self] in
                await self?.load()
            }
            defer { refreshCoalescer.cancel() }
            for await change in changes {
                guard !Task.isCancelled else { break }
                guard let self else { break }
                if let roomID = self.scope.roomID ?? self.room?.id,
                   !change.requiresFullRefresh, change.roomID != roomID { continue }
                switch change.kind {
                case .roomUpdated:
                    if let failure = change.modelFailure {
                        self.applySchedulerResults([failure], roomIDByDeliveryID: [failure.deliveryID: change.roomID],
                                                   roomID: change.roomID)
                    }
                    self.cancelScheduledRunRefreshes()
                    refreshCoalescer.signal()
                case .deliveryClaimed, .runUpdated:
                    // Group transcripts refresh on room changes. Checkpoints are
                    // internal to the scheduler and have no rows in the chat.
                    if change.kind == .deliveryClaimed, self.room?.id == change.roomID {
                        await self.refreshActivity(roomID: change.roomID)
                    }
                    if self.room?.isGroupChat == true { continue }
                    guard let runID = change.runID else {
                        refreshCoalescer.signal()
                        continue
                    }
                    self.scheduleRunRefresh(runID)
                }
            }
        }
    }

    private func membershipDidChange(roomID: String, agentID: String) async {
        await service.publishChange(.init(ownerUserID: ownerUserID, roomID: roomID,
                                          agentID: agentID, kind: .roomUpdated))
        await load()
    }

    func createAgentAndJoin(
        name: String,
        avatarData: Data?,
        role: String,
        responsibility: String,
        rolePrompt: String,
        modelConfigID: String,
        thinkingLevel: String?
    ) async -> Bool {
        guard let room else {
            errorMessage = AgentGroupChatError.notFound.localizedDescription
            return false
        }
        let normalizedModelConfigID = modelConfigID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let selectedModel = availableModels.first(where: { $0.id == normalizedModelConfigID }) else {
            errorMessage = LocalAgentBuilderError.modelUnavailable.localizedDescription
            return false
        }
        let normalizedThinkingLevel = LocalAgentThinkingLevelCatalog.normalized(
            thinkingLevel,
            allowedValues: selectedModel.thinkingLevels
        )
        if let thinkingLevel = thinkingLevel?.trimmingCharacters(in: .whitespacesAndNewlines),
           !thinkingLevel.isEmpty, normalizedThinkingLevel == nil {
            errorMessage = AgentGroupChatError.invalidField("thinkingLevel").localizedDescription
            return false
        }
        do {
            let store = try await resolveStore()
            let result = try await store.createAgentAndJoin(
                ownerUserID: ownerUserID, roomID: room.id,
                profileDraft: .init(
                    name: name.trimmingCharacters(in: .whitespacesAndNewlines),
                    avatarData: avatarData,
                    description: responsibility.trimmingCharacters(in: .whitespacesAndNewlines),
                    rolePrompt: rolePrompt.trimmingCharacters(in: .whitespacesAndNewlines),
                    modelConfigID: normalizedModelConfigID,
                    thinkingLevel: normalizedThinkingLevel,
                    defaultPluginIDs: []
                ),
                memberDraft: .init(
                    role: role.trimmingCharacters(in: .whitespacesAndNewlines),
                    responsibility: responsibility.trimmingCharacters(in: .whitespacesAndNewlines),
                    pluginAllowlist: []
                )
            )
            await membershipDidChange(roomID: room.id, agentID: result.profile.id)
            return true
        } catch {
            errorMessage = error.localizedDescription
            return false
        }
    }

    func inviteAgent(agentID: String) async -> Bool {
        guard let room,
              !members.contains(where: { $0.agentID == agentID }) else {
            errorMessage = AgentGroupChatError.conflict.localizedDescription
            return false
        }
        do {
            let store = try await resolveStore()
            guard let profile = try await store.activeAgent(ownerUserID: ownerUserID, agentID: agentID)
            else { throw AgentGroupChatError.notFound }
            _ = try await store.addMember(
                ownerUserID: ownerUserID,
                roomID: room.id,
                agentID: agentID,
                draft: .init(
                    role: profile.draft.name,
                    responsibility: profile.draft.description,
                    pluginAllowlist: []
                )
            )
            await membershipDidChange(roomID: room.id, agentID: agentID)
            return true
        } catch {
            errorMessage = error.localizedDescription
            return false
        }
    }

    func updateAgentMembership(
        agentID: String,
        name: String,
        avatarData: Data?,
        role: String,
        responsibility: String,
        rolePrompt: String,
        modelConfigID: String,
        thinkingLevel: String?
    ) async -> Bool {
        guard let room, let existingProfile = profilesByID[agentID] else {
            errorMessage = AgentGroupChatError.notFound.localizedDescription
            return false
        }
        guard await prepareAgentEditor() else { return false }
        let normalizedModelConfigID = modelConfigID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let selectedModel = availableModels.first(where: { $0.id == normalizedModelConfigID }) else {
            errorMessage = LocalAgentBuilderError.modelUnavailable.localizedDescription
            return false
        }
        let normalizedThinkingLevel = LocalAgentThinkingLevelCatalog.normalized(
            thinkingLevel,
            allowedValues: selectedModel.thinkingLevels
        )
        if let thinkingLevel = thinkingLevel?.trimmingCharacters(in: .whitespacesAndNewlines),
           !thinkingLevel.isEmpty, normalizedThinkingLevel == nil {
            errorMessage = AgentGroupChatError.invalidField("thinkingLevel").localizedDescription
            return false
        }
        do {
            let store = try await resolveStore()
            _ = try await store.updateAgentMembership(
                ownerUserID: ownerUserID,
                roomID: room.id,
                agentID: agentID,
                profileDraft: .init(
                    name: name.trimmingCharacters(in: .whitespacesAndNewlines),
                    avatarData: avatarData,
                    description: existingProfile.draft.description,
                    rolePrompt: rolePrompt.trimmingCharacters(in: .whitespacesAndNewlines),
                    modelConfigID: normalizedModelConfigID,
                    thinkingLevel: normalizedThinkingLevel,
                    defaultPluginIDs: existingProfile.draft.defaultPluginIDs,
                    defaultSkillIDs: existingProfile.draft.defaultSkillIDs,
                    permissionIDs: existingProfile.draft.permissionIDs,
                    heartbeatEnabled: existingProfile.draft.heartbeatEnabled,
                    heartbeatIntervalSeconds: existingProfile.draft.heartbeatIntervalSeconds,
                    heartbeatPrompt: existingProfile.draft.heartbeatPrompt
                ),
                memberDraft: .init(
                    role: role.trimmingCharacters(in: .whitespacesAndNewlines),
                    responsibility: responsibility.trimmingCharacters(in: .whitespacesAndNewlines),
                    pluginAllowlist: []
                )
            )
            await membershipDidChange(roomID: room.id, agentID: agentID)
            return true
        } catch {
            errorMessage = error.localizedDescription
            return false
        }
    }

    func approveProposal(_ proposal: LocalAgentCreationProposal) async {
        guard proposalActionIDs.insert(proposal.id).inserted else { return }
        defer { proposalActionIDs.remove(proposal.id) }
        do {
            _ = try await builderService.approveProposal(
                ownerUserID: ownerUserID,
                projectID: projectID,
                proposal: proposal
            )
            await load()
            startScheduler()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func rejectProposal(_ proposal: LocalAgentCreationProposal) async {
        guard proposalActionIDs.insert(proposal.id).inserted else { return }
        defer { proposalActionIDs.remove(proposal.id) }
        do {
            let store = try await resolveStore()
            _ = try await store.rejectAgentProposal(
                ownerUserID: ownerUserID,
                roomID: proposal.roomID,
                proposalID: proposal.id,
                nowUnixMs: Int64(Date().timeIntervalSince1970 * 1_000)
            )
            await load()
            startScheduler()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func approveRemovalProposal(_ proposal: LocalAgentRemovalProposal) async {
        guard removalProposalActionIDs.insert(proposal.id).inserted else { return }
        defer { removalProposalActionIDs.remove(proposal.id) }
        do {
            let store = try await resolveStore()
            _ = try await store.approveAgentRemovalProposal(
                ownerUserID: ownerUserID,
                roomID: proposal.roomID,
                proposalID: proposal.id,
                nowUnixMs: Int64(Date().timeIntervalSince1970 * 1_000)
            )
            await load()
            startScheduler()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func rejectRemovalProposal(_ proposal: LocalAgentRemovalProposal) async {
        guard removalProposalActionIDs.insert(proposal.id).inserted else { return }
        defer { removalProposalActionIDs.remove(proposal.id) }
        do {
            let store = try await resolveStore()
            _ = try await store.rejectAgentRemovalProposal(
                ownerUserID: ownerUserID,
                roomID: proposal.roomID,
                proposalID: proposal.id,
                nowUnixMs: Int64(Date().timeIntervalSince1970 * 1_000)
            )
            await load()
            startScheduler()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func approveTeamProposal(
        _ proposal: LocalAgentTeamCreationProposal
    ) async -> WorkspaceProject? {
        guard teamProposalActionIDs.insert(proposal.id).inserted else { return nil }
        defer { teamProposalActionIDs.remove(proposal.id) }
        do {
            let store = try await resolveStore()
            let resolution = try await resolveTeamProposalProject(
                ownerUserID: ownerUserID,
                draft: proposal.draft,
                projectsService: projectsService
            )
            _ = try await store.approveTeamProposal(
                ownerUserID: ownerUserID,
                sourceRoomID: proposal.sourceRoomID,
                proposalID: proposal.id,
                resolvedProjectID: resolution.projectID,
                nowUnixMs: Int64(Date().timeIntervalSince1970 * 1_000)
            )
            await load()
            NotificationCenter.default.post(name: .agentGroupChatRoomsDidChange, object: nil)
            startScheduler()
            return resolution.createdProject
        } catch {
            errorMessage = error.localizedDescription
            return nil
        }
    }

    func rejectTeamProposal(_ proposal: LocalAgentTeamCreationProposal) async {
        guard teamProposalActionIDs.insert(proposal.id).inserted else { return }
        defer { teamProposalActionIDs.remove(proposal.id) }
        do {
            let store = try await resolveStore()
            _ = try await store.rejectTeamProposal(
                ownerUserID: ownerUserID,
                sourceRoomID: proposal.sourceRoomID,
                proposalID: proposal.id,
                nowUnixMs: Int64(Date().timeIntervalSince1970 * 1_000)
            )
            await load()
            startScheduler()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func approveMembershipProposal(_ proposal: LocalAgentMembershipProposal) async {
        guard membershipProposalActionIDs.insert(proposal.id).inserted else { return }
        defer { membershipProposalActionIDs.remove(proposal.id) }
        do {
            let store = try await resolveStore()
            _ = try await store.approveMembershipProposal(
                ownerUserID: ownerUserID,
                sourceRoomID: proposal.sourceRoomID,
                proposalID: proposal.id,
                nowUnixMs: Int64(Date().timeIntervalSince1970 * 1_000)
            )
            await load()
            NotificationCenter.default.post(name: .agentGroupChatRoomsDidChange, object: nil)
            startScheduler()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func rejectMembershipProposal(_ proposal: LocalAgentMembershipProposal) async {
        guard membershipProposalActionIDs.insert(proposal.id).inserted else { return }
        defer { membershipProposalActionIDs.remove(proposal.id) }
        do {
            let store = try await resolveStore()
            _ = try await store.rejectMembershipProposal(
                ownerUserID: ownerUserID,
                sourceRoomID: proposal.sourceRoomID,
                proposalID: proposal.id,
                nowUnixMs: Int64(Date().timeIntervalSince1970 * 1_000)
            )
            await load()
            startScheduler()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

}
