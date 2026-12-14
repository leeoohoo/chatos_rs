import ChatOSAgentRuntime
import ChatOSCore
import CryptoKit
import Foundation
import SQLite3

struct LocalAgentDirectHistoryMessage: Codable {
    let sender: String
    let content: String
    let createdAtUnixMs: Int64
    let conversation: String?

    enum CodingKeys: String, CodingKey {
        case sender, content, conversation
        case createdAtUnixMs = "created_at_unix_ms"
    }
}

struct ProjectAgentConversationListSnapshot: Sendable, Equatable {
    let activeMemberCountByRoomID: [String: Int]
    let latestMessageByRoomID: [String: ProjectAgentMessage]
}

extension SQLiteAgentGroupChatStore {
    /// Loads the two relation-backed values used by every row in the companion conversation
    /// list with a constant number of SQLite statements. The former per-room implementation
    /// performed a room lookup, member query, room lookup, message query and two relation queries
    /// for every row, which made list refresh cost grow linearly by six statements per room.
    func activeConversationListSnapshot(
        ownerUserID: String
    ) throws -> ProjectAgentConversationListSnapshot {
        try AgentGroupChatValidation.identifier(ownerUserID, field: "ownerUserID")
        let memberCounts = try query(
            """
            SELECT member.room_id, COUNT(*)
            FROM project_agent_room_members member
            JOIN project_agent_rooms room
              ON room.owner_user_id = member.owner_user_id AND room.id = member.room_id
            WHERE member.owner_user_id = ? AND member.status = 'active'
              AND room.status = 'active'
            GROUP BY member.room_id
            """,
            [.text(ownerUserID)]
        ) { statement in
            (Self.string(statement, 0), Int(sqlite3_column_int64(statement, 1)))
        }
        let latestMessageRows = try query(
            """
            WITH ranked_messages AS (
                SELECT msg.owner_user_id, msg.id, msg.room_id,
                       ROW_NUMBER() OVER (
                           PARTITION BY msg.room_id
                           ORDER BY msg.created_at_unix_ms DESC, msg.id DESC
                       ) AS row_number
                FROM project_agent_messages msg
                JOIN project_agent_rooms room
                  ON room.owner_user_id = msg.owner_user_id AND room.id = msg.room_id
                WHERE msg.owner_user_id = ? AND room.status = 'active'
                  AND NOT (
                    msg.sender_kind = 'system'
                    AND msg.causation_id IN ('heartbeat', 'todo', 'todo_status')
                  )
            )
            SELECT msg.owner_user_id, msg.id, msg.room_id, msg.sender_kind,
                   msg.sender_id, msg.content, msg.reply_to_message_id,
                   msg.source_run_id, msg.causation_id, msg.root_message_id,
                   msg.hop_count, msg.created_at_unix_ms
            FROM ranked_messages ranked
            JOIN project_agent_messages msg
              ON msg.owner_user_id = ranked.owner_user_id AND msg.id = ranked.id
            WHERE ranked.row_number = 1
            ORDER BY msg.room_id
            """,
            [.text(ownerUserID)],
            row: readMessageBase
        )
        let latestMessages = try hydrateMessageRelations(
            latestMessageRows,
            ownerUserID: ownerUserID
        )
        return .init(
            activeMemberCountByRoomID: Dictionary(
                uniqueKeysWithValues: memberCounts
            ),
            latestMessageByRoomID: Dictionary(
                uniqueKeysWithValues: latestMessages.map { ($0.roomID, $0) }
            )
        )
    }

    /// The send receipt already links every Agent message to the Run and the exact message
    /// that triggered it. Use that provenance for existing and new handoffs without copying
    /// the sender's project permissions to the recipient.
    func recentDirectContext(
        context: LocalAgentChatRunContext,
        trigger: ProjectAgentMessage
    ) throws -> [LocalAgentDirectHistoryMessage] {
        guard let projects = context.selectedProjects else { return [] }
        let selectedProjectIDs = try encodeStrings(projects.map(\.id))
        return try query(
            """
            WITH requested(project_id) AS (
                SELECT value FROM json_each(?1)
            ), personal AS (
                SELECT msg.id, msg.created_at_unix_ms, msg.content, msg.sender_kind, msg.sender_id, NULL AS conversation
                FROM project_agent_messages msg
                WHERE msg.owner_user_id = ?2 AND msg.room_id = ?3
                  AND (msg.created_at_unix_ms, msg.id) < (?4, ?5)
                  AND msg.sender_kind IN ('human', 'agent')
                  AND msg.project_selection_json IS NOT NULL
                  AND NOT EXISTS (
                      SELECT 1 FROM json_each(msg.project_selection_json) project
                      WHERE json_extract(project.value, '$.id') NOT IN (SELECT project_id FROM requested)
                  )
                ORDER BY msg.created_at_unix_ms DESC, msg.id DESC
                LIMIT 6
            ), handoffs AS (
                SELECT msg.id, msg.created_at_unix_ms, msg.content, msg.sender_kind, msg.sender_id,
                       room.name AS conversation
                FROM project_agent_room_members member
                JOIN project_agent_rooms room
                  ON room.owner_user_id = member.owner_user_id AND room.id = member.room_id
                JOIN project_agent_messages msg
                  ON msg.owner_user_id = room.owner_user_id AND msg.room_id = room.id
                JOIN project_agent_deliveries sent_from
                  ON sent_from.owner_user_id = msg.owner_user_id AND sent_from.id = msg.causation_id
                 AND sent_from.target_agent_id = msg.sender_id
                JOIN local_agent_group_chat_runs sending_run
                  ON sending_run.owner_user_id = msg.owner_user_id AND sending_run.id = msg.source_run_id
                 AND sending_run.delivery_id = sent_from.id AND sending_run.agent_id = msg.sender_id
                JOIN project_agent_messages cause
                  ON cause.owner_user_id = sent_from.owner_user_id AND cause.id = sent_from.message_id
                LEFT JOIN project_agent_messages root
                  ON root.owner_user_id = msg.owner_user_id AND root.id = msg.root_message_id
                 AND root.room_id = msg.room_id AND root.sender_kind = 'agent' AND root.id <> msg.id
                LEFT JOIN project_agent_deliveries forwarded_from
                  ON forwarded_from.owner_user_id = root.owner_user_id AND forwarded_from.id = root.causation_id
                 AND forwarded_from.target_agent_id = root.sender_id
                LEFT JOIN local_agent_group_chat_runs forwarding_run
                  ON forwarding_run.owner_user_id = root.owner_user_id AND forwarding_run.id = root.source_run_id
                 AND forwarding_run.delivery_id = forwarded_from.id AND forwarding_run.agent_id = root.sender_id
                JOIN project_agent_messages origin
                  ON origin.owner_user_id = cause.owner_user_id
                 AND origin.id = CASE WHEN forwarding_run.id IS NOT NULL THEN forwarded_from.message_id ELSE cause.id END
                JOIN project_agent_rooms origin_room
                  ON origin_room.owner_user_id = origin.owner_user_id AND origin_room.id = origin.room_id
                WHERE EXISTS (SELECT 1 FROM requested)
                  AND member.owner_user_id = ?2 AND member.agent_id = ?6 AND member.status = 'active'
                  AND room.status = 'active' AND room.conversation_kind = 'agent_agent_direct'
                  AND msg.sender_kind = 'agent' AND msg.created_at_unix_ms <= ?4
                  AND origin.sender_kind = 'human' AND origin.sender_id = ?2
                  AND origin_room.conversation_kind = 'human_agent_direct'
                  AND origin_room.default_agent_id = COALESCE(forwarding_run.agent_id, sending_run.agent_id)
                  AND json_array_length(origin.project_selection_json) > 0
                  AND NOT EXISTS (
                      SELECT 1 FROM json_each(origin.project_selection_json) project
                      WHERE json_extract(project.value, '$.id') NOT IN (SELECT project_id FROM requested)
                  )
                ORDER BY (msg.sender_id <> ?6) DESC, msg.created_at_unix_ms DESC, msg.id DESC
                LIMIT 6
            ), history AS (
                SELECT * FROM personal
                UNION ALL SELECT * FROM handoffs
            )
            SELECT CASE history.sender_kind WHEN 'human' THEN 'Human' ELSE COALESCE(profile.name, 'Agent') END,
                   SUBSTR(history.content, 1, 1800), history.created_at_unix_ms, history.conversation
            FROM history
            LEFT JOIN local_agent_profiles profile ON profile.owner_user_id = ?2 AND profile.id = history.sender_id
            ORDER BY history.created_at_unix_ms, history.id
            """,
            [.text(selectedProjectIDs), .text(context.ownerUserID), .text(context.roomID),
             .integer(trigger.createdAtUnixMs), .text(trigger.id), .text(context.agentID)]
        ) { statement in
            .init(
                sender: Self.string(statement, 0),
                content: Self.string(statement, 1),
                createdAtUnixMs: sqlite3_column_int64(statement, 2),
                conversation: Self.optionalString(statement, 3)
            )
        }
    }

    public func listMessages(
        ownerUserID: String,
        roomID: String,
        afterUnixMs: Int64? = nil,
        limit: Int = 100
    ) throws -> [ProjectAgentMessage] {
        try AgentGroupChatValidation.identifier(ownerUserID, field: "ownerUserID")
        try AgentGroupChatValidation.identifier(roomID, field: "roomID")
        guard (1...500).contains(limit) else {
            throw AgentGroupChatError.invalidField("limit")
        }
        guard try readRoom(ownerUserID: ownerUserID, roomID: roomID) != nil else {
            throw AgentGroupChatError.notFound
        }
        if let afterUnixMs {
            guard afterUnixMs >= 0 else { throw AgentGroupChatError.invalidField("afterUnixMs") }
        }
        let messages = try AgentMessageRepository.list(
            database,
            ownerUserID: ownerUserID,
            roomID: roomID,
            afterUnixMs: afterUnixMs,
            limit: limit,
            preparedStatement: recordPreparedStatement,
            row: readMessageBase
        )
        return try hydrateMessageRelations(messages, ownerUserID: ownerUserID)
    }

    public func pageMessages(
        ownerUserID: String,
        roomID: String,
        afterMessageID: String? = nil,
        limit: Int = 100
    ) throws -> ProjectAgentMessagePage {
        try AgentGroupChatValidation.identifier(ownerUserID, field: "ownerUserID")
        try AgentGroupChatValidation.identifier(roomID, field: "roomID")
        guard (1...500).contains(limit) else {
            throw AgentGroupChatError.invalidField("limit")
        }
        guard try readRoom(ownerUserID: ownerUserID, roomID: roomID) != nil else {
            throw AgentGroupChatError.notFound
        }
        var messageCursor: AgentMessageRepository.Cursor?
        if let afterMessageID {
            try AgentGroupChatValidation.identifier(afterMessageID, field: "afterMessageID")
            guard let cursor = try readMessage(ownerUserID: ownerUserID, messageID: afterMessageID),
                  cursor.roomID == roomID else {
                throw AgentGroupChatError.notFound
            }
            messageCursor = .init(
                createdAtUnixMs: cursor.createdAtUnixMs,
                messageID: cursor.id
            )
        }
        let loaded = try hydrateMessageRelations(AgentMessageRepository.pageForward(
            database,
            ownerUserID: ownerUserID,
            roomID: roomID,
            after: messageCursor,
            limit: limit,
            preparedStatement: recordPreparedStatement,
            row: readMessageBase
        ), ownerUserID: ownerUserID)
        let messages = Array(loaded.prefix(limit))
        return .init(
            messages: messages,
            nextCursorMessageID: messages.last?.id,
            hasMore: loaded.count > limit
        )
    }

    public func pageRecentMessages(
        ownerUserID: String,
        roomID: String,
        beforeMessageID: String? = nil,
        limit: Int = 100
    ) throws -> ProjectAgentMessagePage {
        try AgentGroupChatValidation.identifier(ownerUserID, field: "ownerUserID")
        try AgentGroupChatValidation.identifier(roomID, field: "roomID")
        guard (1...500).contains(limit) else {
            throw AgentGroupChatError.invalidField("limit")
        }
        guard try readRoom(ownerUserID: ownerUserID, roomID: roomID) != nil else {
            throw AgentGroupChatError.notFound
        }
        var messageCursor: AgentMessageRepository.Cursor?
        if let beforeMessageID {
            try AgentGroupChatValidation.identifier(beforeMessageID, field: "beforeMessageID")
            guard let cursor = try readMessage(ownerUserID: ownerUserID, messageID: beforeMessageID),
                  cursor.roomID == roomID else {
                throw AgentGroupChatError.notFound
            }
            messageCursor = .init(
                createdAtUnixMs: cursor.createdAtUnixMs,
                messageID: cursor.id
            )
        }
        let loaded = try hydrateMessageRelations(AgentMessageRepository.pageBackward(
            database,
            ownerUserID: ownerUserID,
            roomID: roomID,
            before: messageCursor,
            limit: limit,
            preparedStatement: recordPreparedStatement,
            row: readMessageBase
        ), ownerUserID: ownerUserID)
        let newestFirst = Array(loaded.prefix(limit))
        let messages = Array(newestFirst.reversed())
        return .init(
            messages: messages,
            nextCursorMessageID: messages.first?.id,
            hasMore: loaded.count > limit
        )
    }

    public func listUnreadMessages(
        ownerUserID: String,
        roomID: String,
        agentID: String,
        limit: Int = 50
    ) throws -> ProjectAgentUnreadPage {
        try validateOwnerRoomAgent(ownerUserID: ownerUserID, roomID: roomID, agentID: agentID)
        guard (1...100).contains(limit) else {
            throw AgentGroupChatError.invalidField("limit")
        }
        guard try readRoom(ownerUserID: ownerUserID, roomID: roomID)?.status == .active,
              try readMember(
                ownerUserID: ownerUserID,
                roomID: roomID,
                agentID: agentID
              )?.status == .active else {
            throw AgentGroupChatError.notMember
        }
        let cursor = try readCursor(
            ownerUserID: ownerUserID,
            roomID: roomID,
            agentID: agentID
        )
        let messageCursor = cursor.map {
            AgentMessageRepository.Cursor(
                createdAtUnixMs: $0.messageCreatedAtUnixMs,
                messageID: $0.messageID
            )
        }
        let loaded = try hydrateMessageRelations(AgentMessageRepository.listUnread(
            database,
            ownerUserID: ownerUserID,
            roomID: roomID,
            agentID: agentID,
            after: messageCursor,
            limit: limit,
            preparedStatement: recordPreparedStatement,
            row: readMessageBase
        ), ownerUserID: ownerUserID)
        let messages = Array(loaded.prefix(limit))
        return .init(
            messages: messages,
            nextCursorMessageID: messages.last?.id,
            hasMore: loaded.count > limit,
            readThroughMessageID: cursor?.messageID
        )
    }

    public func markMessagesRead(
        ownerUserID: String,
        roomID: String,
        agentID: String,
        throughMessageID: String,
        nowUnixMs: Int64
    ) throws -> ProjectAgentReadCursor {
        try validateOwnerRoomAgent(ownerUserID: ownerUserID, roomID: roomID, agentID: agentID)
        try AgentGroupChatValidation.identifier(throughMessageID, field: "throughMessageID")
        guard nowUnixMs >= 0 else { throw AgentGroupChatError.invalidField("nowUnixMs") }
        return try transaction {
            guard try readRoom(ownerUserID: ownerUserID, roomID: roomID)?.status == .active,
                  try readMember(
                    ownerUserID: ownerUserID,
                    roomID: roomID,
                    agentID: agentID
                  )?.status == .active else {
                throw AgentGroupChatError.notMember
            }
            guard let message = try readMessage(
                ownerUserID: ownerUserID,
                messageID: throughMessageID
            ), message.roomID == roomID else {
                throw AgentGroupChatError.notFound
            }
            if let existing = try readCursor(
                ownerUserID: ownerUserID,
                roomID: roomID,
                agentID: agentID
            ), existing.messageCreatedAtUnixMs > message.createdAtUnixMs
                || (existing.messageCreatedAtUnixMs == message.createdAtUnixMs
                    && existing.messageID >= message.id) {
                return existing
            }
            let updatedAt = max(nowUnixMs, message.createdAtUnixMs)
            let cursor = ProjectAgentReadCursor(
                ownerUserID: ownerUserID,
                roomID: roomID,
                agentID: agentID,
                messageID: message.id,
                messageCreatedAtUnixMs: message.createdAtUnixMs,
                updatedAtUnixMs: updatedAt
            )
            try AgentReadCursorRepository.upsert(
                database,
                cursors: [cursor],
                preparedStatement: recordPreparedStatement
            )
            return cursor
        }
    }

    public func readAllUnreadMessagesAndMarkRead(
        ownerUserID: String,
        agentID: String,
        limit: Int = 200,
        nowUnixMs: Int64
    ) throws -> [LocalAgentUnreadConversation] {
        try AgentGroupChatValidation.identifier(ownerUserID, field: "ownerUserID")
        try AgentGroupChatValidation.identifier(agentID, field: "agentID")
        guard (1...500).contains(limit), nowUnixMs >= 0 else {
            throw AgentGroupChatError.invalidField("limit")
        }
        return try transaction {
            guard try readAgent(ownerUserID: ownerUserID, agentID: agentID)?.status == .active else {
                throw AgentGroupChatError.notFound
            }
            let messages = try hydrateMessageRelations(AgentMessageRepository.listAllUnread(
                database,
                ownerUserID: ownerUserID,
                agentID: agentID,
                limit: limit,
                preparedStatement: recordPreparedStatement,
                row: readMessageBase
            ), ownerUserID: ownerUserID)
            guard !messages.isEmpty else { return [] }

            var lastMessageByRoom: [String: ProjectAgentMessage] = [:]
            var roomOrder: [String] = []
            var grouped: [String: [ProjectAgentMessage]] = [:]
            for message in messages {
                if grouped[message.roomID] == nil { roomOrder.append(message.roomID) }
                grouped[message.roomID, default: []].append(message)
                lastMessageByRoom[message.roomID] = message
            }
            let cursors = lastMessageByRoom.map { roomID, message in
                ProjectAgentReadCursor(
                    ownerUserID: ownerUserID,
                    roomID: roomID,
                    agentID: agentID,
                    messageID: message.id,
                    messageCreatedAtUnixMs: message.createdAtUnixMs,
                    updatedAtUnixMs: max(nowUnixMs, message.createdAtUnixMs)
                )
            }
            try AgentReadCursorRepository.upsert(
                database,
                cursors: cursors,
                preparedStatement: recordPreparedStatement
            )
            let rooms = try AgentConversationRepository.rooms(
                database,
                ownerUserID: ownerUserID,
                roomIDs: roomOrder,
                preparedStatement: recordPreparedStatement
            )
            let roomsByID = Dictionary(uniqueKeysWithValues: rooms.map { ($0.id, $0) })
            return try roomOrder.map { roomID in
                guard let room = roomsByID[roomID] else {
                    throw AgentGroupChatError.storage("unread conversation is missing")
                }
                return .init(room: room, messages: grouped[roomID] ?? [])
            }
        }
    }

    public func listAllUnreadMessages(
        ownerUserID: String,
        agentID: String,
        limit: Int = 200
    ) throws -> [LocalAgentUnreadConversation] {
        try listInboxMessagesAfter(ownerUserID: ownerUserID, agentID: agentID, readThrough: [:], limit: limit)
    }

    func hasNewInboxMessages(ownerUserID: String, agentID: String, readThrough: [String: String]) throws -> Bool {
        try validateInboxReadBoundary(ownerUserID: ownerUserID, agentID: agentID, readThrough: readThrough)
        return try AgentMessageRepository.hasNewInboxMessages(
            database, ownerUserID: ownerUserID, agentID: agentID, readThrough: readThrough,
            preparedStatement: recordPreparedStatement
        )
    }

    private func validateInboxReadBoundary(ownerUserID: String, agentID: String, readThrough: [String: String]) throws {
        try AgentGroupChatValidation.identifier(ownerUserID, field: "ownerUserID")
        try AgentGroupChatValidation.identifier(agentID, field: "agentID")
        guard readThrough.count <= 500 else { throw AgentGroupChatError.invalidField("readThrough") }
        for (roomID, messageID) in readThrough {
            try AgentGroupChatValidation.identifier(roomID, field: "roomID")
            try AgentGroupChatValidation.identifier(messageID, field: "messageID")
        }
    }

    public func listInboxMessagesAfter(
        ownerUserID: String, agentID: String, readThrough: [String: String], limit: Int = 200
    ) throws -> [LocalAgentUnreadConversation] {
        try validateInboxReadBoundary(ownerUserID: ownerUserID, agentID: agentID, readThrough: readThrough)
        guard (1...500).contains(limit) else {
            throw AgentGroupChatError.invalidField("limit")
        }
        guard try readAgent(ownerUserID: ownerUserID, agentID: agentID)?.status == .active else {
            throw AgentGroupChatError.notFound
        }
        let messages = try hydrateMessageRelations(AgentMessageRepository.listAllUnread(
            database,
            ownerUserID: ownerUserID,
            agentID: agentID,
            limit: limit,
            readThrough: readThrough,
            preparedStatement: recordPreparedStatement,
            row: readMessageBase
        ), ownerUserID: ownerUserID)
        guard !messages.isEmpty else { return [] }
        let grouped = Dictionary(grouping: messages, by: \.roomID)
        var seenRooms = Set<String>()
        let roomOrder = messages.map(\.roomID).filter { seenRooms.insert($0).inserted }
        let rooms = try AgentConversationRepository.rooms(
            database,
            ownerUserID: ownerUserID,
            roomIDs: roomOrder,
            preparedStatement: recordPreparedStatement
        )
        let roomsByID = Dictionary(uniqueKeysWithValues: rooms.map { ($0.id, $0) })
        return try roomOrder.map { roomID in
            guard let room = roomsByID[roomID] else {
                throw AgentGroupChatError.storage("unread conversation is missing")
            }
            return .init(room: room, messages: grouped[roomID] ?? [])
        }
    }

}
