import ChatOSAgentRuntime
import ChatOSCore
import CryptoKit
import Foundation

/// Decode the legacy project namespace at the storage boundary.
public enum AgentTeamScope: Sendable, Equatable {
    case group(roomID: String)
    case project(id: String)

    public init(projectID: String) {
        let prefix = "group:"
        if projectID.hasPrefix(prefix) { self = .group(roomID: String(projectID.dropFirst(prefix.count))) }
        else { self = .project(id: projectID) }
    }

    public var roomID: String? {
        if case .group(let id) = self { return id }
        return nil
    }
}

extension PostgresAgentGroupChatStore {
    func ensureHumanAgentDirectRooms(
        ownerUserID: String,
        agentIDs: [String],
        nowUnixMs: Int64
    ) throws -> [String: ProjectAgentRoom] {
        let ids = Array(Set(agentIDs)).sorted()
        guard !ids.isEmpty else { return [:] }
        let directKeysByAgentID = Dictionary(uniqueKeysWithValues: ids.map {
            ($0, "human:\(ownerUserID)|agent:\($0)")
        })
        let agentIDsByDirectKey = Dictionary(
            uniqueKeysWithValues: directKeysByAgentID.map { ($0.value, $0.key) }
        )
        func roomsByAgentID(_ rooms: [ProjectAgentRoom]) -> [String: ProjectAgentRoom] {
            Dictionary(uniqueKeysWithValues: rooms.compactMap { room in
                guard let directKey = room.directKey,
                      let agentID = agentIDsByDirectKey[directKey] else {
                    return nil
                }
                return (agentID, room)
            })
        }

        let existing = try AgentConversationRepository.directRooms(
            database,
            ownerUserID: ownerUserID,
            directKeys: Array(directKeysByAgentID.values),
            preparedStatement: recordPreparedStatement
        )
        let existingByAgentID = roomsByAgentID(existing)
        guard existingByAgentID.count != ids.count else { return existingByAgentID }

        return try transaction {
            // Recheck under the write transaction in case another connection created one of the
            // unique direct rooms after the read-only fast path.
            let current = try AgentConversationRepository.directRooms(
                database,
                ownerUserID: ownerUserID,
                directKeys: Array(directKeysByAgentID.values),
                preparedStatement: recordPreparedStatement
            )
            var result = roomsByAgentID(current)
            let missingIDs = ids.filter { result[$0] == nil }
            let profiles = try AgentProfileRepository.findMany(
                database,
                ownerUserID: ownerUserID,
                agentIDs: missingIDs,
                preparedStatement: recordPreparedStatement
            )
            let profilesByID = Dictionary(uniqueKeysWithValues: profiles.map { ($0.id, $0) })
            guard missingIDs.allSatisfy({ profilesByID[$0]?.status == .active }) else {
                throw AgentGroupChatError.notFound
            }

            var rooms: [ProjectAgentRoom] = []
            var members: [ProjectAgentRoomMember] = []
            for agentID in missingIDs {
                guard let profile = profilesByID[agentID] else {
                    throw AgentGroupChatError.notFound
                }
                let roomID = UUID().uuidString.lowercased()
                let room = ProjectAgentRoom(
                    id: roomID,
                    ownerUserID: ownerUserID,
                    projectID: "direct:\(roomID)",
                    draft: .init(name: profile.draft.name),
                    defaultAgentID: agentID,
                    conversationKind: .humanAgentDirect,
                    directKey: directKeysByAgentID[agentID],
                    createdAtUnixMs: nowUnixMs,
                    updatedAtUnixMs: nowUnixMs
                )
                let member = ProjectAgentRoomMember(
                    ownerUserID: ownerUserID,
                    roomID: roomID,
                    agentID: agentID,
                    draft: .init(
                        role: profile.draft.name,
                        responsibility: profile.draft.description
                    ),
                    joinedAtUnixMs: nowUnixMs
                )
                try room.validate()
                try member.validate()
                rooms.append(room)
                members.append(member)
                result[agentID] = room
            }
            try AgentConversationRepository.insertRooms(
                database,
                rooms: rooms,
                preparedStatement: recordPreparedStatement
            )
            try AgentConversationRepository.insertMembers(
                database,
                members: members,
                preparedStatement: recordPreparedStatement
            )
            return result
        }
    }

    /// Create an independent conversation, with no project, manager or implicit member grants.
    public func createGroupChat(ownerUserID owner: String, name: String, agentIDs: [String]) throws -> ProjectAgentRoom {
        let id = UUID().uuidString.lowercased()
        let timestamp = Self.now()
        let room = ProjectAgentRoom(id: id, ownerUserID: owner, projectID: "group:" + id,
            draft: .init(name: name.trimmingCharacters(in: .whitespacesAndNewlines)),
            createdAtUnixMs: timestamp, updatedAtUnixMs: timestamp)
        try room.validate()
        return try transaction {
            try AgentConversationRepository.insertRooms(database, rooms: [room], preparedStatement: recordPreparedStatement)
            for agentID in agentIDs {
                guard let profile = try readAgent(ownerUserID: owner, agentID: agentID),
                      profile.status == .active else { throw AgentGroupChatError.notMember }
                _ = try addMember(ownerUserID: owner, roomID: id, agentID: agentID,
                                  draft: .init(role: profile.draft.name))
            }
            return room
        }
    }

    public func createRoom(
        ownerUserID: String,
        projectID: String,
        draft: ProjectAgentRoomDraft
    ) throws -> ProjectAgentRoom {
        try AgentGroupChatValidation.identifier(ownerUserID, field: "ownerUserID")
        try AgentGroupChatValidation.identifier(projectID, field: "projectID")
        try draft.validate()
        return try transaction {
            guard try readActiveRoom(ownerUserID: ownerUserID, projectID: projectID) == nil else {
                throw AgentGroupChatError.conflict
            }
            let now = Self.now()
            let room = ProjectAgentRoom(
                id: UUID().uuidString.lowercased(),
                ownerUserID: ownerUserID,
                projectID: projectID,
                draft: draft,
                createdAtUnixMs: now,
                updatedAtUnixMs: now
            )
            try room.validate()
            try execute(
                """
                INSERT INTO project_agent_rooms (
                    owner_user_id, id, project_id, name, goal, default_agent_id, status,
                    created_at_unix_ms, updated_at_unix_ms
                ) VALUES (?, ?, ?, ?, ?, NULL, 'active', ?, ?)
                """,
                [
                    .text(ownerUserID), .text(room.id), .text(projectID), .text(draft.name),
                    .text(draft.goal), .integer(now), .integer(now),
                ]
            )
            return room
        }
    }

    public func createManagedRoom(
        ownerUserID: String,
        projectID: String,
        draft: ProjectAgentRoomDraft,
        projectManagerAgentID: String
    ) throws -> ProjectAgentRoom {
        try AgentGroupChatValidation.identifier(ownerUserID, field: "ownerUserID")
        try AgentGroupChatValidation.identifier(projectID, field: "projectID")
        try AgentGroupChatValidation.identifier(
            projectManagerAgentID,
            field: "projectManagerAgentID"
        )
        try draft.validate()
        return try transaction {
            try insertManagedRoom(ownerUserID: ownerUserID, projectID: projectID,
                                  draft: draft, projectManagerAgentID: projectManagerAgentID)
        }
    }

    /// The caller owns the transaction, including any newly provisioned profiles.
    func insertManagedRoom(
        ownerUserID: String, projectID: String, draft: ProjectAgentRoomDraft,
        projectManagerAgentID: String
    ) throws -> ProjectAgentRoom {
        guard try readActiveRoom(ownerUserID: ownerUserID, projectID: projectID) == nil else {
            throw AgentGroupChatError.conflict
        }
        guard let manager = try readAgent(
            ownerUserID: ownerUserID,
            agentID: projectManagerAgentID
        ), manager.status == .active else {
            throw AgentGroupChatError.notMember
        }
        let timestamp = Self.now()
        let room = ProjectAgentRoom(
            id: UUID().uuidString.lowercased(),
            ownerUserID: ownerUserID,
            projectID: projectID,
            draft: draft,
            defaultAgentID: projectManagerAgentID,
            projectManagerAgentID: projectManagerAgentID,
            createdAtUnixMs: timestamp,
            updatedAtUnixMs: timestamp
        )
        try room.validate()
        try insertConversation(room)
        try insertDirectMember(
            ownerUserID: ownerUserID,
            roomID: room.id,
            agent: manager,
            nowUnixMs: timestamp
        )
        try enqueueTeamAssetMaintenanceNotification(
            ownerUserID: ownerUserID,
            roomID: room.id,
            projectManagerAgentID: projectManagerAgentID,
            nowUnixMs: timestamp
        )
        return room
    }

    public func openHumanAgentDirect(
        ownerUserID: String,
        agentID: String
    ) throws -> ProjectAgentRoom {
        try AgentGroupChatValidation.identifier(ownerUserID, field: "ownerUserID")
        try AgentGroupChatValidation.identifier(agentID, field: "agentID")
        let directKey = "human:\(ownerUserID)|agent:\(agentID)"
        try AgentGroupChatValidation.identifier(directKey, field: "directKey")
        if let existing = try readDirectRoom(ownerUserID: ownerUserID, directKey: directKey) {
            return existing
        }
        return try transaction {
            // Retain the transactional recheck for another Postgres connection that may have
            // created the same unique direct room after the read-only fast path.
            if let existing = try readDirectRoom(ownerUserID: ownerUserID, directKey: directKey) {
                return existing
            }
            guard let agent = try readAgent(ownerUserID: ownerUserID, agentID: agentID),
                  agent.status == .active else {
                throw AgentGroupChatError.notFound
            }
            let now = Self.now()
            let roomID = UUID().uuidString.lowercased()
            let room = ProjectAgentRoom(
                id: roomID,
                ownerUserID: ownerUserID,
                projectID: "direct:\(roomID)",
                draft: .init(name: agent.draft.name),
                defaultAgentID: agentID,
                conversationKind: .humanAgentDirect,
                directKey: directKey,
                createdAtUnixMs: now,
                updatedAtUnixMs: now
            )
            try room.validate()
            try insertConversation(room)
            try insertDirectMember(
                ownerUserID: ownerUserID,
                roomID: roomID,
                agent: agent,
                nowUnixMs: now
            )
            return room
        }
    }

    public func openAgentDirect(
        ownerUserID: String,
        initiatingAgentID: String,
        targetAgentID: String
    ) throws -> ProjectAgentRoom {
        try AgentGroupChatValidation.identifier(ownerUserID, field: "ownerUserID")
        try AgentGroupChatValidation.identifier(initiatingAgentID, field: "initiatingAgentID")
        try AgentGroupChatValidation.identifier(targetAgentID, field: "targetAgentID")
        guard initiatingAgentID != targetAgentID else {
            throw AgentGroupChatError.invalidField("targetAgentID")
        }
        let pair = [initiatingAgentID, targetAgentID].sorted()
        let directKey = "agent:\(pair[0])|agent:\(pair[1])"
        try AgentGroupChatValidation.identifier(directKey, field: "directKey")
        if let existing = try readDirectRoom(ownerUserID: ownerUserID, directKey: directKey) {
            return existing
        }
        return try transaction {
            // See `openHumanAgentDirect`: creation is still protected by a transactional recheck.
            if let existing = try readDirectRoom(ownerUserID: ownerUserID, directKey: directKey) {
                return existing
            }
            guard let first = try readAgent(ownerUserID: ownerUserID, agentID: pair[0]),
                  first.status == .active,
                  let second = try readAgent(ownerUserID: ownerUserID, agentID: pair[1]),
                  second.status == .active else {
                throw AgentGroupChatError.notFound
            }
            let now = Self.now()
            let roomID = UUID().uuidString.lowercased()
            let room = ProjectAgentRoom(
                id: roomID,
                ownerUserID: ownerUserID,
                projectID: "direct:\(roomID)",
                draft: .init(name: "\(first.draft.name) · \(second.draft.name)"),
                conversationKind: .agentAgentDirect,
                directKey: directKey,
                createdAtUnixMs: now,
                updatedAtUnixMs: now
            )
            try room.validate()
            try insertConversation(room)
            try insertDirectMember(
                ownerUserID: ownerUserID,
                roomID: roomID,
                agent: first,
                nowUnixMs: now
            )
            try insertDirectMember(
                ownerUserID: ownerUserID,
                roomID: roomID,
                agent: second,
                nowUnixMs: now
            )
            return room
        }
    }

    public func room(ownerUserID: String, roomID: String) throws -> ProjectAgentRoom? {
        try AgentGroupChatValidation.identifier(ownerUserID, field: "ownerUserID")
        try AgentGroupChatValidation.identifier(roomID, field: "roomID")
        return try readRoom(ownerUserID: ownerUserID, roomID: roomID)
    }

    public func activeRoom(ownerUserID: String, projectID: String) throws -> ProjectAgentRoom? {
        try AgentGroupChatValidation.identifier(ownerUserID, field: "ownerUserID")
        try AgentGroupChatValidation.identifier(projectID, field: "projectID")
        return try readActiveRoom(ownerUserID: ownerUserID, projectID: projectID)
    }

    public func listRooms(
        ownerUserID: String,
        includeArchived: Bool = false
    ) throws -> [ProjectAgentRoom] {
        try AgentGroupChatValidation.identifier(ownerUserID, field: "ownerUserID")
        return try AgentConversationRepository.listProjectRooms(
            database,
            ownerUserID: ownerUserID,
            includeArchived: includeArchived,
            preparedStatement: recordPreparedStatement
        )
    }

    public func groupChatMembers(ownerUserID: String, roomID: String) throws -> (ProjectAgentRoom?, [ProjectAgentRoomMember]) {
        guard let room = try room(ownerUserID: ownerUserID, roomID: roomID),
              room.isGroupChat, room.status == .active else { return (nil, []) }
        let members = try AgentConversationRepository.listMembers(
            database, ownerUserID: ownerUserID, roomID: roomID, preparedStatement: recordPreparedStatement
        )
        return (room, members)
    }

    /// Resolve the selected team from the owner's active rooms before reading its members.
    public func activeProjectTeams(
        ownerUserID: String,
        projectID: String
    ) throws -> (teams: [ProjectAgentRoom], room: ProjectAgentRoom?, members: [ProjectAgentRoomMember]) {
        try AgentGroupChatValidation.identifier(projectID, field: "projectID")
        let teams = try listRooms(ownerUserID: ownerUserID, includeArchived: false)
        // Match Postgres's binary project_id comparison even for canonically equivalent strings.
        guard let room = teams.first(where: { $0.projectID.utf8.elementsEqual(projectID.utf8) }) else {
            return (teams, nil, [])
        }
        let members = try AgentConversationRepository.listMembers(
            database,
            ownerUserID: ownerUserID,
            roomID: room.id,
            preparedStatement: recordPreparedStatement
        )
        return (teams, room, members)
    }

    public func archiveRoom(
        ownerUserID: String,
        roomID: String,
        nowUnixMs: Int64
    ) throws -> ProjectAgentRoom {
        try AgentGroupChatValidation.identifier(ownerUserID, field: "ownerUserID")
        try AgentGroupChatValidation.identifier(roomID, field: "roomID")
        guard nowUnixMs >= 0 else { throw AgentGroupChatError.invalidField("nowUnixMs") }
        return try transaction {
            guard let room = try readRoom(ownerUserID: ownerUserID, roomID: roomID),
                  room.status == .active,
                  room.conversationKind == .projectTeam else {
                throw AgentGroupChatError.notFound
            }
            let archivedAt = max(nowUnixMs, room.updatedAtUnixMs)
            _ = try stopOutstandingDeliveriesInTransaction(
                ownerUserID: ownerUserID,
                roomID: roomID,
                reason: "用户已删除当前 Agent 团队。",
                nowUnixMs: archivedAt
            )
            try execute(
                """
                UPDATE project_agent_rooms
                SET status = 'archived', updated_at_unix_ms = ?
                WHERE owner_user_id = ? AND id = ? AND status = 'active'
                  AND conversation_kind = 'project_team'
                """,
                [.integer(archivedAt), .text(ownerUserID), .text(roomID)]
            )
            guard database.changes == 1,
                  let archived = try readRoom(
                    ownerUserID: ownerUserID,
                    roomID: roomID
                  ) else { throw AgentGroupChatError.conflict }
            return archived
        }
    }

    public func listDirectConversations(
        ownerUserID: String,
        includeArchived: Bool = false
    ) throws -> [ProjectAgentRoom] {
        try AgentGroupChatValidation.identifier(ownerUserID, field: "ownerUserID")
        return try AgentConversationRepository.listDirectRooms(
            database,
            ownerUserID: ownerUserID,
            includeArchived: includeArchived,
            preparedStatement: recordPreparedStatement
        )
    }

    public func addMember(
        ownerUserID: String,
        roomID: String,
        agentID: String,
        draft: ProjectAgentRoomMemberDraft
    ) throws -> ProjectAgentRoomMember {
        try validateOwnerRoomAgent(ownerUserID: ownerUserID, roomID: roomID, agentID: agentID)
        try draft.validate()
        return try transaction {
            guard try readRoom(ownerUserID: ownerUserID, roomID: roomID)?.status == .active,
                  try readAgent(ownerUserID: ownerUserID, agentID: agentID)?.status == .active else {
                throw AgentGroupChatError.notFound
            }
            if let existing = try readMember(
                ownerUserID: ownerUserID,
                roomID: roomID,
                agentID: agentID
            ) {
                guard existing.status == .removed else { throw AgentGroupChatError.conflict }
                let joinedAtUnixMs = Self.now()
                try execute(
                    """
                    UPDATE project_agent_room_members
                    SET role = ?, responsibility = ?, plugin_allowlist_json = ?,
                        status = 'active', joined_at_unix_ms = ?
                    WHERE owner_user_id = ? AND room_id = ? AND agent_id = ? AND status = 'removed'
                    """,
                    [
                        .text(draft.role), .text(draft.responsibility),
                        .text(try encodeStrings(draft.pluginAllowlist)), .integer(joinedAtUnixMs),
                        .text(ownerUserID), .text(roomID), .text(agentID),
                    ]
                )
                guard database.changes == 1,
                      let restored = try readMember(
                        ownerUserID: ownerUserID,
                        roomID: roomID,
                        agentID: agentID
                      ) else { throw AgentGroupChatError.conflict }
                return restored
            }
            let member = ProjectAgentRoomMember(
                ownerUserID: ownerUserID,
                roomID: roomID,
                agentID: agentID,
                draft: draft,
                joinedAtUnixMs: Self.now()
            )
            try member.validate()
            try execute(
                """
                INSERT INTO project_agent_room_members (
                    owner_user_id, room_id, agent_id, role, responsibility,
                    plugin_allowlist_json, status, joined_at_unix_ms
                ) VALUES (?, ?, ?, ?, ?, ?, 'active', ?)
                """,
                [
                    .text(ownerUserID), .text(roomID), .text(agentID), .text(draft.role),
                    .text(draft.responsibility), .text(try encodeStrings(draft.pluginAllowlist)),
                    .integer(member.joinedAtUnixMs),
                ]
            )
            return member
        }
    }

    public func listMembers(
        ownerUserID: String,
        roomID: String
    ) throws -> [ProjectAgentRoomMember] {
        try AgentGroupChatValidation.identifier(ownerUserID, field: "ownerUserID")
        try AgentGroupChatValidation.identifier(roomID, field: "roomID")
        guard try readRoom(ownerUserID: ownerUserID, roomID: roomID) != nil else {
            throw AgentGroupChatError.notFound
        }
        return try AgentConversationRepository.listMembers(
            database,
            ownerUserID: ownerUserID,
            roomID: roomID,
            preparedStatement: recordPreparedStatement
        )
    }

    /// Loads every active membership for an account in one statement. Callers that already own
    /// an active room snapshot can group this result locally instead of issuing two statements
    /// (`room` validation plus members) for every room.
    public func listActiveMembers(
        ownerUserID: String
    ) throws -> [ProjectAgentRoomMember] {
        try AgentGroupChatValidation.identifier(ownerUserID, field: "ownerUserID")
        return try AgentConversationRepository.listActiveMembers(
            database,
            ownerUserID: ownerUserID,
            preparedStatement: recordPreparedStatement
        )
    }

    public func setDefaultAgent(
        ownerUserID: String,
        roomID: String,
        agentID: String
    ) throws -> ProjectAgentRoom {
        try validateOwnerRoomAgent(ownerUserID: ownerUserID, roomID: roomID, agentID: agentID)
        return try transaction {
            guard let room = try readRoom(ownerUserID: ownerUserID, roomID: roomID),
                  room.status == .active, !room.isGroupChat else {
                throw AgentGroupChatError.notFound
            }
            guard try readMember(ownerUserID: ownerUserID, roomID: roomID, agentID: agentID)?.status == .active else {
                throw AgentGroupChatError.notMember
            }
            let now = max(Self.now(), room.updatedAtUnixMs)
            try execute(
                """
                UPDATE project_agent_rooms SET default_agent_id = ?, updated_at_unix_ms = ?
                WHERE owner_user_id = ? AND id = ? AND status = 'active'
                """,
                [.text(agentID), .integer(now), .text(ownerUserID), .text(roomID)]
            )
            guard database.changes == 1,
                  let updated = try readRoom(ownerUserID: ownerUserID, roomID: roomID) else {
                throw AgentGroupChatError.conflict
            }
            try enqueueTeamAssetMaintenanceNotification(
                ownerUserID: ownerUserID,
                roomID: roomID,
                projectManagerAgentID: agentID,
                nowUnixMs: now
            )
            return updated
        }
    }

    public func setProjectManager(
        ownerUserID: String,
        roomID: String,
        agentID: String
    ) throws -> ProjectAgentRoom {
        try validateOwnerRoomAgent(ownerUserID: ownerUserID, roomID: roomID, agentID: agentID)
        return try transaction {
            guard let room = try readRoom(ownerUserID: ownerUserID, roomID: roomID),
                  room.status == .active, room.conversationKind == .projectTeam, !room.isGroupChat else {
                throw AgentGroupChatError.notFound
            }
            guard try readMember(
                ownerUserID: ownerUserID,
                roomID: roomID,
                agentID: agentID
            )?.status == .active else { throw AgentGroupChatError.notMember }
            guard try readAgent(
                ownerUserID: ownerUserID,
                agentID: agentID
            )?.status == .active else {
                throw AgentGroupChatError.notMember
            }
            let now = max(Self.now(), room.updatedAtUnixMs)
            try execute(
                """
                UPDATE project_agent_rooms
                SET project_manager_agent_id = ?, updated_at_unix_ms = ?
                WHERE owner_user_id = ? AND id = ? AND status = 'active'
                """,
                [.text(agentID), .integer(now), .text(ownerUserID), .text(roomID)]
            )
            guard database.changes == 1,
                  let updated = try readRoom(ownerUserID: ownerUserID, roomID: roomID) else {
                throw AgentGroupChatError.conflict
            }
            return updated
        }
    }

}
