import ChatOSAgentRuntime
import ChatOSCore
import CryptoKit
import Foundation

extension LocalAgentChatToolProvider {
    static let maximumReadableAttachmentBytes = 20 * 1_024 * 1_024

    func readMessages(_ call: AgentToolCall) async throws -> AgentToolOutcome {
        let arguments = try Self.arguments(call)
        guard let store = store as? SQLiteAgentGroupChatStore else {
            return .failure("聊天历史暂时不可用。")
        }
        let conversationRef = try Self.optionalString(arguments, key: "conversation_ref")?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let scope = try Self.optionalString(arguments, key: "scope")
            ?? (conversationRef == nil ? "current" : "accessible")
        guard ["current", "accessible"].contains(scope) else { throw AgentGroupChatError.invalidField("scope") }
        let query = try Self.optionalString(arguments, key: "query")?.trimmingCharacters(in: .whitespacesAndNewlines)
        let search = query.flatMap { $0.isEmpty ? nil : $0 }
        let roomID: String?
        if let conversationRef {
            guard let id = await references.roomID(conversationReference: conversationRef),
                  scope != "current" || id == context.roomID,
                  try await store.canReadAgentHistory(context: context, roomID: id) else {
                let available = try await historyDirectory(store)
                var failure = StructuredToolFailure(error: .init(
                    code: "invalid_conversation_ref", field: "conversation_ref",
                    message: "引用无效或无权访问。请从 conversations 复制目标群的 conversation_ref，首次只传该参数。不要填占位符、群名、team_ref 或旧游标。",
                    retryable: true, nextTool: Self.workspaceSnapshotToolName
                ))
                failure.conversations = available
                return .failure(try Self.outcome(failure).content)
            }
            roomID = id
        } else {
            roomID = scope == "current" ? context.roomID : nil
        }
        let includeUnassigned = conversationRef != nil
            || (roomID != nil && context.selectedProjects?.isEmpty == true)
        func optionalCursor(_ key: String) throws -> String? {
            let value = try Self.optionalString(arguments, key: key)?.trimmingCharacters(in: .whitespacesAndNewlines)
            return value?.isEmpty == false ? value : nil
        }
        let cursor = try optionalCursor("cursor")
        let legacy = try optionalCursor("before_message_ref")
        guard cursor == nil || legacy == nil else {
            return Self.structuredFailure(
                code: "invalid_argument", field: "cursor",
                message: "cursor 与 before_message_ref 只能任选其一。首次查询请省略两者；翻页时将上一页返回的 next_cursor 原样传入 cursor。",
                retryable: true, nextTool: Self.readMessagesToolName
            )
        }
        let before: AgentMessageRepository.Cursor?
        if let cursor {
            guard let position = await references.historyCursor(reference: cursor),
                  position.roomID == roomID, position.query == search,
                  position.includeUnassigned == includeUnassigned,
                  try await store.canReadAgentHistory(context: context, roomID: roomID ?? context.roomID) else {
                return Self.invalidHistoryCursor(field: "cursor")
            }
            before = .init(createdAtUnixMs: position.createdAtUnixMs, messageID: position.messageID)
        } else if let legacy {
            guard let roomID, let authority = await references.messageAuthority(reference: legacy),
                  authority.roomID == roomID,
                  let message = try await store.message(
                    ownerUserID: context.ownerUserID, roomID: roomID, messageID: authority.messageID
                  ) else { return Self.invalidHistoryCursor(field: "before_message_ref") }
            before = .init(createdAtUnixMs: message.createdAtUnixMs, messageID: message.id)
        } else if roomID == context.roomID, conversationRef == nil, context.selectedProjects != nil,
                  let trigger = try await store.message(
                    ownerUserID: context.ownerUserID, roomID: context.roomID, messageID: context.triggerMessageID
                  ) {
            before = .init(createdAtUnixMs: trigger.createdAtUnixMs, messageID: trigger.id)
        } else {
            before = nil
        }
        let limit = Int(try Self.optionalInteger(arguments, key: "limit") ?? 50)
        guard (1...200).contains(limit) else { throw AgentGroupChatError.invalidField("limit") }
        let page = try await store.agentHistory(
            context: context, roomID: roomID, before: before, query: search,
            includeUnassigned: includeUnassigned,
            limit: limit + 1
        )
        let profiles = try await store.listAgents(ownerUserID: context.ownerUserID, includeArchived: true)
        let profilesByID = Dictionary(uniqueKeysWithValues: profiles.map { ($0.id, $0) })
        let entries = page.prefix(limit)
        var messages: [MessageResponse] = []
        for entry in entries.reversed() {
            messages.append(await messageResponse(entry.message, profiles: profilesByID, history: entry))
        }
        let hasMore = page.count > limit
        var nextCursor: String?
        var legacyCursor: String?
        if hasMore, let last = entries.last?.message {
            nextCursor = await references.historyCursorReference(.init(
                roomID: roomID, query: search, includeUnassigned: includeUnassigned,
                messageID: last.id, createdAtUnixMs: last.createdAtUnixMs
            ))
            if roomID != nil {
                legacyCursor = await references.messageReference(roomID: last.roomID, messageID: last.id)
            }
        }
        var response = MessagePageResponse(
            messages: messages, nextCursorReference: legacyCursor, hasMore: hasMore,
            readThroughReference: nil, nextCursor: nextCursor
        )
        if roomID == nil, cursor == nil, search == nil || page.isEmpty {
            response.conversations = try await historyDirectory(store)
        }
        return try Self.outcome(response)
    }

    private func historyDirectory(_ store: SQLiteAgentGroupChatStore) async throws -> [HistoryConversation] {
        var conversations: [HistoryConversation] = []
        for room in try await store.agentHistoryConversations(context: context) {
            conversations.append(.init(name: room.name, reference: await references.conversationReference(roomID: room.id)))
        }
        return conversations
    }

    private static func invalidHistoryCursor(field: String) -> AgentToolOutcome {
        structuredFailure(
            code: "invalid_message_ref", field: field,
            message: "消息游标无效、已过期或与当前查询不匹配。省略 cursor 和 before_message_ref 可重新读取第一页。",
            retryable: true, nextTool: readMessagesToolName
        )
    }

    func readAttachment(_ call: AgentToolCall) async throws -> AgentToolOutcome {
        let arguments = try Self.arguments(call)
        let messageReference = try Self.requiredString(arguments, key: "message_ref")
        let attachmentReference = try Self.requiredString(arguments, key: "attachment_ref")
        guard let messageAuthority = await references.messageAuthority(
            reference: messageReference
        ), let attachmentAuthority = await references.attachmentAuthority(
            reference: attachmentReference
        ),
        attachmentAuthority.roomID == messageAuthority.roomID,
        attachmentAuthority.messageID == messageAuthority.messageID else {
            return Self.structuredFailure(
                code: "invalid_attachment_ref",
                field: "attachment_ref",
                message: "附件引用无效、已经过期或不属于所选消息，请重新读取消息。",
                retryable: true,
                nextTool: Self.readMessagesToolName
            )
        }
        if let historyStore = store as? SQLiteAgentGroupChatStore {
            let readable = try await historyStore.agentHistory(
                context: context, roomID: messageAuthority.roomID, includeUnassigned: true,
                onlyMessageID: messageAuthority.messageID, limit: 1
            )
            guard !readable.isEmpty else { return .failure("当前 Agent 无权读取这条消息的附件。") }
        }
        let messageID = messageAuthority.messageID
        let attachmentID = attachmentAuthority.attachmentID
        let offset = max(0, Int(try Self.optionalInteger(arguments, key: "offset") ?? 0))
        let limit = min(
            12_000,
            max(1, Int(try Self.optionalInteger(arguments, key: "limit") ?? 12_000))
        )
        guard let payload = try await store.messageAttachment(
            ownerUserID: context.ownerUserID,
            roomID: messageAuthority.roomID,
            messageID: messageID,
            attachmentID: attachmentID
        ) else { throw AgentGroupChatError.notFound }
        let data = try Self.boundedAttachmentData(
            at: payload.localFileURL,
            expectedBytes: payload.attachment.size
        )
        var response: [String: NativeJSONValue] = [
            "message_ref": .string(messageReference),
            "attachment_ref": .string(attachmentReference),
            "name": .string(payload.attachment.name),
            "mime_type": .string(payload.attachment.mimeType),
            "kind": .string(payload.attachment.kind.rawValue),
            "size": .number(Double(payload.attachment.size)),
        ]
        if !data.prefix(8_000).contains(0), let text = String(data: data, encoding: .utf8) {
            let slice = Self.attachmentTextSlice(text, offset: offset, limit: limit)
            response["content"] = .string(slice.content)
            response["offset"] = .number(Double(slice.offset))
            response["next_offset"] = slice.hasMore ? .number(Double(slice.nextOffset)) : .null
            response["has_more"] = .bool(slice.hasMore)
        } else {
            response["content"] = .null
            response["multimodal_on_trigger"] = .bool(messageID == context.triggerMessageID)
            response["note"] = .string(
                messageID == context.triggerMessageID
                    ? "该二进制附件已作为当前触发消息的多模态输入提供给模型。"
                    : "该二进制附件不能作为文本读取；请让 Human 在新消息中重新附带，或使用匹配的本机 Plugin。"
            )
        }
        return try Self.outcome(response)
    }

    static func attachmentTextSlice(
        _ text: String,
        offset: Int,
        limit: Int
    ) -> (content: String, offset: Int, nextOffset: Int, hasMore: Bool) {
        let requestedOffset = max(0, offset)
        let start = text.index(
            text.startIndex,
            offsetBy: requestedOffset,
            limitedBy: text.endIndex
        ) ?? text.endIndex
        let actualOffset = start == text.endIndex
            ? text.distance(from: text.startIndex, to: text.endIndex)
            : requestedOffset
        let end = text.index(
            start,
            offsetBy: max(1, limit),
            limitedBy: text.endIndex
        ) ?? text.endIndex
        let nextOffset = actualOffset + text.distance(from: start, to: end)
        return (
            content: String(text[start..<end]),
            offset: actualOffset,
            nextOffset: nextOffset,
            hasMore: end < text.endIndex
        )
    }

    private static func boundedAttachmentData(at url: URL, expectedBytes: Int) throws -> Data {
        guard expectedBytes > 0,
              expectedBytes <= maximumReadableAttachmentBytes,
              let data = try? BoundedFileReader.read(url, maximumBytes: expectedBytes),
              data.count == expectedBytes else {
            throw AgentGroupChatError.invalidField("attachment.data")
        }
        return data
    }

}
