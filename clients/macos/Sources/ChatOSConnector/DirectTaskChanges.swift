import ChatOSAgentRuntime
import ChatOSCore
import Foundation

extension PostgresAgentGroupChatStore {
    func pendingChange(_ key: DirectRoomKey) throws -> (String, TaskChangeCommand)? {
        try query("""
            SELECT graph_id,command_json FROM local_direct_change_intents
            WHERE owner_user_id=? AND room_id=? AND phase='prepared'
            """, [.text(key.owner), .text(key.room)]) { row in
                (Self.string(row, 0), try JSONDecoder().decode(TaskChangeCommand.self, from: Data(Self.string(row, 1).utf8)))
            }.first
    }

    func prepareChange(_ key: DirectRoomKey, graph: String, command: TaskChangeCommand) throws {
        try transaction {
            guard let operation = command.operation_id, command.room_id == key.room,
                  command.owner_user_id == key.owner, try isDirectRoomPaused(ownerUserID: key.owner, roomID: key.room),
                  try pendingChange(key) == nil,
                  let request = try directTaskRequest(ownerUserID: key.owner, graphID: graph),
                  request.taskID == command.task_id, request.source.roomID == key.room,
                  request.source.triggerMessageID == command.source_message_id,
                  try activeDirectTaskProfile(request) != nil else { throw AgentGroupChatError.conflict }
            try checkOriginCheckpoint(key, source: request.source)
            try execute("""
                INSERT INTO local_direct_change_intents
                    (owner_user_id,room_id,operation_id,graph_id,command_json,phase,created_at_unix_ms)
                VALUES (?,?,?,?,?,'prepared',?)
                """, [.text(key.owner), .text(key.room), .text(operation), .text(graph),
                      .text(try encodeJSON(command)), .integer(Self.now())])
        }
    }

    func finishChange(_ key: DirectRoomKey, command: TaskChangeCommand, confirmed: Bool) throws {
        try transaction {
            guard let operation = command.operation_id, let pending = try pendingChange(key),
                  pending.1 == command else { throw AgentGroupChatError.conflict }
            try execute("""
                UPDATE local_direct_change_intents SET phase=?
                WHERE owner_user_id=? AND room_id=? AND operation_id=? AND phase='prepared'
                """, [.text(confirmed ? "confirmed" : "rejected"), .text(key.owner), .text(key.room), .text(operation)])
            if confirmed {
                guard let request = try directTaskRequest(ownerUserID: key.owner, graphID: pending.0),
                      request.taskID == command.task_id else { throw AgentGroupChatError.conflict }
                if try checkOriginCheckpoint(key, source: request.source) {
                    try retireDelivery(key, id: request.source.deliveryID, cancelled: command.mode == "cancel")
                }
                try execute("""
                    UPDATE project_agent_deliveries SET status='cancelled',completed_at_unix_ms=?
                    WHERE owner_user_id=? AND room_id=? AND trigger_kind='direct_task_result' AND status='pending'
                      AND starts_with(deduplication_key, ?)
                    """, [.integer(Self.now()), .text(key.owner), .text(key.room), .text("direct-task-result:" + pending.0 + ":")])
            }
        }
    }

    // Only the manager that originally dispatched this graph may be retired.
    // A completed delivery is historical evidence and must remain unchanged.
    @discardableResult
    private func checkOriginCheckpoint(_ key: DirectRoomKey, source: LocalAgentChatRunContext) throws -> Bool {
        guard let delivery = try readDelivery(ownerUserID: key.owner, deliveryID: source.deliveryID),
              delivery.roomID == key.room, delivery.messageID == source.triggerMessageID,
              delivery.targetAgentID == source.agentID else { throw AgentGroupChatError.conflict }
        guard delivery.status == .pending || delivery.status == .running else { return false }
        if let run = try readRun(ownerUserID: key.owner, deliveryID: delivery.id) {
            guard run.context == source, run.checkpoint.inFlightCallID == nil,
                  run.checkpoint.status != .needsReview else { throw AgentGroupChatError.conflict }
        }
        return true
    }

    private func retireDelivery(_ key: DirectRoomKey, id: String, cancelled: Bool) throws {
        if var run = try readRun(ownerUserID: key.owner, deliveryID: id) {
            guard run.checkpoint.inFlightCallID == nil, run.checkpoint.status != .needsReview else {
                throw AgentGroupChatError.conflict
            }
            run.checkpoint.status = .failed
            run.checkpoint.stopReason = cancelled ? "cancelled_by_user" : "superseded_by_user"
            run.updatedAtUnixMs = max(Self.now(), run.updatedAtUnixMs)
            try saveRunInTransaction(run)
        }
        try execute("""
            UPDATE project_agent_deliveries SET status='cancelled',completed_at_unix_ms=?
            WHERE owner_user_id=? AND id=? AND status IN ('pending','running')
            """, [.integer(Self.now()), .text(key.owner), .text(id)])
        guard database.changes == 1 else { throw AgentGroupChatError.conflict }
    }

    // Retire the old checkpoint before writing the replacement user message.
    // The temporary release is private to this transaction, including postMessage's savepoint.
    func replacePausedDelivery(_ key: DirectRoomKey, text: String?) throws {
        try transaction {
            let work = try directRoomWork(ownerUserID: key.owner, roomID: key.room)
            guard work.isPaused, !work.hasTask, work.hasDelivery, try pendingChange(key) == nil else {
                throw AgentGroupChatError.conflict
            }
            let rows = try query("""
                SELECT id,message_id FROM project_agent_deliveries
                WHERE owner_user_id=? AND room_id=? AND status IN ('pending','running') AND trigger_kind <> 'heartbeat'
                """, [.text(key.owner), .text(key.room)]) { (Self.string($0, 0), Self.string($0, 1)) }
            guard rows.count == 1, let (id, messageID) = rows.first,
                  let origin = try message(ownerUserID: key.owner, roomID: key.room, messageID: messageID),
                  origin.senderKind == .human, origin.senderID == key.owner else { throw AgentGroupChatError.conflict }
            try retireDelivery(key, id: id, cancelled: text == nil)
            if let text {
                try setDirectRoomPaused(ownerUserID: key.owner, roomID: key.room, paused: false)
                let result = try postMessage(ownerUserID: key.owner, roomID: key.room, draft: .init(
                    senderKind: .human, senderID: key.owner, content: text,
                    replyToMessageID: messageID, rootMessageID: origin.rootMessageID,
                    selectedProjects: origin.selectedProjects
                ))
                guard !result.deliveries.isEmpty,
                      try setDirectRoomPaused(ownerUserID: key.owner, roomID: key.room, paused: true) else {
                    throw AgentGroupChatError.conflict
                }
            }
        }
    }

    func canReleaseChangedRoom(_ key: DirectRoomKey, except graph: String) throws -> Bool {
        let work = try directRoomWork(ownerUserID: key.owner, roomID: key.room)
        guard work.isPaused, !work.hasDelivery else { return false }
        return try scalarInt64("""
            SELECT COUNT(*) FROM local_agent_direct_task_dispatches
            WHERE owner_user_id=? AND finished=0 AND graph_id<>? AND request_json::json #>> '{source,roomID}'=?
            """, [.text(key.owner), .text(graph), .text(key.room)]) == 0
    }
}

extension NativeLocalAgentDirectProjectTasks {
    // A failed IPC response never authorizes an ordinary resume. Reuse the exact
    // saved operation, including its original versions, on recovery.
    func reconcileChange(_ key: DirectRoomKey, store: PostgresAgentGroupChatStore) async throws {
        guard let (graph, command) = try await store.pendingChange(key) else { return }
        guard let request = try await store.directTaskRequest(ownerUserID: key.owner, graphID: graph),
              try await store.activeDirectTaskProfile(request) != nil,
              command.owner_user_id == key.owner, command.room_id == key.room, command.task_id == request.taskID
        else { throw AgentGroupChatError.permissionDenied }
        do {
            _ = try await command.execute(client.host)
        } catch NativeLocalAgentHostError.hostError(let code, _, _) where ["conflict","not_found","invalid_command"].contains(code) {
            try await store.finishChange(key, command: command, confirmed: false)
            throw AgentGroupChatError.conflict
        }
        if command.mode == "cancel" {
            _ = try await confirmCancellation(request, store: store)
        }
        try await store.finishChange(key, command: command, confirmed: true)
        await wakeWorker()
    }

    public func changePausedWork(ownerUserID owner: String, roomID room: String,
                                 graphID: String?, text: String?) async throws {
        let key = DirectRoomKey(owner: owner, room: room)
        guard TaskChangeCommand.enabled, text == nil || !(text ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              (text?.count ?? 0) <= 4000, try await executionState(ownerUserID: owner, roomID: room) == .paused,
              changingPause.insert(key).inserted else { throw AgentGroupChatError.conflict }
        defer { changingPause.remove(key) }
        let store = try await groupChat.store()
        let release: Bool
        if let graphID {
            guard let request = try await store.directTaskRequest(ownerUserID: owner, graphID: graphID),
                  request.source.roomID == room, try await store.activeDirectTaskProfile(request) != nil else {
                throw AgentGroupChatError.permissionDenied
            }
            // A late dispatch can only create the original graph behind the existing room barrier.
            let graph = try await ensureGraph(request)
            guard let task = graph.tasks.first, !LocalAgentDirectTaskActivity.isTerminal(task.status) else {
                throw AgentGroupChatError.conflict
            }
            var command = TaskChangeCommand(owner_user_id: owner, task_id: task.taskID,
                                            source_message_id: request.source.triggerMessageID, room_id: room)
            let current = try await command.execute(client.host)
            guard current.can_dispatch, current.pause_generation != nil, current.task_version == Int64(exactly: task.version)
            else { throw AgentGroupChatError.conflict }
            command.type = "request_task_change"
            command.operation_id = UUID().uuidString.lowercased()
            command.expected_task_version = current.task_version
            command.expected_requirement_version = current.requirement_version
            command.expected_review_id = current.review_id
            command.pause_generation = current.pause_generation
            command.mode = text == nil ? "cancel" : "dispatch"
            command.content = text ?? "cancelled_by_user"
            try await store.prepareChange(key, graph: graphID, command: command)
            try await reconcileChange(key, store: store)
            release = try await store.canReleaseChangedRoom(key, except: graphID)
        } else {
            try await store.replacePausedDelivery(key, text: text)
            release = true
        }
        if release {
            _ = try await client.hostPause(key, false)
            try await store.setDirectRoomPaused(ownerUserID: owner, roomID: room, paused: false)
        }
        let agent = try await store.room(ownerUserID: owner, roomID: room)?.defaultAgentID
        await groupChat.publishChange(.init(ownerUserID: owner, roomID: room, agentID: agent, kind: .roomUpdated))
        await wakeWorker()
    }
}
