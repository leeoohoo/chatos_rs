import ChatOSCore
import Foundation

public enum DirectRoomExecutionState: Equatable, Sendable {
    case active, pausing, paused
}

struct DirectRoomKey: Hashable, Sendable {
    let owner: String
    let room: String
}

extension PostgresAgentGroupChatStore {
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

    func setDirectRoomPaused(ownerUserID: String, roomID: String, paused: Bool) throws {
        try transaction {
            try execute("""
                UPDATE project_agent_rooms SET execution_paused = ?
                WHERE owner_user_id = ? AND id = ? AND status = 'active' AND conversation_kind = 'human_agent_direct'
                """, [.integer(paused ? 1 : 0), .text(ownerUserID), .text(roomID)])
            guard database.changes == 1 else { throw AgentGroupChatError.notFound }
        }
    }
}

extension NativeLocalAgentDirectProjectTasks {
    private struct PauseCommand: Encodable, Sendable {
        let type = "direct_room_pause"
        let owner_user_id: String
        let room_id: String
        let paused: Bool?
    }

    private struct PauseReply: Decodable, Sendable {
        let type: String
        let paused: Bool
        let draining: Bool
    }

    private func hostPause(_ key: DirectRoomKey, _ value: Bool?) async throws -> PauseReply {
        let reply: PauseReply = try await client.host.request(PauseCommand(
            owner_user_id: key.owner, room_id: key.room, paused: value
        ))
        guard reply.type == "direct_room_pause", value == nil || reply.paused == value else {
            throw NativeLocalAgentHostError.invalidResponse
        }
        return reply
    }

    // Stop manager admission before closing the executor. On resume reverse the
    // order, so a new delivery never races a still-suspended executor.
    public func setPaused(_ paused: Bool, ownerUserID: String, roomID: String) async throws {
        let key = DirectRoomKey(owner: ownerUserID, room: roomID)
        guard changingPause.insert(key).inserted else { throw AgentGroupChatError.conflict }
        defer { changingPause.remove(key) }
        let store = try await groupChat.store()
        guard let room = try await store.room(ownerUserID: ownerUserID, roomID: roomID),
              room.status == .active, room.conversationKind == .humanAgentDirect else {
            throw AgentGroupChatError.notFound
        }
        if paused { try await store.setDirectRoomPaused(ownerUserID: ownerUserID, roomID: roomID, paused: true) }
        _ = try await hostPause(key, paused)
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
        let host = try await hostPause(key, nil)
        guard host.paused else {
            guard reconcile, !changingPause.contains(key) else { return .pausing }
            // Repair an interrupted two-store transition from the saved room intent.
            guard try await store.isDirectRoomPaused(ownerUserID: ownerUserID, roomID: roomID) else { return .active }
            if changingPause.contains(key) { return .pausing }
            try await setPaused(true, ownerUserID: ownerUserID, roomID: roomID)
            return .pausing
        }
        if host.draining { return .pausing }
        if await store.claimsBeingRegistered.values.contains(key) { return .pausing }
        return await groupChat.activeDeliveryRegistry.isActive(in: key) ? .pausing : .paused
    }
}
