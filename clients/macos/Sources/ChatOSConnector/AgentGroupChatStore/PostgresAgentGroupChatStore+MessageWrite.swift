import ChatOSAgentRuntime
import ChatOSCore
import CryptoKit
import Foundation

public struct AgentGroupChatIdempotentPostResult: Sendable {
    public let message: ProjectAgentMessage
    public let deliveries: [ProjectAgentDelivery]
    public let deduplicated: Bool
}

extension PostgresAgentGroupChatStore {
    func replayAgentSend(
        ownerUserID: String, identity: ProjectAgentMessageSendIdentity
    ) throws -> AgentGroupChatPostResult? {
        let receipt = try query("""
            SELECT signature, message_id, deliveries_json, routing_stop_reason
            FROM local_agent_message_send_receipts WHERE owner_user_id = ? AND send_key = ?
            """, [.text(ownerUserID), .text(identity.key)]) { statement in
            (Self.string(statement, 0), Self.string(statement, 1), Self.string(statement, 2), Self.optionalString(statement, 3))
        }.first
        guard let (signature, messageID, deliveriesJSON, stopReason) = receipt else { return nil }
        guard signature == identity.signature else { throw AgentGroupChatError.conflict }
        guard let message = try readMessage(ownerUserID: ownerUserID, messageID: messageID) else {
            throw AgentGroupChatError.storage("missing message for send receipt")
        }
        let deliveries = try JSONDecoder().decode([ProjectAgentDelivery].self, from: Data(deliveriesJSON.utf8))
        return .init(message: message, deliveries: deliveries, routingStopReason: stopReason)
    }

    private func recordSend(
        owner: String, identity: ProjectAgentMessageSendIdentity, messageID: String,
        deliveries: [ProjectAgentDelivery], stopReason: String?
    ) throws {
        let deliveriesJSON = String(decoding: try JSONEncoder().encode(deliveries), as: UTF8.self)
        try execute("""
            INSERT INTO local_agent_message_send_receipts
                (owner_user_id, send_key, signature, message_id, deliveries_json, routing_stop_reason)
            VALUES (?, ?, ?, ?, ?, ?)
            """, [.text(owner), .text(identity.key), .text(identity.signature),
                   .text(messageID), .text(deliveriesJSON), .optionalText(stopReason)])
    }

    public func postMessageIdempotently(
        ownerUserID: String,
        roomID: String,
        draft: ProjectAgentMessageDraft,
        limits: AgentGroupChatRoutingLimits = .init()
    ) throws -> AgentGroupChatIdempotentPostResult {
        guard let causationID = draft.causationID else {
            throw AgentGroupChatError.invalidField("causationID")
        }
        try AgentGroupChatValidation.identifier(causationID, field: "causationID")
        if let existing = try AgentMessageRepository.findByCausationID(
            database,
            ownerUserID: ownerUserID,
            roomID: roomID,
            causationID: causationID,
            preparedStatement: recordPreparedStatement,
            row: readMessage
        ) {
            return .init(message: existing, deliveries: [], deduplicated: true)
        }
        let result = try postMessage(
            ownerUserID: ownerUserID,
            roomID: roomID,
            draft: draft,
            limits: limits
        )
        return .init(
            message: result.message,
            deliveries: result.deliveries,
            deduplicated: false
        )
    }

    public func postMessage(
        ownerUserID: String,
        roomID: String,
        draft: ProjectAgentMessageDraft,
        limits: AgentGroupChatRoutingLimits = .init()
    ) throws -> AgentGroupChatPostResult {
        try AgentGroupChatValidation.identifier(ownerUserID, field: "ownerUserID")
        try AgentGroupChatValidation.identifier(roomID, field: "roomID")
        try draft.validate()
        try limits.validate()
        var attachmentDirectoryToRemove: URL?
        let voiceRoute = voiceRoute(owner: ownerUserID, room: roomID, draft: draft)
        do {
            let result: AgentGroupChatPostResult = try transaction {
            if let identity = draft.sendIdentity, let replay = try replayAgentSend(ownerUserID: ownerUserID, identity: identity) {
                return replay
            }
            // Independent task publications outlive the manager that dispatched them.
            if draft.senderKind == .agent, let source = draft.causationID, draft.sourceRunID != nil,
               !source.hasPrefix("agent-direct-graph-") {
                try checkReplyAuthority(owner: ownerUserID, delivery: source, requiresRunning: true)
            }
            guard let room = try AgentConversationRepository.room(
                database, ownerUserID: ownerUserID, roomID: roomID, forHumanPost: draft.senderKind == .human,
                preparedStatement: recordPreparedStatement
            ), room.status == .active else { throw AgentGroupChatError.notFound }
            if draft.selectedProjects != nil, room.conversationKind != .humanAgentDirect, !room.isGroupChat {
                throw AgentGroupChatError.invalidField("selectedProjects")
            }
            // A single membership snapshot validates every explicit mention and is also reused
            // for direct-conversation routing. Previously each mentioned Agent performed its own
            // SELECT, so message-send latency grew linearly before any message was persisted.
            let activeMemberIDs: [String]? = if room.conversationKind.isDirect || room.isGroupChat
                || !draft.mentionedAgentIDs.isEmpty {
                try AgentConversationRepository.activeMemberIDs(
                    database,
                    ownerUserID: ownerUserID,
                    roomID: roomID,
                    preparedStatement: recordPreparedStatement
                )
            } else {
                nil
            }
            let activeMemberIDSet = activeMemberIDs.map(Set.init)
            try validateSender(
                ownerUserID: ownerUserID,
                roomID: roomID,
                draft: draft,
                activeMemberIDs: activeMemberIDSet
            )
            if let replyToMessageID = draft.replyToMessageID, replyToMessageID != draft.rootMessageID {
                try requireMessage(ownerUserID: ownerUserID, roomID: roomID, messageID: replyToMessageID)
            }
            if let rootMessageID = draft.rootMessageID {
                // Serialize replies to one discussion before checking who has already been woken.
                let lock = room.isGroupChat ? " FOR NO KEY UPDATE" : ""
                guard try scalarInt64("""
                    SELECT 1 FROM project_agent_messages WHERE owner_user_id = ? AND room_id = ? AND id = ?
                    """ + lock, [.text(ownerUserID), .text(roomID), .text(rootMessageID)]) == 1 else {
                    throw AgentGroupChatError.invalidField("messageReference")
                }
            }
            if !draft.mentionedAgentIDs.isEmpty,
               !draft.mentionedAgentIDs.allSatisfy({ activeMemberIDSet?.contains($0) == true }) {
                throw AgentGroupChatError.notMember
            }

            // checkReplyAuthority locked the delivery. A second tool call in the
            // same turn can get a new call ID even when sending an identical reply.
            let replyIdentity: ProjectAgentMessageSendIdentity?
            if (room.conversationKind == .humanAgentDirect || room.isGroupChat), draft.senderKind == .agent,
               voiceRoute == nil, draft.attachmentItems.isEmpty, room.isGroupChat || draft.mentionedAgentIDs.isEmpty,
               let run = draft.sourceRunID, let delivery = draft.causationID,
               !delivery.hasPrefix("agent-direct-graph-"), !delivery.hasPrefix("voice-task-") {
                let fields = [roomID, draft.senderID, run, delivery, draft.replyToMessageID ?? "",
                              draft.content.trimmingCharacters(in: .whitespacesAndNewlines)] + draft.mentionedAgentIDs.sorted()
                let digest = NativePluginManifestLoader.sha256(String(decoding: try JSONEncoder().encode(fields), as: UTF8.self))
                let key = ProjectAgentMessageSendIdentity(key: "direct-reply:" + digest, signature: digest)
                if let prior = try replayAgentSend(ownerUserID: ownerUserID, identity: key) {
                    if let identity = draft.sendIdentity {
                        try recordSend(owner: ownerUserID, identity: identity, messageID: prior.message.id,
                                       deliveries: [], stopReason: prior.routingStopReason)
                    }
                    return .init(message: prior.message, deliveries: [], routingStopReason: prior.routingStopReason)
                }
                replyIdentity = key
            } else { replyIdentity = nil }

            let messageID = UUID().uuidString.lowercased()
            let rootMessageID = draft.rootMessageID ?? messageID
            var now = Self.now()
            // Direct receipts may follow one another within a millisecond.
            // Give them the same monotonic order as scoped user messages so
            // sorting by timestamp/UUID cannot put progress after the result.
            if draft.selectedProjects != nil,
               draft.senderKind == .human || draft.causationID?.hasPrefix("agent-direct-graph-") == true {
                let previous = try scalarInt64("""
                    SELECT COALESCE(MAX(created_at_unix_ms), 0)
                    FROM project_agent_messages WHERE owner_user_id = ? AND room_id = ?
                    """, [.text(ownerUserID), .text(roomID)])
                if previous < Int64.max { now = max(now, previous + 1) }
            }
            let projects = draft.selectedProjects ?? (room.isGroupChat ? [] : nil)
            let selectionJSON = try projects.map {
                String(decoding: try JSONEncoder().encode($0), as: UTF8.self)
            }
            try execute(
                """
                INSERT INTO project_agent_messages (
                    owner_user_id, id, room_id, sender_kind, sender_id, content,
                    reply_to_message_id, source_run_id, causation_id, root_message_id,
                    hop_count, created_at_unix_ms, project_selection_json, voice_call_id, voice_task_reference
                ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                """,
                [
                    .text(ownerUserID), .text(messageID), .text(roomID),
                    .text(draft.senderKind.rawValue), .text(draft.senderID), .text(draft.content),
                    .optionalText(draft.replyToMessageID), .optionalText(draft.sourceRunID),
                    .optionalText(draft.causationID), .text(rootMessageID),
                    .integer(Int64(draft.hopCount)), .integer(now), .optionalText(selectionJSON),
                    .optionalText(draft.attachmentItems.isEmpty && !(draft.senderKind == .agent && voiceRoute?.durableReplies == true)
                        ? voiceRoute?.id.uuidString : nil),
                    .optionalText(draft.senderKind == .human ? voiceRoute?.reference : nil),
                ]
            )
            if room.conversationKind == .humanAgentDirect, draft.selectedProjects != nil, voiceRoute == nil, draft.senderKind != .system,
               DirectChatMemory.safeText(draft.content) != nil,
               draft.causationID?.hasPrefix("voice-task-") != true,
               draft.causationID?.hasPrefix("agent-direct-graph-") != true {
                try execute("""
                    INSERT INTO local_agent_direct_memory_queue(owner_user_id, message_id) VALUES (?, ?)
                    """, [.text(ownerUserID), .text(messageID)])
            }
            try AgentMessageRepository.insertMentions(
                database,
                ownerUserID: ownerUserID,
                messageID: messageID,
                agentIDs: draft.mentionedAgentIDs,
                preparedStatement: recordPreparedStatement
            )

            if !draft.attachmentItems.isEmpty {
                attachmentDirectoryToRemove = attachmentDirectoryURL(messageID: messageID)
            }
            let persistedAttachments = try persistMessageAttachments(
                ownerUserID: ownerUserID,
                messageID: messageID,
                drafts: draft.attachmentItems,
                queueAgentArtifacts: draft.senderKind == .agent
            )

            let message = ProjectAgentMessage(
                id: messageID,
                ownerUserID: ownerUserID,
                roomID: roomID,
                draft: draft,
                selectedProjects: projects,
                rootMessageID: rootMessageID,
                attachments: persistedAttachments,
                createdAtUnixMs: now
            )
            let candidates: [String]
            if room.isGroupChat {
                if draft.senderKind == .system || voiceRoute != nil || draft.causationID?.hasPrefix("agent-direct-graph-") == true {
                    // Task receipts have their own versioned delivery to the originating Agent.
                    candidates = []
                } else if !draft.mentionedAgentIDs.isEmpty {
                    candidates = draft.mentionedAgentIDs
                } else {
                    let participants: Set<String> = if draft.rootMessageID != nil {
                        try groupParticipants(owner: ownerUserID, root: rootMessageID)
                    } else { [] }
                    candidates = (activeMemberIDs ?? []).filter { !participants.contains($0) }
                }
            } else if room.conversationKind.isDirect {
                candidates = activeMemberIDs ?? []
            } else if !draft.mentionedAgentIDs.isEmpty {
                candidates = draft.mentionedAgentIDs
            } else if draft.senderKind == .human, let managerID = room.projectManagerAgentID {
                candidates = [managerID]
            } else {
                candidates = []
            }
            let targets = candidates.filter {
                !(draft.senderKind == .agent && $0 == draft.senderID)
            }
            if room.isGroupChat, targets.count > limits.maximumAgentRunsPerRootMessage {
                throw AgentGroupChatError.invalidField("mentionedAgentIDs")
            }
            let existingRunCount = try AgentDeliveryRepository.countForRootMessage(
                database,
                ownerUserID: ownerUserID,
                rootMessageID: rootMessageID,
                preparedStatement: recordPreparedStatement
            )
            let stopReason: String?
            if draft.hopCount > limits.maximumHopCount {
                stopReason = "本轮 Agent 协作已达到最大唤醒深度。"
            } else if existingRunCount + Int64(targets.count) > Int64(limits.maximumAgentRunsPerRootMessage) {
                stopReason = "本轮 Agent 协作已达到最大运行次数。"
            } else {
                stopReason = nil
            }

            var deliveries: [ProjectAgentDelivery] = []
            if stopReason == nil {
                let triggerKind: ProjectAgentDeliveryTriggerKind = if draft.mentionedAgentIDs.isEmpty {
                    .defaultAgent
                } else if draft.senderKind == .agent {
                    .agentMention
                } else {
                    .mention
                }
                deliveries = targets.map { targetAgentID in
                    let deliveryID = UUID().uuidString.lowercased()
                    let deduplicationKey = "\(messageID):\(targetAgentID)"
                    return ProjectAgentDelivery(
                        id: deliveryID,
                        ownerUserID: ownerUserID,
                        roomID: roomID,
                        messageID: messageID,
                        rootMessageID: rootMessageID,
                        targetAgentID: targetAgentID,
                        triggerKind: triggerKind,
                        status: .pending,
                        attempt: 0,
                        hopCount: draft.hopCount,
                        deduplicationKey: deduplicationKey,
                        createdAtUnixMs: now
                    )
                }
                try AgentDeliveryRepository.insert(
                    database,
                    deliveries: deliveries,
                    preparedStatement: recordPreparedStatement
                )
                if room.conversationKind == .humanAgentDirect, draft.senderKind == .human,
                   let projects = draft.selectedProjects, voiceRoute == nil,
                   draft.causationID?.hasPrefix("voice-task-") != true {
                    for next in deliveries {
                        try supersedeDirectReplies(with: next, projects: projects)
                    }
                }
            }
            for identity in [draft.sendIdentity, replyIdentity].compactMap({ $0 }) {
                try recordSend(owner: ownerUserID, identity: identity, messageID: messageID,
                               deliveries: deliveries, stopReason: stopReason)
            }
            return AgentGroupChatPostResult(
                message: message,
                deliveries: deliveries,
                routingStopReason: stopReason
            )
            }
            if draft.senderKind == .agent { voiceRoute?.replies.yield(result.message) }
            return result
        } catch {
            if let attachmentDirectoryToRemove {
                try? FileManager.default.removeItem(at: attachmentDirectoryToRemove)
            }
            throw error
        }
    }

    /// Implicit broadcasts reach each Agent once per discussion. Explicit mentions can
    /// bring a participant back, subject to the normal hop and run limits.
    private func groupParticipants(owner: String, root: String) throws -> Set<String> {
        let scope: [Value] = [.text(owner), .text(root)]
        return Set(try query("""
            SELECT target_agent_id FROM project_agent_deliveries WHERE owner_user_id = ? AND root_message_id = ?
            UNION ALL
            SELECT sender_id FROM project_agent_messages
            WHERE owner_user_id = ? AND root_message_id = ? AND sender_kind = 'agent'
            """, scope + scope) { Self.string($0, 0) })
    }

    public func messageAttachment(
        ownerUserID: String,
        roomID: String,
        messageID: String,
        attachmentID: String
    ) async throws -> ProjectAgentMessageAttachmentPayload? {
        try AgentGroupChatValidation.identifier(ownerUserID, field: "ownerUserID")
        try AgentGroupChatValidation.identifier(roomID, field: "roomID")
        try AgentGroupChatValidation.identifier(messageID, field: "messageID")
        try AgentGroupChatValidation.identifier(attachmentID, field: "attachmentID")
        guard let stored = try AgentAttachmentRepository.messageAttachment(
            database,
            ownerUserID: ownerUserID,
            messageID: messageID,
            attachmentID: attachmentID,
            roomID: roomID,
            preparedStatement: recordPreparedStatement
        ) else { return nil }
        let fileURL = try attachmentFileURL(relativePath: stored.relativePath)
        if !FileManager.default.fileExists(atPath: fileURL.path) {
            guard stored.attachment.syncStatus == .synced,
                  let artifactID = stored.attachment.artifactID,
                  let expectedSHA256 = stored.attachment.sha256,
                  let agentArtifactStore else {
                throw AgentGroupChatError.storage("message attachment file is missing")
            }
            do {
                if let fileStore = agentArtifactStore as? any AgentArtifactFileServing {
                    let reference = try await fileStore.fileReference(
                        ownerUserID: ownerUserID,
                        artifactID: artifactID
                    )
                    try await AgentArtifactFileRestorer.restore(
                        reference,
                        to: fileURL,
                        expectedBytes: stored.attachment.size,
                        expectedSHA256: expectedSHA256,
                        codeReadWorker: codeReadWorker
                    )
                } else {
                    let data = try await agentArtifactStore.read(
                        ownerUserID: ownerUserID,
                        artifactID: artifactID
                    )
                    guard data.count == stored.attachment.size,
                          Self.sha256(data) == expectedSHA256 else {
                        throw AgentArtifactFileRestoreError.invalidSource
                    }
                    try FileManager.default.createDirectory(
                        at: fileURL.deletingLastPathComponent(),
                        withIntermediateDirectories: true,
                        attributes: [.posixPermissions: 0o700]
                    )
                    try data.write(to: fileURL, options: .atomic)
                    try FileManager.default.setAttributes(
                        [.posixPermissions: 0o600],
                        ofItemAtPath: fileURL.path
                    )
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                throw AgentGroupChatError.storage(
                    "restored message attachment failed integrity check"
                )
            }
        }
        return ProjectAgentMessageAttachmentPayload(
            attachment: stored.attachment,
            localFileURL: fileURL
        )
    }

    public func claimNextAgentArtifactStorage(
        ownerUserID: String,
        nowUnixMs: Int64
    ) async throws -> ProjectAgentArtifactWriteJob? {
        try AgentGroupChatValidation.identifier(ownerUserID, field: "ownerUserID")
        guard nowUnixMs >= 0 else { throw AgentGroupChatError.invalidField("nowUnixMs") }
        try Task.checkCancellation()
        guard let candidate: AgentArtifactWriteCandidate = try transaction({
            guard let candidate = try AgentAttachmentRepository.nextUploadCandidate(
                database,
                ownerUserID: ownerUserID,
                nowUnixMs: nowUnixMs,
                preparedStatement: recordPreparedStatement
            ) else { return nil }
            try execute(
                """
                UPDATE project_agent_message_attachments
                SET sync_status = 'uploading', upload_attempt = ?, upload_error = NULL,
                    next_retry_at_unix_ms = ?
                WHERE owner_user_id = ? AND id = ?
                  AND sync_status IN ('queued', 'failed', 'uploading')
                  AND next_retry_at_unix_ms <= ?
                """,
                [
                    .integer(Int64(candidate.attempt)), .integer(nowUnixMs + 300_000),
                    .text(ownerUserID), .text(candidate.id), .integer(nowUnixMs),
                ]
            )
            return database.changes == 1 ? candidate : nil
        }) else { return nil }

        let fileURL = try attachmentFileURL(relativePath: candidate.relativePath)
        try Task.checkCancellation()
        return ProjectAgentArtifactWriteJob(
            attachmentID: candidate.id,
            roomID: candidate.roomID,
            attempt: candidate.attempt,
            request: .init(
                name: candidate.name,
                mimeType: candidate.mimeType,
                fileURL: fileURL,
                size: candidate.size,
                sha256: candidate.sha256,
                idempotencyKey: "agent-attachment:\(candidate.id)"
            )
        )
    }

    public func markAgentArtifactStored(
        ownerUserID: String,
        attachmentID: String,
        metadata: AgentArtifactMetadata,
        nowUnixMs: Int64
    ) throws {
        try AgentGroupChatValidation.identifier(ownerUserID, field: "ownerUserID")
        try AgentGroupChatValidation.identifier(attachmentID, field: "attachmentID")
        guard nowUnixMs >= 0 else { throw AgentGroupChatError.invalidField("nowUnixMs") }
        try execute(
            """
            UPDATE project_agent_message_attachments
            SET sync_status = 'synced', artifact_id = ?, storage_provider = ?, bucket = ?,
                object_key = ?, remote_view_path = ?, upload_error = NULL,
                synced_at_unix_ms = ?, next_retry_at_unix_ms = 0
            WHERE owner_user_id = ? AND id = ? AND sync_status = 'uploading'
              AND sha256 = ? AND size_bytes = ?
            """,
            [
                .text(metadata.artifactID), .text("local_agent_host"),
                .null, .null, .null, .integer(nowUnixMs),
                .text(ownerUserID), .text(attachmentID), .text(metadata.sha256),
                .integer(Int64(metadata.size)),
            ]
        )
        guard database.changes == 1 else { throw AgentGroupChatError.conflict }
    }

    public func markAgentArtifactStorageFailed(
        ownerUserID: String,
        attachmentID: String,
        attempt: Int,
        error: String,
        nowUnixMs: Int64
    ) throws {
        try AgentGroupChatValidation.identifier(ownerUserID, field: "ownerUserID")
        try AgentGroupChatValidation.identifier(attachmentID, field: "attachmentID")
        guard attempt > 0, nowUnixMs >= 0 else {
            throw AgentGroupChatError.invalidField("artifactUploadFailure")
        }
        let exponent = min(10, attempt - 1)
        let delay = min(Int64(3_600_000), Int64(5_000) * Int64(1 << exponent))
        let safeError = String(error.prefix(512))
        try execute(
            """
            UPDATE project_agent_message_attachments
            SET sync_status = 'failed', upload_error = ?, next_retry_at_unix_ms = ?
            WHERE owner_user_id = ? AND id = ? AND sync_status = 'uploading'
            """,
            [
                .text(safeError), .integer(nowUnixMs + delay),
                .text(ownerUserID), .text(attachmentID),
            ]
        )
    }

    public func retryAgentArtifactStorage(
        ownerUserID: String,
        attachmentID: String
    ) throws {
        try AgentGroupChatValidation.identifier(ownerUserID, field: "ownerUserID")
        try AgentGroupChatValidation.identifier(attachmentID, field: "attachmentID")
        try execute(
            """
            UPDATE project_agent_message_attachments
            SET sync_status = 'queued', upload_error = NULL, next_retry_at_unix_ms = 0
            WHERE owner_user_id = ? AND id = ? AND sync_status = 'failed'
            """,
            [.text(ownerUserID), .text(attachmentID)]
        )
    }

    public func nextAgentArtifactStorageDue(ownerUserID: String) throws -> Int64? {
        try AgentGroupChatValidation.identifier(ownerUserID, field: "ownerUserID")
        return try AgentAttachmentRepository.nextSyncDue(
            database,
            ownerUserID: ownerUserID,
            preparedStatement: recordPreparedStatement
        )
    }

    public func recordAgentMessageAttempt(
        ownerUserID: String,
        characterCount: Int,
        rejected: Bool,
        nowUnixMs: Int64
    ) throws {
        let policy = AgentCommunicationPolicy.standard
        let dimension: String
        switch characterCount {
        case ...policy.conciseMessageCharacters: dimension = "concise"
        case ...policy.recommendedMessageCharacters: dimension = "recommended"
        case ...policy.maximumMessageCharacters: dimension = "extended"
        default: dimension = "over_limit"
        }
        try recordAgentCommunicationMetric(
            ownerUserID: ownerUserID,
            name: "message_length",
            dimension: dimension,
            value: Int64(max(characterCount, 0)),
            nowUnixMs: nowUnixMs
        )
        if rejected {
            try recordAgentToolRejection(
                ownerUserID: ownerUserID,
                reason: .messageTooLong,
                nowUnixMs: nowUnixMs
            )
        }
    }

    public func recordAgentDocumentCreation(
        ownerUserID: String,
        outcome: AgentDocumentCreationMetricOutcome,
        bytes: Int = 0,
        nowUnixMs: Int64
    ) throws {
        try recordAgentCommunicationMetric(
            ownerUserID: ownerUserID,
            name: "document_create",
            dimension: outcome.rawValue,
            value: Int64(max(bytes, 0)),
            nowUnixMs: nowUnixMs
        )
    }

    public func recordAgentArtifactStorage(
        ownerUserID: String,
        outcome: AgentArtifactStorageMetricOutcome,
        bytes: Int,
        nowUnixMs: Int64
    ) throws {
        try recordAgentCommunicationMetric(
            ownerUserID: ownerUserID,
            name: "artifact_storage",
            dimension: outcome.rawValue,
            value: Int64(max(bytes, 0)),
            nowUnixMs: nowUnixMs
        )
    }

    public func recordAgentDocumentPreview(
        ownerUserID: String,
        outcome: AgentDocumentPreviewMetricOutcome,
        durationMilliseconds: Int64,
        nowUnixMs: Int64
    ) throws {
        try recordAgentCommunicationMetric(
            ownerUserID: ownerUserID,
            name: "document_preview",
            dimension: outcome.rawValue,
            value: max(durationMilliseconds, 0),
            nowUnixMs: nowUnixMs
        )
    }

    public func recordAgentToolRejection(
        ownerUserID: String,
        reason: AgentCommunicationRejectionMetricReason,
        nowUnixMs: Int64
    ) throws {
        try recordAgentCommunicationMetric(
            ownerUserID: ownerUserID,
            name: "tool_rejection",
            dimension: reason.rawValue,
            value: 1,
            nowUnixMs: nowUnixMs
        )
    }

    public func agentCommunicationMetricSnapshot(
        ownerUserID: String
    ) throws -> [AgentCommunicationMetricRow] {
        try AgentGroupChatValidation.identifier(ownerUserID, field: "ownerUserID")
        return try AgentCommunicationMetricRepository.snapshot(
            database,
            ownerUserID: ownerUserID,
            preparedStatement: recordPreparedStatement
        )
    }

    func recordAgentCommunicationMetric(
        ownerUserID: String,
        name: String,
        dimension: String,
        value: Int64,
        nowUnixMs: Int64
    ) throws {
        try AgentGroupChatValidation.identifier(ownerUserID, field: "ownerUserID")
        guard value >= 0, nowUnixMs >= 0 else {
            throw AgentGroupChatError.invalidField("communicationMetric")
        }
        try execute(
            """
            INSERT INTO local_agent_communication_metrics (
                owner_user_id, metric_name, dimension, event_count, total_value,
                maximum_value, updated_at_unix_ms
            ) VALUES (?, ?, ?, 1, ?, ?, ?)
            ON CONFLICT(owner_user_id, metric_name, dimension) DO UPDATE SET
                event_count = local_agent_communication_metrics.event_count + 1,
                total_value = local_agent_communication_metrics.total_value + excluded.total_value,
                maximum_value = GREATEST(local_agent_communication_metrics.maximum_value, excluded.maximum_value),
                updated_at_unix_ms = excluded.updated_at_unix_ms
            """,
            [
                .text(ownerUserID), .text(name), .text(dimension), .integer(value),
                .integer(value), .integer(nowUnixMs),
            ]
        )
    }

}
