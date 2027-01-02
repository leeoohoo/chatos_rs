import ChatOSAgentRuntime
import ChatOSCore
import CryptoKit
import Foundation

extension PostgresAgentGroupChatStore {
    func hasOutstandingDeliveries(ownerUserID: String, lane: LocalAgentRunLane? = nil) throws -> Bool {
        try AgentGroupChatValidation.identifier(ownerUserID, field: "ownerUserID")
        return try AgentDeliveryRepository.hasOutstandingDeliveries(
            database,
            ownerUserID: ownerUserID,
            lane: lane,
            preparedStatement: recordPreparedStatement
        )
    }

    func hasPendingDeliveries(
        ownerUserID: String,
        roomID: String? = nil,
        lane: LocalAgentRunLane? = nil
    ) throws -> Bool {
        try AgentGroupChatValidation.identifier(ownerUserID, field: "ownerUserID")
        if let roomID {
            try AgentGroupChatValidation.identifier(roomID, field: "roomID")
        }
        return try AgentDeliveryRepository.hasPendingDeliveries(
            database,
            ownerUserID: ownerUserID,
            roomID: roomID,
            lane: lane,
            preparedStatement: recordPreparedStatement
        )
    }

    public func message(
        ownerUserID: String,
        roomID: String,
        messageID: String
    ) throws -> ProjectAgentMessage? {
        try AgentGroupChatValidation.identifier(ownerUserID, field: "ownerUserID")
        try AgentGroupChatValidation.identifier(roomID, field: "roomID")
        try AgentGroupChatValidation.identifier(messageID, field: "messageID")
        guard try readRoom(ownerUserID: ownerUserID, roomID: roomID) != nil else {
            throw AgentGroupChatError.notFound
        }
        let message = try readMessage(ownerUserID: ownerUserID, messageID: messageID)
        guard message?.roomID == roomID else { return nil }
        return message
    }

    /// Loads message context for a run list in one query instead of issuing one query per run.
    public func messages(
        ownerUserID: String,
        messageIDs: [String]
    ) throws -> [String: ProjectAgentMessage] {
        try AgentGroupChatValidation.identifier(ownerUserID, field: "ownerUserID")
        let ids = Array(Set(messageIDs)).sorted()
        guard ids.count <= 500 else { throw AgentGroupChatError.invalidField("messageIDs") }
        for id in ids {
            try AgentGroupChatValidation.identifier(id, field: "messageID")
        }
        let messages = try hydrateMessageRelations(AgentMessageRepository.findMany(
            database,
            ownerUserID: ownerUserID,
            messageIDs: ids,
            preparedStatement: recordPreparedStatement,
            row: readMessageBase
        ), ownerUserID: ownerUserID)
        return Dictionary(uniqueKeysWithValues: messages.map { ($0.id, $0) })
    }

    public func claimNextDelivery(
        ownerUserID: String,
        agentID: String,
        nowUnixMs: Int64
    ) throws -> ProjectAgentDelivery? {
        try claimNextDelivery(
            ownerUserID: ownerUserID,
            roomID: nil,
            agentID: agentID,
            lane: nil,
            nowUnixMs: nowUnixMs
        )
    }

    public func claimNextDelivery(
        ownerUserID: String,
        agentID: String,
        lane: LocalAgentRunLane,
        nowUnixMs: Int64
    ) throws -> ProjectAgentDelivery? {
        try claimNextDelivery(
            ownerUserID: ownerUserID,
            roomID: nil,
            agentID: agentID,
            lane: lane,
            nowUnixMs: nowUnixMs
        )
    }

    public func claimNextDelivery(
        ownerUserID: String,
        roomID: String,
        agentID: String,
        nowUnixMs: Int64
    ) throws -> ProjectAgentDelivery? {
        try AgentGroupChatValidation.identifier(roomID, field: "roomID")
        return try claimNextDelivery(
            ownerUserID: ownerUserID,
            roomID: Optional(roomID),
            agentID: agentID,
            lane: nil,
            nowUnixMs: nowUnixMs
        )
    }

    public func claimNextDelivery(
        ownerUserID: String,
        roomID: String,
        agentID: String,
        lane: LocalAgentRunLane,
        nowUnixMs: Int64
    ) throws -> ProjectAgentDelivery? {
        try AgentGroupChatValidation.identifier(roomID, field: "roomID")
        return try claimNextDelivery(
            ownerUserID: ownerUserID,
            roomID: Optional(roomID),
            agentID: agentID,
            lane: lane,
            nowUnixMs: nowUnixMs
        )
    }

    func usesScopedInbox(_ delivery: ProjectAgentDelivery) throws -> Bool {
        guard delivery.lane == .manager else { return false }
        return try scalarInt64("""
            SELECT count(*) FROM project_agent_messages
            WHERE owner_user_id = ? AND room_id = ? AND id = ? AND project_selection_json IS NOT NULL
            """, [.text(delivery.ownerUserID), .text(delivery.roomID), .text(delivery.messageID)]) == 1
    }

    // Cover the interval between committing a claim and registering the live worker.
    // This transient handoff cannot survive process exit like a saved checkpoint.
    func claimForScheduling(
        ownerUserID: String, roomID: String?, agentID: String, lane: LocalAgentRunLane?, nowUnixMs: Int64
    ) throws -> ProjectAgentDelivery? {
        if let roomID { try AgentGroupChatValidation.identifier(roomID, field: "roomID") }
        guard let delivery = try claimNextDelivery(
            ownerUserID: ownerUserID, roomID: roomID, agentID: agentID, lane: lane, nowUnixMs: nowUnixMs
        ) else { return nil }
        claimsBeingRegistered[delivery.id] = .init(owner: ownerUserID, room: delivery.roomID)
        return delivery
    }

    func finishClaimRegistration(_ deliveryID: String) {
        claimsBeingRegistered.removeValue(forKey: deliveryID)
    }

    private func claimNextDelivery(
        ownerUserID: String,
        roomID: String?,
        agentID: String,
        lane: LocalAgentRunLane?,
        nowUnixMs: Int64
    ) throws -> ProjectAgentDelivery? {
        try AgentGroupChatValidation.identifier(ownerUserID, field: "ownerUserID")
        try AgentGroupChatValidation.identifier(agentID, field: "agentID")
        guard nowUnixMs >= 0 else { throw AgentGroupChatError.invalidField("nowUnixMs") }
        return try transaction {
            guard let id = try AgentDeliveryRepository.nextPendingDeliveryID(
                database,
                ownerUserID: ownerUserID,
                agentID: agentID,
                roomID: roomID,
                lane: lane,
                preparedStatement: recordPreparedStatement
            ) else { return nil }
            try execute(
                """
                UPDATE project_agent_deliveries
                SET status = 'running', attempt = attempt + 1, claimed_at_unix_ms = ?,
                    completed_at_unix_ms = NULL, last_error = NULL
                WHERE owner_user_id = ? AND id = ? AND status = 'pending'
                """,
                [.integer(nowUnixMs), .text(ownerUserID), .text(id)]
            )
            guard database.changes == 1 else { throw AgentGroupChatError.conflict }
            return try readDelivery(ownerUserID: ownerUserID, deliveryID: id)
        }
    }

    /// A completed manager may still be releasing its in-process ownership while another drain
    /// claims the next wake. Return only an unstarted claim to the queue; never rewrite a Run.
    func deferUnstartedManagerDelivery(ownerUserID: String, deliveryID: String) throws {
        try transaction {
            try execute(
                """
                UPDATE project_agent_deliveries
                SET status = 'pending', claimed_at_unix_ms = NULL
                WHERE owner_user_id = ? AND id = ? AND status = 'running'
                  AND trigger_kind != 'todo'
                  AND NOT EXISTS (
                    SELECT 1 FROM local_agent_group_chat_runs run
                    WHERE run.owner_user_id = project_agent_deliveries.owner_user_id
                      AND run.delivery_id = project_agent_deliveries.id
                  )
                """,
                [.text(ownerUserID), .text(deliveryID)]
            )
        }
    }

    public func delivery(
        ownerUserID: String,
        deliveryID: String
    ) throws -> ProjectAgentDelivery? {
        try AgentGroupChatValidation.identifier(ownerUserID, field: "ownerUserID")
        try AgentGroupChatValidation.identifier(deliveryID, field: "deliveryID")
        return try readDelivery(ownerUserID: ownerUserID, deliveryID: deliveryID)
    }

    /// Loads delivery context for run lists in one query. UI refreshes must not scale as N+1
    /// Postgres round trips as historical runs accumulate.
    public func deliveries(
        ownerUserID: String,
        deliveryIDs: [String]
    ) throws -> [String: ProjectAgentDelivery] {
        try AgentGroupChatValidation.identifier(ownerUserID, field: "ownerUserID")
        let ids = Array(Set(deliveryIDs)).sorted()
        guard ids.count <= 500 else { throw AgentGroupChatError.invalidField("deliveryIDs") }
        for id in ids {
            try AgentGroupChatValidation.identifier(id, field: "deliveryID")
        }
        guard !ids.isEmpty else { return [:] }
        let deliveries = try AgentDeliveryRepository.deliveries(
            database,
            ownerUserID: ownerUserID,
            deliveryIDs: ids,
            preparedStatement: recordPreparedStatement
        )
        return Dictionary(uniqueKeysWithValues: deliveries.map { ($0.id, $0) })
    }

    public func completeDelivery(
        ownerUserID: String,
        deliveryID: String,
        responseMessageID: String,
        nowUnixMs: Int64
    ) throws -> ProjectAgentDelivery {
        try validateDeliveryMutation(
            ownerUserID: ownerUserID,
            deliveryID: deliveryID,
            nowUnixMs: nowUnixMs
        )
        try AgentGroupChatValidation.identifier(responseMessageID, field: "responseMessageID")
        return try transaction {
            guard let delivery = try readDelivery(ownerUserID: ownerUserID, deliveryID: deliveryID),
                  delivery.status == .running else {
                throw AgentGroupChatError.conflict
            }
            guard let response = try readMessage(ownerUserID: ownerUserID, messageID: responseMessageID),
                  response.roomID == delivery.roomID,
                  response.senderKind == .agent,
                  response.senderID == delivery.targetAgentID else {
                throw AgentGroupChatError.invalidField("responseMessageID")
            }
            try execute(
                """
                UPDATE project_agent_deliveries
                SET status = 'completed', response_message_id = ?, completed_at_unix_ms = ?
                WHERE owner_user_id = ? AND id = ? AND status = 'running'
                """,
                [
                    .text(responseMessageID), .integer(nowUnixMs),
                    .text(ownerUserID), .text(deliveryID),
                ]
            )
            guard database.changes == 1,
                  let updated = try readDelivery(ownerUserID: ownerUserID, deliveryID: deliveryID) else {
                throw AgentGroupChatError.conflict
            }
            return updated
        }
    }

    public func completeHeartbeatDelivery(
        ownerUserID: String,
        deliveryID: String,
        nowUnixMs: Int64
    ) throws -> ProjectAgentDelivery {
        try validateDeliveryMutation(
            ownerUserID: ownerUserID,
            deliveryID: deliveryID,
            nowUnixMs: nowUnixMs
        )
        return try transaction {
            guard let delivery = try readDelivery(
                ownerUserID: ownerUserID,
                deliveryID: deliveryID
            ), delivery.status == .running else {
                throw AgentGroupChatError.conflict
            }
            try execute(
                """
                UPDATE project_agent_deliveries
                SET status = 'completed', response_message_id = NULL, completed_at_unix_ms = ?
                WHERE owner_user_id = ? AND id = ? AND status = 'running'
                """,
                [.integer(nowUnixMs), .text(ownerUserID), .text(deliveryID)]
            )
            guard database.changes == 1 else {
                throw AgentGroupChatError.conflict
            }
            if delivery.triggerKind == .todo {
                try execute(
                    """
                    UPDATE local_agent_group_chat_runs
                    SET status = 'completed',
                        run_json = jsonb_set(jsonb_set(jsonb_set(run_json::jsonb,
                            '{checkpoint,status}', to_jsonb('completed'::text)),
                            '{checkpoint,stopReason}', 'null'),
                            '{updatedAtUnixMs}', to_jsonb(GREATEST(updated_at_unix_ms, ?)))::text,
                        updated_at_unix_ms = GREATEST(updated_at_unix_ms, ?)
                    WHERE owner_user_id = ? AND delivery_id = ?
                      AND status NOT IN ('completed', 'failed')
                    """,
                    [
                        .integer(nowUnixMs), .integer(nowUnixMs),
                        .text(ownerUserID), .text(deliveryID),
                    ]
                )
            }
            guard let updated = try readDelivery(
                    ownerUserID: ownerUserID,
                    deliveryID: deliveryID
                  ) else { throw AgentGroupChatError.conflict }
            return updated
        }
    }

    public func completeManagerCycleDelivery(
        ownerUserID: String,
        deliveryID: String,
        agentID: String,
        readThroughMessageIDsByRoom: [String: String],
        nowUnixMs: Int64,
        observedSuccesses: Set<String> = [], requestReport: AgentRequestReport? = nil
    ) throws -> ProjectAgentDelivery {
        try validateDeliveryMutation(
            ownerUserID: ownerUserID,
            deliveryID: deliveryID,
            nowUnixMs: nowUnixMs
        )
        try AgentGroupChatValidation.identifier(agentID, field: "agentID")
        guard readThroughMessageIDsByRoom.count <= 500 else {
            throw AgentGroupChatError.invalidField("readThroughMessages")
        }
        return try transaction {
            guard let delivery = try readDelivery(
                ownerUserID: ownerUserID,
                deliveryID: deliveryID
            ), delivery.status == .running, delivery.lane == .manager,
            delivery.targetAgentID == agentID else {
                throw AgentGroupChatError.conflict
            }
            let trigger = try readMessage(ownerUserID: ownerUserID, messageID: delivery.messageID)
            let isScoped = trigger?.selectedProjects != nil
            if isScoped, readThroughMessageIDsByRoom != [delivery.roomID: delivery.messageID] {
                throw AgentGroupChatError.conflict
            }
            var cursors: [ProjectAgentReadCursor] = []
            for (roomID, messageID) in readThroughMessageIDsByRoom.sorted(by: {
                $0.key < $1.key
            }) {
                try AgentGroupChatValidation.identifier(roomID, field: "roomID")
                try AgentGroupChatValidation.identifier(messageID, field: "messageID")
                guard try readMember(
                    ownerUserID: ownerUserID,
                    roomID: roomID,
                    agentID: agentID
                )?.status == .active,
                let message = try readMessage(
                    ownerUserID: ownerUserID,
                    messageID: messageID
                ), message.roomID == roomID else {
                    throw AgentGroupChatError.notFound
                }
                cursors.append(.init(
                    ownerUserID: ownerUserID,
                    roomID: roomID,
                    agentID: agentID,
                    messageID: messageID,
                    messageCreatedAtUnixMs: message.createdAtUnixMs,
                    updatedAtUnixMs: max(nowUnixMs, message.createdAtUnixMs)
                ))
            }
            if !isScoped {
                try AgentReadCursorRepository.upsert(
                    database,
                    cursors: cursors,
                    preparedStatement: recordPreparedStatement
                )
            }
            let reportID = isScoped && requestReport != nil ? try reportMessageID(delivery) : nil
            try execute(
                """
                UPDATE project_agent_deliveries
                SET status = 'completed', response_message_id = NULL,
                    completed_at_unix_ms = ?, request_report_json = ?, request_report_message_id = ?
                WHERE owner_user_id = ? AND id = ? AND status = 'running'
                """,
                [.integer(nowUnixMs), .optionalText(reportID == nil ? nil : try requestReport?.encoded()),
                 .optionalText(reportID), .text(ownerUserID), .text(deliveryID)]
            )
            guard database.changes == 1,
                  let updated = try readDelivery(
                    ownerUserID: ownerUserID,
                    deliveryID: deliveryID
                  ) else { throw AgentGroupChatError.conflict }
            // Only wakes actually covered by this run's inbox read can be folded into its cycle.
            // Later arrivals and every existing checkpoint remain independently recoverable.
            if isScoped, !observedSuccesses.isEmpty {
                try completeObservedResults(delivery, receipts: observedSuccesses, now: nowUnixMs)
            }
            if !isScoped {
                try AgentDeliveryRepository.completeObservedManagerWakes(
                    database, ownerUserID: ownerUserID, agentID: agentID, cursors: cursors,
                    nowUnixMs: nowUnixMs, preparedStatement: recordPreparedStatement
                )
            }
            return updated
        }
    }

    public func failDelivery(
        ownerUserID: String,
        deliveryID: String,
        error: String,
        nowUnixMs: Int64
    ) throws -> ProjectAgentDelivery {
        try validateDeliveryMutation(
            ownerUserID: ownerUserID,
            deliveryID: deliveryID,
            nowUnixMs: nowUnixMs
        )
        try AgentGroupChatValidation.text(error, field: "error", maximumLength: 8_000)
        return try transaction {
            guard let delivery = try readDelivery(
                ownerUserID: ownerUserID,
                deliveryID: deliveryID
            ), delivery.status == .running else {
                throw AgentGroupChatError.conflict
            }
            try execute(
                """
                UPDATE project_agent_deliveries
                SET status = 'failed', last_error = ?, completed_at_unix_ms = ?
                WHERE owner_user_id = ? AND id = ? AND status = 'running'
                """,
                [.text(error), .integer(nowUnixMs), .text(ownerUserID), .text(deliveryID)]
            )
            guard database.changes == 1 else {
                throw AgentGroupChatError.conflict
            }
            if let todoID = delivery.todoID {
                try execute(
                    """
                    UPDATE local_agent_todos
                    SET status = 'blocked', blocked_reason = ?, updated_at_unix_ms = ?
                    WHERE owner_user_id = ? AND agent_id = ? AND id = ?
                    """,
                    [
                        .text(error), .integer(nowUnixMs), .text(ownerUserID),
                        .text(delivery.targetAgentID), .text(todoID),
                    ]
                )
            }
            guard let updated = try readDelivery(
                ownerUserID: ownerUserID,
                deliveryID: deliveryID
            ) else {
                throw AgentGroupChatError.conflict
            }
            return updated
        }
    }

    /// A manager Run that stopped for Human review must not monopolize the Agent's communication
    /// lane. Its checkpoint remains `needsReview`, while the delivery leaves the running queue so
    /// later Human messages, Todo notifications and heartbeats can continue.
    func quarantineNeedsReviewManagerDeliveries(
        ownerUserID: String,
        nowUnixMs: Int64
    ) throws -> Int {
        try AgentGroupChatValidation.identifier(ownerUserID, field: "ownerUserID")
        guard nowUnixMs >= 0 else { throw AgentGroupChatError.invalidField("nowUnixMs") }
        return try transaction {
            try execute(
                """
                UPDATE project_agent_deliveries
                SET status = 'failed', last_error = ?, completed_at_unix_ms = ?
                WHERE owner_user_id = ? AND status = 'running' AND trigger_kind != 'todo'
                  AND EXISTS (
                      SELECT 1 FROM local_agent_group_chat_runs run
                      WHERE run.owner_user_id = project_agent_deliveries.owner_user_id
                        AND run.delivery_id = project_agent_deliveries.id
                        AND run.status = ?
                  )
                """,
                [
                    .text("通讯 Run 中断，等待用户检查；后续通讯仍会继续。"),
                    .integer(nowUnixMs), .text(ownerUserID),
                    .text(AgentRunCheckpoint.Status.needsReview.rawValue),
                ]
            )
            return Int(database.changes)
        }
    }

    func reactivateManagerDeliveryForReview(
        ownerUserID: String,
        deliveryID: String,
        nowUnixMs: Int64,
        retryRun: LocalAgentGroupChatRun? = nil
    ) throws -> ProjectAgentDelivery {
        try validateDeliveryMutation(
            ownerUserID: ownerUserID,
            deliveryID: deliveryID,
            nowUnixMs: nowUnixMs
        )
        return try transaction {
            guard let delivery = try readDelivery(
                ownerUserID: ownerUserID,
                deliveryID: deliveryID
            ), delivery.status == .failed, delivery.lane == .manager else {
                throw AgentGroupChatError.conflict
            }
            // Serialize a resumed model request with the same room admission check as a new message.
            if retryRun != nil {
                guard try AgentConversationRepository.room(
                    database, ownerUserID: ownerUserID, roomID: delivery.roomID, forHumanPost: true,
                    preparedStatement: recordPreparedStatement
                )?.status == .active else { throw AgentGroupChatError.conflict }
            }
            try execute(
                """
                UPDATE project_agent_deliveries
                SET status = 'running', last_error = NULL, completed_at_unix_ms = NULL,
                    claimed_at_unix_ms = ?
                WHERE owner_user_id = ? AND id = ? AND status = 'failed'
                """,
                [.integer(nowUnixMs), .text(ownerUserID), .text(deliveryID)]
            )
            guard database.changes == 1,
                  let updated = try readDelivery(
                    ownerUserID: ownerUserID,
                    deliveryID: deliveryID
                  ) else { throw AgentGroupChatError.conflict }
            if let retryRun {
                guard let previous = try readRun(ownerUserID: ownerUserID, deliveryID: deliveryID),
                      previous.canRetryUnavailableModel || previous.canRetryHistoryLookup,
                      previous.id == retryRun.id,
                      previous.context == retryRun.context,
                      previous.checkpoint.modelCalls == retryRun.checkpoint.modelCalls,
                      previous.events.last?.id == retryRun.events.dropLast().last?.id else {
                    throw AgentGroupChatError.conflict
                }
                try saveRunInTransaction(retryRun)
            }
            return updated
        }
    }

    func roomActivity(ownerUserID: String, roomID: String, active: Set<String>) throws -> AgentRoomActivity {
        let work = try query("""
            SELECT d.id, d.status, d.trigger_kind, r.status, d.target_agent_id, d.claimed_at_unix_ms
            FROM project_agent_deliveries d
            LEFT JOIN local_agent_group_chat_runs r
              ON r.owner_user_id = d.owner_user_id AND r.delivery_id = d.id
            WHERE d.owner_user_id = ? AND d.room_id = ? AND d.status IN ('pending','running')
            ORDER BY d.target_agent_id, d.id
            """, [.text(ownerUserID), .text(roomID)]) {
                (Self.string($0, 0), Self.string($0, 1), Self.string($0, 2), Self.optionalString($0, 3),
                 Self.string($0, 4), $0.text(5) == nil ? nil : $0.integer(5))
            }
        var result = AgentRoomActivity()
        for (id, status, trigger, checkpoint, agent, claim) in work {
            if trigger == "todo" { result.hasTasks = true }
            if status == "pending" { result.queued += 1 }
            else if active.contains(id) {
                result.executing += 1
                if trigger != "todo" {
                    result.replies.append(.init(id: id, agentID: agent, claimedAtUnixMs: claim))
                }
            }
            else if checkpoint == "paused" { result.paused += 1 }
            else { result.awaitingRecovery += 1 }
        }
        return result
    }

    /// Atomically stops every queued or running delivery in one room. Pending work is cancelled;
    /// running work is failed and any durable Run is closed in the same Postgres transaction.
    public func stopOutstandingDeliveries(
        ownerUserID: String,
        roomID: String,
        reason: String,
        nowUnixMs: Int64
    ) throws -> Int {
        try stopDeliveryBatch(ownerUserID: ownerUserID, roomID: roomID, reason: reason, nowUnixMs: nowUnixMs).count
    }

    func stopDeliveryBatch(
        ownerUserID: String,
        roomID: String,
        reason: String,
        nowUnixMs: Int64
    ) throws -> [String] {
        try AgentGroupChatValidation.identifier(ownerUserID, field: "ownerUserID")
        try AgentGroupChatValidation.identifier(roomID, field: "roomID")
        try AgentGroupChatValidation.text(reason, field: "reason", maximumLength: 8_000)
        guard nowUnixMs >= 0 else { throw AgentGroupChatError.invalidField("nowUnixMs") }
        return try transaction {
            try stopOutstandingDeliveriesInTransaction(
                ownerUserID: ownerUserID,
                roomID: roomID,
                reason: reason,
                nowUnixMs: nowUnixMs
            )
        }
    }

    func interruptReply(ownerUserID: String, roomID: String, reply: AgentRoomActivity.Reply, nowUnixMs: Int64) throws {
        try transaction {
            guard let room = try readRoom(ownerUserID: ownerUserID, roomID: roomID), room.isGroupChat, room.status == .active,
                  let delivery = try AgentDeliveryRepository.delivery(
                    database, ownerUserID: ownerUserID, deliveryID: reply.id,
                    forUpdate: true, preparedStatement: recordPreparedStatement
                  ), delivery.roomID == roomID, delivery.targetAgentID == reply.agentID,
                  delivery.status == .running, delivery.lane == .manager,
                  delivery.claimedAtUnixMs == reply.claimedAtUnixMs else { throw AgentGroupChatError.conflict }
            _ = try closeLockedDeliveries(ownerUserID: ownerUserID, roomID: roomID, reason: "已中断本次回复。",
                nowUnixMs: nowUnixMs, batch: [(delivery.id, false)], interruptingReply: true)
        }
    }

    func stopOutstandingDeliveriesInTransaction(
        ownerUserID: String,
        roomID: String,
        reason: String,
        nowUnixMs: Int64
    ) throws -> [String] {
        guard try readRoom(ownerUserID: ownerUserID, roomID: roomID) != nil else {
            throw AgentGroupChatError.notFound
        }
        let batch = try AgentDeliveryRepository.lockOutstandingDeliveries(
            database,
            ownerUserID: ownerUserID,
            roomID: roomID,
            preparedStatement: recordPreparedStatement
        )
        return try closeLockedDeliveries(ownerUserID: ownerUserID, roomID: roomID, reason: reason,
                                         nowUnixMs: nowUnixMs, batch: batch, interruptingReply: false)
    }

    private func closeLockedDeliveries(
        ownerUserID: String, roomID: String, reason: String, nowUnixMs: Int64,
        batch: [(id: String, isTodo: Bool)], interruptingReply: Bool
    ) throws -> [String] {
        guard !batch.isEmpty else { return [] }
        let deliveryIDs = batch.map(\.id)
        let ids = try encodeStrings(deliveryIDs)

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let runs = try AgentRunRepository.listForOutstandingDeliveries(
            database,
            ownerUserID: ownerUserID,
            deliveryIDsJSON: ids,
            preparedStatement: recordPreparedStatement
        )
        var failedRunUpdates: [AgentRunRepository.FailedRunUpdate] = []
        for var run in runs {
            run.checkpoint.status = .failed
            run.contextRetryAtUnixMs = nil
            run.checkpoint.stopReason = reason
            run.events.append(.init(
                kind: interruptingReply ? "reply_interrupted" : "stopped_all",
                detail: reason,
                modelCalls: run.checkpoint.modelCalls
            ))
            run.updatedAtUnixMs = max(nowUnixMs, run.updatedAtUnixMs)
            try run.validate()
            let json = String(decoding: try encoder.encode(run), as: UTF8.self)
            failedRunUpdates.append(.init(
                id: run.id,
                json: json,
                updatedAtUnixMs: run.updatedAtUnixMs
            ))
        }
        let updatedRunCount = try AgentRunRepository.markFailed(
            database,
            ownerUserID: ownerUserID,
            updates: failedRunUpdates,
            preparedStatement: recordPreparedStatement
        )
        guard updatedRunCount == failedRunUpdates.count else {
            throw AgentGroupChatError.conflict
        }
        // Limit the stop to the locked snapshot. A later Human post starts a new batch.
        if batch.contains(where: \.isTodo) {
            try execute("""
                UPDATE local_agent_todos AS t
                SET status = 'cancelled', updated_at_unix_ms = GREATEST(t.updated_at_unix_ms, ?)
                FROM project_agent_deliveries AS d
                WHERE d.owner_user_id = ? AND d.room_id = ? AND d.trigger_kind = 'todo'
                  AND d.id IN (SELECT jsonb_array_elements_text(?::jsonb))
                  AND t.owner_user_id = d.owner_user_id AND t.team_room_id = d.room_id
                  AND t.agent_id = d.target_agent_id AND t.status = 'in_progress'
                  AND split_part(d.deduplication_key, ':attempt:', 1) = 'todo:' || t.id
                """, [.integer(nowUnixMs), .text(ownerUserID), .text(roomID), .text(ids)])
        }
        try execute(
            """
            UPDATE project_agent_deliveries
            SET status = CASE status WHEN 'running' THEN ? ELSE 'cancelled' END,
                last_error = ?, completed_at_unix_ms = ?
            WHERE owner_user_id = ? AND room_id = ? AND status IN ('pending', 'running')
              AND id IN (SELECT jsonb_array_elements_text(?::jsonb))
            """,
            [.text(interruptingReply ? "cancelled" : "failed"), .text(reason), .integer(nowUnixMs), .text(ownerUserID), .text(roomID), .text(ids)]
        )
        guard database.changes == Int32(deliveryIDs.count) else {
            throw AgentGroupChatError.conflict
        }
        return deliveryIDs
    }

    /// Stops one Agent's queued and running work across all rooms while leaving teammates alone.
    func stopOutstandingDeliveriesForAgentInTransaction(
        ownerUserID: String,
        agentID: String,
        reason: String,
        nowUnixMs: Int64
    ) throws -> Int {
        let deliveryIDs = try AgentDeliveryRepository.outstandingDeliveryIDs(
            database,
            ownerUserID: ownerUserID,
            agentID: agentID,
            preparedStatement: recordPreparedStatement
        )
        guard !deliveryIDs.isEmpty else { return 0 }

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let runs = try AgentRunRepository.listForOutstandingDeliveries(
            database,
            ownerUserID: ownerUserID,
            agentID: agentID,
            preparedStatement: recordPreparedStatement
        )
        var failedRunUpdates: [AgentRunRepository.FailedRunUpdate] = []
        for var run in runs {
            run.checkpoint.status = .failed
            run.checkpoint.stopReason = reason
            run.events.append(.init(
                kind: "agent_archived",
                detail: reason,
                modelCalls: run.checkpoint.modelCalls
            ))
            run.updatedAtUnixMs = max(nowUnixMs, run.updatedAtUnixMs)
            try run.validate()
            failedRunUpdates.append(.init(
                id: run.id,
                json: String(decoding: try encoder.encode(run), as: UTF8.self),
                updatedAtUnixMs: run.updatedAtUnixMs
            ))
        }
        let updatedRunCount = try AgentRunRepository.markFailed(
            database,
            ownerUserID: ownerUserID,
            updates: failedRunUpdates,
            preparedStatement: recordPreparedStatement
        )
        guard updatedRunCount == failedRunUpdates.count else {
            throw AgentGroupChatError.conflict
        }
        try execute(
            """
            UPDATE project_agent_deliveries
            SET status = CASE status WHEN 'running' THEN 'failed' ELSE 'cancelled' END,
                last_error = ?, completed_at_unix_ms = ?
            WHERE owner_user_id = ? AND target_agent_id = ?
              AND status IN ('pending', 'running')
            """,
            [.text(reason), .integer(nowUnixMs), .text(ownerUserID), .text(agentID)]
        )
        guard database.changes == Int32(deliveryIDs.count) else {
            throw AgentGroupChatError.conflict
        }
        return deliveryIDs.count
    }

}
