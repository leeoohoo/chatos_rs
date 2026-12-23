import ChatOSCore
import Foundation

enum AgentGroupChatRowMapper {
    static func agent(_ statement: PGRow) throws -> LocalAgentProfile {
        guard let status = LocalAgentProfileStatus(rawValue: string(statement, 14)) else {
            throw AgentGroupChatError.storage("invalid agent status")
        }
        let profile = LocalAgentProfile(
            id: string(statement, 1),
            ownerUserID: string(statement, 0),
            draft: .init(
                name: string(statement, 2),
                avatarData: optionalData(statement, 17),
                description: string(statement, 3),
                rolePrompt: string(statement, 4),
                modelConfigID: string(statement, 5),
                thinkingLevel: optionalString(statement, 6),
                defaultPluginIDs: try decodeStrings(string(statement, 7)),
                defaultSkillIDs: try decodeStrings(string(statement, 8)),
                permissionIDs: try decodeStrings(string(statement, 18)),
                heartbeatEnabled: statement.integer(9) != 0,
                heartbeatIntervalSeconds: Int(statement.integer(10)),
                heartbeatPrompt: string(statement, 11)
            ),
            status: status,
            createdAtUnixMs: statement.integer(15),
            updatedAtUnixMs: statement.integer(16),
            lastHeartbeatAtUnixMs: optionalInt64(statement, 12),
            nextHeartbeatAtUnixMs: optionalInt64(statement, 13)
        )
        try profile.validate()
        return profile
    }

    static func room(_ statement: PGRow) throws -> ProjectAgentRoom {
        guard let status = ProjectAgentRoomStatus(rawValue: string(statement, 6)),
              let conversationKind = LocalAgentConversationKind(
                rawValue: string(statement, 9)
              ) else {
            throw AgentGroupChatError.storage("invalid room status")
        }
        let room = ProjectAgentRoom(
            id: string(statement, 1),
            ownerUserID: string(statement, 0),
            projectID: string(statement, 2),
            draft: .init(name: string(statement, 3), goal: string(statement, 4)),
            defaultAgentID: optionalString(statement, 5),
            projectManagerAgentID: optionalString(statement, 11),
            conversationKind: conversationKind,
            directKey: optionalString(statement, 10),
            status: status,
            createdAtUnixMs: statement.integer(7),
            updatedAtUnixMs: statement.integer(8)
        )
        try room.validate()
        return room
    }

    static func member(_ statement: PGRow) throws -> ProjectAgentRoomMember {
        guard let status = ProjectAgentRoomMemberStatus(rawValue: string(statement, 6)) else {
            throw AgentGroupChatError.storage("invalid member status")
        }
        let member = ProjectAgentRoomMember(
            ownerUserID: string(statement, 0),
            roomID: string(statement, 1),
            agentID: string(statement, 2),
            draft: .init(
                role: string(statement, 3),
                responsibility: string(statement, 4),
                pluginAllowlist: try decodeStrings(string(statement, 5))
            ),
            status: status,
            joinedAtUnixMs: statement.integer(7)
        )
        try member.validate()
        return member
    }

    static func todo(_ statement: PGRow) throws -> LocalAgentTodo {
        guard let status = LocalAgentTodoStatus(rawValue: string(statement, 11)) else {
            throw AgentGroupChatError.storage("invalid Agent todo status")
        }
        let executionPlan: LocalAgentTodoExecutionPlan
        let executionContract: LocalAgentTodoExecutionContract
        do {
            executionPlan = try JSONDecoder().decode(
                LocalAgentTodoExecutionPlan.self,
                from: Data(string(statement, 16).utf8)
            )
        } catch {
            throw AgentGroupChatError.storage("invalid Agent Todo execution plan")
        }
        do {
            executionContract = try JSONDecoder().decode(
                LocalAgentTodoExecutionContract.self,
                from: Data(string(statement, 17).utf8)
            ).normalized(
                title: string(statement, 6),
                detail: string(statement, 7)
            )
        } catch {
            throw AgentGroupChatError.storage("invalid Agent Todo execution contract")
        }
        guard let teamRoomID = optionalString(statement, 3) else {
            throw AgentGroupChatError.storage("Agent Todo is missing its team binding")
        }
        let persistedAcceptanceChecks = (try? JSONDecoder().decode(
            [LocalAgentTodoAcceptanceCheck].self,
            from: Data(string(statement, 18).utf8)
        )) ?? []
        let acceptanceChecks: [LocalAgentTodoAcceptanceCheck]
        if persistedAcceptanceChecks.count == executionContract.acceptanceCriteria.count,
           persistedAcceptanceChecks.enumerated().allSatisfy({ offset, check in
               check.position == offset + 1
                   && check.criterion == executionContract.acceptanceCriteria[offset]
           }) {
            acceptanceChecks = persistedAcceptanceChecks
        } else {
            acceptanceChecks = executionContract.acceptanceCriteria.enumerated().map {
                LocalAgentTodoAcceptanceCheck(
                    position: $0.offset + 1,
                    criterion: $0.element,
                    status: status == .completed ? .passed : .pending,
                    evidence: status == .completed ? "旧版本任务已完成，沿用原完成记录。" : "",
                    updatedAtUnixMs: statement.integer(15)
                )
            }
        }
        let todo = LocalAgentTodo(
            id: string(statement, 1),
            ownerUserID: string(statement, 0),
            agentID: string(statement, 2),
            teamRoomID: teamRoomID,
            sourceRoomID: optionalString(statement, 4),
            sourceMessageID: optionalString(statement, 5),
            title: string(statement, 6),
            detail: string(statement, 7),
            priority: Int(statement.integer(8)),
            sortOrder: statement.integer(9),
            status: status,
            blockedReason: string(statement, 12),
            result: string(statement, 13),
            executionContract: executionContract,
            executionPlan: executionPlan,
            acceptanceChecks: acceptanceChecks,
            createdAtUnixMs: statement.integer(14),
            updatedAtUnixMs: statement.integer(15)
        )
        try todo.validate()
        return todo
    }

    static func teamAsset(_ statement: PGRow) throws -> LocalAgentTeamAsset {
        guard let category = LocalAgentTeamAssetCategory(rawValue: string(statement, 3)),
              let status = LocalAgentTeamAssetStatus(rawValue: string(statement, 7)) else {
            throw AgentGroupChatError.storage("invalid team asset")
        }
        let asset = LocalAgentTeamAsset(
            id: string(statement, 1),
            ownerUserID: string(statement, 0),
            teamRoomID: string(statement, 2),
            category: category,
            title: string(statement, 4),
            markdown: string(statement, 5),
            revision: Int(statement.integer(6)),
            status: status,
            createdByAgentID: optionalString(statement, 8),
            updatedByAgentID: optionalString(statement, 9),
            createdAtUnixMs: statement.integer(10),
            updatedAtUnixMs: statement.integer(11)
        )
        try asset.validate()
        return asset
    }

    static func teamAssetRevision(
        _ statement: PGRow
    ) -> LocalAgentTeamAssetRevision {
        .init(
            assetID: string(statement, 0),
            revision: Int(statement.integer(1)),
            title: string(statement, 2),
            markdown: string(statement, 3),
            editorAgentID: optionalString(statement, 4),
            createdAtUnixMs: statement.integer(5)
        )
    }

    static func todoTeamAssetSnapshot(
        _ statement: PGRow
    ) throws -> LocalAgentTodoTeamAssetSnapshot {
        guard let category = LocalAgentTeamAssetCategory(rawValue: string(statement, 3)) else {
            throw AgentGroupChatError.storage("invalid Todo team asset snapshot")
        }
        return .init(
            todoID: string(statement, 0),
            assetID: string(statement, 1),
            teamRoomID: string(statement, 2),
            category: category,
            title: string(statement, 4),
            markdown: string(statement, 5),
            revision: Int(statement.integer(6)),
            capturedAtUnixMs: statement.integer(7)
        )
    }

    static func agentProposal(_ statement: PGRow) throws -> LocalAgentCreationProposal {
        let draft: LocalAgentDraft
        do {
            draft = try JSONDecoder().decode(
                LocalAgentDraft.self,
                from: Data(string(statement, 6).utf8)
            )
        } catch {
            throw AgentGroupChatError.storage("invalid Agent creation proposal")
        }
        guard let status = LocalAgentCreationProposalStatus(rawValue: string(statement, 7)) else {
            throw AgentGroupChatError.storage("invalid Agent creation proposal status")
        }
        let proposal = LocalAgentCreationProposal(
            id: string(statement, 1),
            ownerUserID: string(statement, 0),
            roomID: string(statement, 2),
            proposerAgentID: string(statement, 3),
            sourceDeliveryID: string(statement, 4),
            requestKey: string(statement, 5),
            draft: draft,
            status: status,
            createdAgentID: optionalString(statement, 8),
            createdAtUnixMs: statement.integer(9),
            resolvedAtUnixMs: optionalInt64(statement, 10)
        )
        try proposal.validate()
        return proposal
    }

    static func projectProposal(
        _ statement: PGRow
    ) throws -> LocalProjectCreationProposal {
        let draft: LocalProjectCreationProposalDraft
        do {
            draft = try JSONDecoder().decode(
                LocalProjectCreationProposalDraft.self,
                from: Data(string(statement, 6).utf8)
            )
        } catch {
            throw AgentGroupChatError.storage("invalid project creation proposal")
        }
        guard let status = LocalProjectCreationProposalStatus(rawValue: string(statement, 7)) else {
            throw AgentGroupChatError.storage("invalid project creation proposal status")
        }
        let proposal = LocalProjectCreationProposal(
            id: string(statement, 1),
            ownerUserID: string(statement, 0),
            roomID: string(statement, 2),
            proposerAgentID: string(statement, 3),
            sourceDeliveryID: string(statement, 4),
            requestKey: string(statement, 5),
            draft: draft,
            status: status,
            createdProjectID: optionalString(statement, 8),
            createdAtUnixMs: statement.integer(9),
            resolvedAtUnixMs: optionalInt64(statement, 10)
        )
        try proposal.validate()
        return proposal
    }

    static func removalProposal(
        _ statement: PGRow
    ) throws -> LocalAgentRemovalProposal {
        let draft: LocalAgentRemovalProposalDraft
        do {
            draft = try JSONDecoder().decode(
                LocalAgentRemovalProposalDraft.self,
                from: Data(string(statement, 6).utf8)
            )
        } catch {
            throw AgentGroupChatError.storage("invalid Agent removal proposal")
        }
        guard let status = LocalAgentRemovalProposalStatus(rawValue: string(statement, 7)) else {
            throw AgentGroupChatError.storage("invalid Agent removal proposal status")
        }
        let proposal = LocalAgentRemovalProposal(
            id: string(statement, 1),
            ownerUserID: string(statement, 0),
            roomID: string(statement, 2),
            proposerAgentID: string(statement, 3),
            sourceDeliveryID: string(statement, 4),
            requestKey: string(statement, 5),
            draft: draft,
            status: status,
            createdAtUnixMs: statement.integer(8),
            resolvedAtUnixMs: optionalInt64(statement, 9)
        )
        try proposal.validate()
        return proposal
    }

    static func teamProposal(
        _ statement: PGRow
    ) throws -> LocalAgentTeamCreationProposal {
        let draft: LocalAgentTeamCreationProposalDraft
        do {
            draft = try JSONDecoder().decode(
                LocalAgentTeamCreationProposalDraft.self,
                from: Data(string(statement, 6).utf8)
            )
        } catch {
            throw AgentGroupChatError.storage("invalid team creation proposal")
        }
        guard let status = LocalAgentTeamCreationProposalStatus(rawValue: string(statement, 7)) else {
            throw AgentGroupChatError.storage("invalid team creation proposal status")
        }
        let proposal = LocalAgentTeamCreationProposal(
            id: string(statement, 1),
            ownerUserID: string(statement, 0),
            sourceRoomID: string(statement, 2),
            proposerAgentID: string(statement, 3),
            sourceDeliveryID: string(statement, 4),
            requestKey: string(statement, 5),
            draft: draft,
            status: status,
            createdRoomID: optionalString(statement, 8),
            createdAtUnixMs: statement.integer(9),
            resolvedAtUnixMs: optionalInt64(statement, 10)
        )
        try proposal.validate()
        return proposal
    }

    static func membershipProposal(
        _ statement: PGRow
    ) throws -> LocalAgentMembershipProposal {
        let draft: LocalAgentMembershipProposalDraft
        do {
            draft = try JSONDecoder().decode(
                LocalAgentMembershipProposalDraft.self,
                from: Data(string(statement, 6).utf8)
            )
        } catch {
            throw AgentGroupChatError.storage("invalid membership proposal")
        }
        guard let status = LocalAgentMembershipProposalStatus(
            rawValue: string(statement, 7)
        ) else {
            throw AgentGroupChatError.storage("invalid membership proposal status")
        }
        let proposal = LocalAgentMembershipProposal(
            id: string(statement, 1),
            ownerUserID: string(statement, 0),
            sourceRoomID: string(statement, 2),
            proposerAgentID: string(statement, 3),
            sourceDeliveryID: string(statement, 4),
            requestKey: string(statement, 5),
            draft: draft,
            status: status,
            createdAtUnixMs: statement.integer(8),
            resolvedAtUnixMs: optionalInt64(statement, 9)
        )
        try proposal.validate()
        return proposal
    }

    static func delivery(_ statement: PGRow) throws -> ProjectAgentDelivery {
        guard let triggerKind = ProjectAgentDeliveryTriggerKind(rawValue: string(statement, 6)),
              let status = ProjectAgentDeliveryStatus(rawValue: string(statement, 7)) else {
            throw AgentGroupChatError.storage("invalid delivery state")
        }
        return ProjectAgentDelivery(
            id: string(statement, 1),
            ownerUserID: string(statement, 0),
            roomID: string(statement, 2),
            messageID: string(statement, 3),
            rootMessageID: string(statement, 4),
            targetAgentID: string(statement, 5),
            triggerKind: triggerKind,
            status: status,
            attempt: Int(statement.integer(8)),
            hopCount: Int(statement.integer(9)),
            deduplicationKey: string(statement, 10),
            responseMessageID: optionalString(statement, 11),
            lastError: optionalString(statement, 12),
            claimedAtUnixMs: optionalInt64(statement, 13),
            completedAtUnixMs: optionalInt64(statement, 14),
            createdAtUnixMs: statement.integer(15)
        )
    }

    static func run(_ json: String) throws -> LocalAgentGroupChatRun {
        do {
            let run = try JSONDecoder().decode(LocalAgentGroupChatRun.self, from: Data(json.utf8))
            try run.validate()
            return run
        } catch let error as AgentGroupChatError {
            throw error
        } catch {
            throw AgentGroupChatError.storage("invalid Agent run record")
        }
    }

    static func readCursor(_ statement: PGRow) -> ProjectAgentReadCursor {
        .init(
            ownerUserID: string(statement, 0),
            roomID: string(statement, 1),
            agentID: string(statement, 2),
            messageID: string(statement, 3),
            messageCreatedAtUnixMs: statement.integer(4),
            updatedAtUnixMs: statement.integer(5)
        )
    }

    static func messageAttachment(
        _ statement: PGRow
    ) throws -> ProjectAgentMessageAttachment {
        guard let kind = ConversationAttachmentKind(rawValue: string(statement, 4)),
              let origin = ConversationAttachmentOrigin(rawValue: string(statement, 5)) else {
            throw AgentGroupChatError.storage("invalid message attachment")
        }
        return .init(
            id: string(statement, 0),
            name: string(statement, 1),
            mimeType: string(statement, 2),
            size: Int(statement.integer(3)),
            kind: kind,
            origin: origin,
            sha256: optionalString(statement, 6),
            syncStatus: ProjectAgentMessageAttachmentSyncStatus(
                rawValue: string(statement, 7)
            ) ?? .localOnly,
            artifactID: optionalString(statement, 8),
            storageProvider: optionalString(statement, 9),
            bucket: optionalString(statement, 10),
            objectKey: optionalString(statement, 11),
            remoteViewPath: optionalString(statement, 12),
            uploadError: optionalString(statement, 13),
            syncedAtUnixMs: optionalInt64(statement, 14)
        )
    }

    private static func decodeStrings(_ value: String) throws -> [String] {
        do {
            return try JSONDecoder().decode([String].self, from: Data(value.utf8))
        } catch {
            throw AgentGroupChatError.storage("invalid string list")
        }
    }

    private static func string(_ statement: PGRow, _ index: Int32) -> String {
        statement.text(index) ?? ""
    }

    private static func optionalString(_ statement: PGRow, _ index: Int32) -> String? {
        statement.text(index)
    }

    private static func optionalData(_ statement: PGRow, _ index: Int32) -> Data? {
        statement.blob(index)
    }

    private static func optionalInt64(_ statement: PGRow, _ index: Int32) -> Int64? {
        statement.text(index) == nil
            ? nil
            : statement.integer(index)
    }
}
