import ChatOSAgentRuntime
import ChatOSCore
import CryptoKit
import Foundation

struct LocalAgentHistoryEntry: Sendable {
    let message: ProjectAgentMessage
    let conversationName: String
    let projectAssigned: Bool
    let projectNames: [String]
}

private struct AgentHistoryProject: Decodable {
    let id: String
    let name: String?
}

struct ProjectAgentConversationListSnapshot: Sendable, Equatable {
    let activeMemberCountByRoomID: [String: Int]
    let latestMessageByRoomID: [String: ProjectAgentMessage]
}

extension PostgresAgentGroupChatStore {
    /// Loads the two relation-backed values used by every row in the companion conversation
    /// list with a constant number of Postgres statements. The former per-room implementation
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
            (Self.string(statement, 0), Int(statement.integer(1)))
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
                WHERE msg.owner_user_id = ? AND room.status = 'active' AND msg.voice_call_id IS NULL
                  AND \(AgentMessageRepository.conversationPredicate("msg."))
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

    /// Conversation membership and project provenance govern all Agent history reads,
    /// including wakeup context, explicit history queries and historical attachment access.
    func agentHistory(
        context: LocalAgentChatRunContext,
        roomID: String?,
        before: AgentMessageRepository.Cursor? = nil,
        query search: String? = nil,
        includeUnassigned: Bool = false,
        onlyMessageID: String? = nil,
        onlyOwnRepliesTo: String? = nil,
        excludingTaskReceipts: Bool = false,
        onlyUser: Bool = false, onlyTaskReceipts: Bool = false,
        limit: Int
    ) throws -> [LocalAgentHistoryEntry] {
        if context.isGroupChat, roomID != context.roomID { throw AgentGroupChatError.permissionDenied }
        // Only an explicitly addressed team may contribute its own project to an unlinked
        // chat. An untargeted search and all direct-message provenance remain unchanged.
        let projects: String?
        if context.selectedProjects?.isEmpty == true, let roomID,
           let team = try readRoom(ownerUserID: context.ownerUserID, roomID: roomID),
           team.conversationKind == .projectTeam, !team.isGroupChat {
            projects = try encodeStrings([team.projectID])
        } else {
            projects = try context.selectedProjects.map { try encodeStrings($0.map(\.id)) }
        }
        let selectedNames = Dictionary(uniqueKeysWithValues: (context.selectedProjects ?? []).map { ($0.id, $0.name) })
        let rows: [(ProjectAgentMessage, String, [AgentHistoryProject])] = try query(
            """
            WITH history AS NOT MATERIALIZED (
                SELECT msg.*, room.name AS conversation_name,
                       COALESCE(
                           msg.project_selection_json,
                           origin.project_selection_json,
                           root_origin.project_selection_json,
                           CASE WHEN room.conversation_kind = 'project_team'
                                THEN json_build_array(json_build_object('id', COALESCE(legacy.project_id,room.project_id)))::text END
                       ) AS project_provenance
                FROM project_agent_room_members member
                JOIN project_agent_rooms room
                  ON room.owner_user_id = member.owner_user_id AND room.id = member.room_id
                JOIN project_agent_messages msg
                  ON msg.owner_user_id = room.owner_user_id AND msg.room_id = room.id
                LEFT JOIN local_legacy_group_bindings legacy
                  ON legacy.owner_user_id=room.owner_user_id AND legacy.room_id=room.id
                LEFT JOIN local_agent_group_chat_runs run
                  ON run.owner_user_id = msg.owner_user_id AND run.id = msg.source_run_id
                 AND run.agent_id = msg.sender_id AND run.delivery_id = msg.causation_id
                LEFT JOIN project_agent_deliveries delivery
                  ON delivery.owner_user_id = run.owner_user_id AND delivery.id = run.delivery_id
                LEFT JOIN project_agent_messages origin
                  ON origin.owner_user_id = delivery.owner_user_id AND origin.id = delivery.message_id
                 AND origin.sender_kind = 'human'
                LEFT JOIN project_agent_messages root
                  ON root.owner_user_id = msg.owner_user_id AND root.id = msg.root_message_id
                 AND root.room_id = msg.room_id AND root.id <> msg.id
                LEFT JOIN local_agent_group_chat_runs root_run
                  ON root_run.owner_user_id = root.owner_user_id AND root_run.id = root.source_run_id
                 AND root_run.agent_id = root.sender_id AND root_run.delivery_id = root.causation_id
                LEFT JOIN project_agent_deliveries root_delivery
                  ON root_delivery.owner_user_id = root_run.owner_user_id AND root_delivery.id = root_run.delivery_id
                LEFT JOIN project_agent_messages root_origin
                  ON root_origin.owner_user_id = root_delivery.owner_user_id AND root_origin.id = root_delivery.message_id
                 AND root_origin.sender_kind = 'human'
                WHERE member.owner_user_id = ?1 AND member.agent_id = ?2 AND member.status = 'active'
                  AND room.status = 'active' AND (?3::text IS NULL OR room.id = ?3)
                  \(context.isGroupChat ? "" : "AND room.project_id <> 'group:'||room.id")
                  AND (room.conversation_kind <> 'project_team' OR room.project_id='group:'||room.id OR ?8::text IS NULL
                       OR room.project_id IN (SELECT value FROM json_array_elements_text(?8::json)))
                  AND (?4::bigint IS NULL OR (msg.created_at_unix_ms, msg.id) < (?4, ?5))
                  AND msg.voice_call_id IS NULL
                  AND (?6::text IS NULL OR strpos(lower(msg.content), lower(?6)) > 0)
                  AND (?7::text IS NULL OR msg.id = ?7)
                  AND (?11::text IS NULL OR (msg.sender_kind = 'agent' AND msg.sender_id = ?2
                       AND msg.reply_to_message_id = ?11))
                  \(onlyUser ? "AND msg.sender_kind = 'human' AND msg.sender_id = ?1" : "")
                  \(onlyTaskReceipts ? "AND msg.sender_kind = 'agent' AND msg.causation_id LIKE 'agent-direct-graph-%'" : "")
                  \(excludingTaskReceipts ? "AND NOT (msg.sender_kind = 'agent' AND COALESCE(msg.causation_id, '') LIKE 'agent-direct-graph-%')" : "")
                  AND NOT (msg.sender_kind = 'system' AND COALESCE(msg.causation_id, '') IN ('heartbeat', 'todo', 'todo_status'))
            )
            SELECT owner_user_id, id, room_id, sender_kind, sender_id, content, reply_to_message_id,
                   source_run_id, causation_id, root_message_id, hop_count, created_at_unix_ms,
                   project_selection_json, conversation_name, project_provenance
            FROM history
            WHERE ?8::text IS NULL OR (
                CASE WHEN json_array_length(?8::json) > 0
                     THEN json_array_length(project_provenance::json) > 0
                     ELSE project_provenance IS NOT NULL OR ?9 = 1 END
                AND NOT EXISTS (
                    SELECT 1 FROM json_array_elements(project_provenance::json) AS project
                    WHERE project.value->>'id' NOT IN (SELECT value FROM json_array_elements_text(?8::json))
                )
            )
            ORDER BY created_at_unix_ms DESC, id DESC
            LIMIT ?10
            """,
            [
                .text(context.ownerUserID), .text(context.agentID), .optionalText(roomID),
                before.map { .integer($0.createdAtUnixMs) } ?? .null, .optionalText(before?.messageID),
                .optionalText(search), .optionalText(onlyMessageID), .optionalText(projects),
                .integer(includeUnassigned ? 1 : 0), .integer(Int64(limit)),
                .optionalText(onlyOwnRepliesTo),
            ]
        ) { statement in
            let recordProjects = try Self.optionalString(statement, 14).map {
                try JSONDecoder().decode([AgentHistoryProject].self, from: Data($0.utf8))
            } ?? []
            return (try readMessageBase(statement), Self.string(statement, 13), recordProjects)
        }
        let messages = try hydrateMessageRelations(rows.map { $0.0 }, ownerUserID: context.ownerUserID)
        return zip(messages, rows).map { message, row in
            .init(
                message: message, conversationName: row.1, projectAssigned: !row.2.isEmpty,
                projectNames: row.2.compactMap { selectedNames[$0.id] ?? $0.name }
            )
        }
    }

    func canReadAgentHistory(context: LocalAgentChatRunContext, roomID: String) throws -> Bool {
        guard let room = try readRoom(ownerUserID: context.ownerUserID, roomID: roomID), room.status == .active,
              try readMember(ownerUserID: context.ownerUserID, roomID: roomID, agentID: context.agentID)?.status == .active
        else { return false }
        if context.isGroupChat { return room.isGroupChat && roomID == context.roomID }
        guard !room.isGroupChat else { return false }
        return room.conversationKind != .projectTeam
            || context.selectedProjects?.isEmpty == true
            || (context.selectedProjects?.contains { $0.id == room.projectID } ?? true)
    }

    func agentHistoryConversations(context: LocalAgentChatRunContext) throws -> [(id: String, name: String)] {
        if context.isGroupChat {
            guard try canReadAgentHistory(context: context, roomID: context.roomID),
                  let room = try readRoom(ownerUserID: context.ownerUserID, roomID: context.roomID) else { return [] }
            return [(room.id, room.draft.name)]
        }
        let projects = try context.selectedProjects.flatMap { selected in
            selected.isEmpty ? nil : try encodeStrings(selected.map(\.id))
        }
        return try query(
            """
            SELECT room.id, room.name
            FROM project_agent_room_members member
            JOIN project_agent_rooms room ON room.owner_user_id = member.owner_user_id AND room.id = member.room_id
            WHERE member.owner_user_id = ? AND member.agent_id = ?
              AND member.status = 'active' AND room.status = 'active'
              AND room.project_id <> 'group:'||room.id
              AND (room.conversation_kind <> 'project_team' OR ?::text IS NULL
                   OR room.project_id IN (SELECT value FROM json_array_elements_text(?::json)))
            ORDER BY room.updated_at_unix_ms DESC, room.id DESC
            LIMIT 100
            """,
            [.text(context.ownerUserID), .text(context.agentID), .optionalText(projects), .optionalText(projects)]
        ) { (Self.string($0, 0), Self.string($0, 1)) }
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
        try pageMessages(ownerUserID: ownerUserID, roomID: roomID, afterMessageID: afterMessageID,
                         limit: limit, excludingTaskReceipts: false)
    }

    public func pageMessages(
        ownerUserID: String,
        roomID: String,
        afterMessageID: String?,
        limit: Int,
        excludingTaskReceipts: Bool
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
            excludingTaskReceipts: excludingTaskReceipts,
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

    /// A crash after COMMIT but before the composer was cleared must not offer a duplicate send.
    public func hasPostedDraft(ownerUserID: String, roomID: String, causationID: String) throws -> Bool {
        try scalarInt64("""
            SELECT 1 FROM project_agent_messages
            WHERE owner_user_id = ? AND room_id = ? AND sender_kind = 'human' AND causation_id = ?
            LIMIT 1
            """, [.text(ownerUserID), .text(roomID), .text(causationID)]) == 1
    }

    /// Walk back to the previous high-water mark. The caller owns a separate cursor
    /// for scrolling into history, which can advance while this read is in flight.
    public func recentTimelinePage(
        ownerUserID: String, roomID: String, through latest: ProjectAgentMessage?,
        limit: Int, excludingTaskReceipts: Bool, maximumMessages: Int = 500
    ) async throws -> ProjectAgentMessagePage {
        guard maximumMessages > 0, (1...500).contains(limit) else {
            throw AgentGroupChatError.invalidField("limit")
        }
        var remaining = maximumMessages
        var cursor: String?
        var pages: [[ProjectAgentMessage]] = []
        while true {
            try Task.checkCancellation()
            let page = try pageRecentMessages(
                ownerUserID: ownerUserID, roomID: roomID, beforeMessageID: cursor,
                limit: min(limit, remaining), excludingTaskReceipts: excludingTaskReceipts
            )
            pages.append(page.messages)
            remaining -= page.messages.count
            guard remaining > 0, let latest, page.hasMore, let first = page.messages.first,
                  (first.createdAtUnixMs, first.id) > (latest.createdAtUnixMs, latest.id),
                  let next = page.nextCursorMessageID, next != cursor else {
                if pages.count == 1 { return page }
                return .init(messages: pages.reversed().flatMap { $0 },
                             nextCursorMessageID: page.nextCursorMessageID, hasMore: page.hasMore)
            }
            cursor = next
            await Task.yield()
        }
    }

    public func pageRecentMessages(
        ownerUserID: String,
        roomID: String,
        beforeMessageID: String? = nil,
        limit: Int = 100
    ) throws -> ProjectAgentMessagePage {
        try pageRecentMessages(ownerUserID: ownerUserID, roomID: roomID, beforeMessageID: beforeMessageID,
                               limit: limit, excludingTaskReceipts: false)
    }

    public func pageRecentMessages(
        ownerUserID: String,
        roomID: String,
        beforeMessageID: String? = nil,
        limit: Int = 100,
        excludingTaskReceipts: Bool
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
            excludingTaskReceipts: excludingTaskReceipts,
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
