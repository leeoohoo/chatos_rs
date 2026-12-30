import ChatOSCore
import Foundation

public enum DirectRoomExecutionState: Equatable, Sendable {
    case active, pausing, paused
}

/// One chat's pending and running work. A scheduled heartbeat does not mean
/// the person has a task to pause. An executing heartbeat can still be paused.
public struct DirectRoomWork: Equatable, Sendable {
    public let isPaused: Bool
    public let hasDelivery: Bool
    public let hasTask: Bool
    public var hasWork: Bool { hasDelivery || hasTask }
}

public struct DirectRoomPausedError: LocalizedError {
    public init() {}
    public var errorDescription: String? { "私聊已暂停，请先点“继续”再发送。" }
}

struct DirectRoomKey: Hashable, Sendable {
    let owner: String
    let room: String
}

extension PostgresAgentGroupChatStore {
    private static let hasDirectDelivery = """
        EXISTS (SELECT 1 FROM project_agent_deliveries d
                LEFT JOIN local_agent_group_chat_runs run
                  ON run.owner_user_id = d.owner_user_id AND run.delivery_id = d.id
                WHERE d.owner_user_id = r.owner_user_id AND d.room_id = r.id AND d.status IN ('pending','running')
                  AND ((d.status = 'pending' AND d.trigger_kind <> 'heartbeat')
                       OR (d.status = 'running' AND (run.id IS NULL OR run.status IN ('ready','running')
                           OR (run.status = 'paused' AND (run.run_json::json #>> '{checkpoint,pausedByUser}' = 'true'
                               OR run.run_json::json #>> '{contextRetryAtUnixMs}' IS NOT NULL))))))
        """

    private static let hasDirectTask = """
        EXISTS (SELECT 1 FROM local_agent_direct_task_dispatches t
                WHERE t.owner_user_id = r.owner_user_id AND t.finished = 0
                  AND t.request_json::json #>> '{source,roomID}' = r.id)
        """

    public func directRoomWork(ownerUserID: String, roomID: String) throws -> DirectRoomWork {
        guard let result = try query("""
            SELECT r.execution_paused, CASE WHEN \(Self.hasDirectDelivery) THEN 1 ELSE 0 END,
                   CASE WHEN \(Self.hasDirectTask) THEN 1 ELSE 0 END
            FROM project_agent_rooms r WHERE r.owner_user_id = ? AND r.id = ?
              AND r.conversation_kind = 'human_agent_direct'
            """, [.text(ownerUserID), .text(roomID)], row: { row in
                DirectRoomWork(isPaused: row.integer(0) != 0, hasDelivery: row.integer(1) != 0, hasTask: row.integer(2) != 0)
            }).first else { throw AgentGroupChatError.notFound }
        return result
    }

    func isDirectRoomPaused(ownerUserID: String, roomID: String) throws -> Bool {
        try scalarInt64("""
            SELECT execution_paused FROM project_agent_rooms WHERE owner_user_id = ? AND id = ?
            """, [.text(ownerUserID), .text(roomID)]) == 1
    }

    func pausedDirectRoomIDs(ownerUserID: String) throws -> Set<String> {
        Set(try query("""
            SELECT id FROM project_agent_rooms WHERE owner_user_id = ? AND execution_paused = 1
            """, [.text(ownerUserID)]) { Self.string($0, 0) })
    }

    @discardableResult
    func setDirectRoomPaused(ownerUserID: String, roomID: String, paused: Bool) throws -> Bool {
        // Recheck when the click reaches the store. Finishing a task between
        // the last UI refresh and a pause must not lock an idle conversation.
        let predicate = paused
            ? "AND (r.execution_paused = 1 OR \(Self.hasDirectDelivery) OR \(Self.hasDirectTask))" : ""
        return try transaction {
            try execute("""
                UPDATE project_agent_rooms AS r SET execution_paused = ?
                WHERE r.owner_user_id = ? AND r.id = ? AND r.status = 'active'
                  AND r.conversation_kind = 'human_agent_direct' \(predicate)
                """, [.integer(paused ? 1 : 0), .text(ownerUserID), .text(roomID)])
            return database.changes == 1
        }
    }
}

extension NativeLocalAgentTaskClient {
    private struct PauseCommand: Encodable, Sendable {
        let type = "direct_room_pause"
        let owner_user_id: String
        let room_id: String
        let paused: Bool?
    }

    struct PauseReply: Decodable, Sendable {
        let type: String
        let paused: Bool
        let draining: Bool
    }

    func hostPause(_ key: DirectRoomKey, _ value: Bool?) async throws -> PauseReply {
        let reply: PauseReply = try await host.request(PauseCommand(
            owner_user_id: key.owner, room_id: key.room, paused: value
        ))
        guard reply.type == "direct_room_pause", value == nil || reply.paused == value else {
            throw NativeLocalAgentHostError.invalidResponse
        }
        return reply
    }
}

extension NativeLocalAgentDirectProjectTasks {
    /// A previous build could pause an empty room indefinitely. Opening that
    /// room must not run timers. A new user send can release only an idle hold.
    public func resumeIdleRoomForSend(ownerUserID: String, roomID: String) async throws {
        let store = try await groupChat.store()
        let work = try await store.directRoomWork(ownerUserID: ownerUserID, roomID: roomID)
        guard work.isPaused else { return }
        guard !work.hasWork, try await executionState(ownerUserID: ownerUserID, roomID: roomID) == .paused
        else { throw DirectRoomPausedError() }
        try await changePause(false, ownerUserID: ownerUserID, roomID: roomID, onlyIfIdle: true)
    }

    // Stop manager admission before closing the executor. On resume reverse the
    // order, so a new delivery never races a still-suspended executor.
    public func setPaused(_ paused: Bool, ownerUserID: String, roomID: String) async throws {
        try await changePause(paused, ownerUserID: ownerUserID, roomID: roomID, onlyIfIdle: false)
    }

    private func changePause(_ paused: Bool, ownerUserID: String, roomID: String, onlyIfIdle: Bool) async throws {
        let key = DirectRoomKey(owner: ownerUserID, room: roomID)
        guard changingPause.insert(key).inserted else { throw AgentGroupChatError.conflict }
        defer { changingPause.remove(key) }
        let store = try await groupChat.store()
        guard let room = try await store.room(ownerUserID: ownerUserID, roomID: roomID),
              room.status == .active, room.conversationKind == .humanAgentDirect else {
            throw AgentGroupChatError.notFound
        }
        if try await store.pendingChange(key) != nil {
            try await reconcileChange(key, store: store)
            throw DirectRoomPausedError()
        }
        if onlyIfIdle {
            let current = try await store.directRoomWork(ownerUserID: ownerUserID, roomID: roomID)
            guard current.isPaused else { return }
            guard !current.hasWork else { throw DirectRoomPausedError() }
        }
        if paused, try await !store.setDirectRoomPaused(ownerUserID: ownerUserID, roomID: roomID, paused: true) {
            return
        }
        _ = try await client.hostPause(key, paused)
        if !paused {
            try await store.setDirectRoomPaused(ownerUserID: ownerUserID, roomID: roomID, paused: false)
            await wakeWorker()
        }
        await groupChat.publishChange(.init(ownerUserID: ownerUserID, roomID: roomID,
                                            agentID: room.defaultAgentID, kind: .roomUpdated))
    }

    public func executionState(ownerUserID: String, roomID: String) async throws -> DirectRoomExecutionState {
        try await executionState(ownerUserID: ownerUserID, roomID: roomID, reconcile: true)
    }

    func executionState(ownerUserID: String, roomID: String, reconcile: Bool) async throws -> DirectRoomExecutionState {
        let store = try await groupChat.store()
        let key = DirectRoomKey(owner: ownerUserID, room: roomID)
        guard try await store.isDirectRoomPaused(ownerUserID: ownerUserID, roomID: roomID) else { return .active }
        if changingPause.contains(key) { return .pausing }
        let host = try await client.hostPause(key, nil)
        guard host.paused else {
            guard reconcile, !changingPause.contains(key) else { return .pausing }
            // Repair an interrupted two-store transition from the saved room intent.
            guard try await store.isDirectRoomPaused(ownerUserID: ownerUserID, roomID: roomID) else { return .active }
            if changingPause.contains(key) { return .pausing }
            try await setPaused(true, ownerUserID: ownerUserID, roomID: roomID)
            return .pausing
        }
        if reconcile, try await store.pendingChange(key) != nil {
            guard changingPause.insert(key).inserted else { return .pausing }
            defer { changingPause.remove(key) }
            try await reconcileChange(key, store: store)
        }
        if host.draining { return .pausing }
        if await store.claimsBeingRegistered.values.contains(key) { return .pausing }
        return await groupChat.activeDeliveryRegistry.isActive(in: key) ? .pausing : .paused
    }
}
