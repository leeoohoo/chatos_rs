import ChatOSAgentRuntime
import ChatOSCore
import CryptoKit
import Foundation

enum HistoryReadFailure {
    case conversation, conflict, pagination

    init?(_ content: String) {
        if content.hasPrefix("当前会话引用不可用。") {
            self = .conversation
            return
        }
        guard let root = try? JSONSerialization.jsonObject(with: Data(content.utf8)) as? [String: Any],
              let error = root["error"] as? [String: Any] else { return nil }
        switch (error["code"] as? String, error["field"] as? String) {
        case ("invalid_conversation_ref", _): self = .conversation
        case ("invalid_argument", "cursor"): self = .conflict
        case ("invalid_message_ref", "cursor"),
             ("invalid_message_ref", "before_message_ref"): self = .pagination
        default: return nil
        }
    }

    var reason: String {
        switch self {
        case .conversation: "无法确认会话位置或访问权限，读取聊天记录已暂停。"
        case .conflict: "读取聊天记录时指定了两个不同的翻页位置，已暂停。"
        case .pagination: "聊天记录的翻页位置已失效或与查询不匹配，已暂停。"
        }
    }

    static func reason(forRejectedTool detail: String) -> String? {
        let prefix = LocalAgentChatToolProvider.readMessagesToolName + "："
        guard detail.hasPrefix(prefix) else { return nil }
        let body = detail.dropFirst(prefix.count)
        // Events store only the first 400 characters, including a possibly truncated directory.
        if body.hasPrefix(#"{"error":{"code":"invalid_conversation_ref","#) { return Self.conversation.reason }
        return HistoryReadFailure(String(body))?.reason
    }
}

extension LocalAgentChatToolProvider {
    static let maximumReadableAttachmentBytes = 20 * 1_024 * 1_024

    func groupDefinition(_ definition: AgentToolDefinition) throws -> AgentToolDefinition {
        var tool = definition
        let excluded: [String]
        switch tool.name {
        case inboxToolForRun:
            tool.description = prompt(.groupInbox)
            return tool
        case Self.completeManagerCycleToolName:
            tool.description = prompt(.groupComplete)
            return tool
        case Self.sendMessageToolName:
            tool.description = prompt(.groupSend)
            excluded = ["target_agent_ref", "team_ref"]
        case Self.readMessagesToolName:
            tool.description = prompt(.groupHistory)
            excluded = ["scope", "conversation_ref"]
        default:
            return tool
        }
        guard var schema = try JSONSerialization.jsonObject(with: tool.modelSchema ?? tool.schema) as? [String: Any],
              var properties = schema["properties"] as? [String: Any] else { throw AgentRuntimeError.invalidResponse }
        for key in excluded { properties.removeValue(forKey: key) }
        schema["properties"] = properties
        tool.schema = try JSONSerialization.data(withJSONObject: schema, options: .sortedKeys)
        tool.modelSchema = nil
        return tool
    }

    func historyDefinition() throws -> AgentToolDefinition {
        let cursorHelp = String(decoding: try JSONEncoder().encode(prompt(.historyCursor)), as: UTF8.self)
        let schema = Data(#"{"type":"object","properties":{"source":{"type":"string","enum":["dialogue","user","receipts","all"]},"scope":{"type":"string","enum":["current","accessible"]},"conversation_ref":{"type":"string","minLength":1,"maxLength":600},"query":{"type":"string","minLength":1,"maxLength":240},"cursor":{"type":"string","minLength":1,"maxLength":1500,"description":\#(cursorHelp)},"limit":{"type":"integer","minimum":1,"maximum":200}},"additionalProperties":false}"#.utf8)
        guard var accepted = try JSONSerialization.jsonObject(with: schema) as? [String: Any],
              var properties = accepted["properties"] as? [String: Any] else {
            throw AgentRuntimeError.invalidResponse
        }
        properties["before_message_ref"] = ["type": "string", "minLength": 1, "maxLength": 600]
        accepted["properties"] = properties
        var definition = AgentToolDefinition(
            name: Self.readMessagesToolName,
            description: prompt(.historyRead),
            schema: try JSONSerialization.data(withJSONObject: accepted, options: .sortedKeys)
        )
        definition.modelSchema = schema
        return definition
    }

    func readMessages(_ call: AgentToolCall) async throws -> AgentToolOutcome {
        let arguments = try Self.arguments(call)
        guard let store = store as? PostgresAgentGroupChatStore else {
            return .failure("聊天历史暂时不可用。")
        }
        let conversationRef = try Self.optionalString(arguments, key: "conversation_ref")?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let scope = try Self.optionalString(arguments, key: "scope")
            ?? (conversationRef == nil ? "current" : "accessible")
        if context.isGroupChat, conversationRef != nil || scope != "current" { throw AgentGroupChatError.permissionDenied }
        guard ["current", "accessible"].contains(scope) else { throw AgentGroupChatError.invalidField("scope") }
        let source = try Self.optionalString(arguments, key: "source") ?? "dialogue"
        guard ["dialogue", "user", "receipts", "all"].contains(source) else {
            throw AgentGroupChatError.invalidField("source")
        }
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
            // Some models fill the unused slot with "skip". Preserve any real
            // cursor or message boundary and still validate it against this room.
            guard let value, !value.isEmpty, value.lowercased() != "skip" else { return nil }
            return value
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
                  position.includeUnassigned == includeUnassigned, (position.source ?? "dialogue") == source,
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
            excludingTaskReceipts: source == "dialogue", onlyUser: source == "user",
            onlyTaskReceipts: source == "receipts", limit: limit + 1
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
                messageID: last.id, createdAtUnixMs: last.createdAtUnixMs, source: source
            ))
            if legacy != nil {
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

    private func historyDirectory(_ store: PostgresAgentGroupChatStore) async throws -> [HistoryConversation] {
        var conversations: [HistoryConversation] = []
        for room in try await store.agentHistoryConversations(context: context) {
            conversations.append(.init(name: room.name, reference: await references.conversationReference(roomID: room.id)))
        }
        return conversations
    }

    private static func invalidHistoryCursor(field: String) -> AgentToolOutcome {
        structuredFailure(
            code: "invalid_message_ref", field: field,
            message: "翻页位置已失效或与当前查询不匹配。请保留原会话和查询，去掉分页参数从第一页重新读取。",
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
        var scopedHumanAttachment = false
        if let historyStore = store as? PostgresAgentGroupChatStore {
            let readable = try await historyStore.agentHistory(
                context: context, roomID: messageAuthority.roomID, includeUnassigned: true,
                onlyMessageID: messageAuthority.messageID, limit: 1
            )
            guard let source = readable.first?.message else { return .failure("当前 Agent 无权读取这条消息的附件。") }
            scopedHumanAttachment = context.lane == .manager && source.roomID == context.roomID
                && source.senderKind == .human && source.senderID == context.ownerUserID
                && source.selectedProjects.map { Set($0.map(\.id)) } == context.selectedProjects.map { Set($0.map(\.id)) }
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
        if scopedHumanAttachment, messageID != context.triggerMessageID, payload.attachment.kind == .image,
           ["image/png", "image/jpeg", "image/webp", "image/gif"].contains(payload.attachment.mimeType.lowercased()) {
            response["content"] = .null
            response["image_attached"] = .bool(true)
            var outcome = try Self.outcome(response)
            outcome.modelImage = .init(
                name: payload.attachment.name, mimeType: payload.attachment.mimeType,
                kind: .image, localFileURL: payload.localFileURL
            )
            return outcome
        }
        let text: String
        if let document = ChatAttachmentDocument(attachment: payload.attachment) {
            let digest = NativePluginHash.sha256(data)
            if let expected = payload.attachment.sha256, expected.lowercased() != digest {
                throw AgentGroupChatError.invalidField("attachment.data")
            }
            do {
                let result = try await references.documentText(
                    reference: attachmentReference, format: document, data: data, digest: digest,
                    plugin: scopedHumanAttachment ? documentPlugin : nil
                )
                text = result.text
                response["extracted_by"] = .string(result.reader)
                response["extraction_truncated"] = .bool(result.truncated)
                if result.truncated {
                    response["note"] = .string("已达到文档提取上限，分页只能读取已提取的部分。")
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                try Task.checkCancellation()
                let message: String
                switch error {
                case ChatAttachmentDocument.Failure.unavailable:
                    message = "当前会话没有可用的 Document 插件，未提取正文。"
                case ChatAttachmentDocument.Failure.empty:
                    message = "未提取到可读文字。扫描件或图片文档可能需要 OCR。"
                default:
                    message = "无法提取附件正文，请检查文件格式、加密状态或文件是否损坏。"
                }
                return Self.structuredFailure(
                    code: "attachment_extraction_failed", field: "attachment_ref",
                    message: message, retryable: false
                )
            }
        } else if !data.prefix(8_000).contains(0), let plain = String(data: data, encoding: .utf8) {
            text = plain
        } else {
            let triggerImage = payload.attachment.kind == .image && messageID == context.triggerMessageID
            response["content"] = .null
            response["multimodal_on_trigger"] = .bool(triggerImage)
            response["note"] = .string(
                triggerImage ? "请查看当前触发消息中的图片。"
                    : "该附件只有元数据，未提取正文。可在当前授权范围内查找能读取此格式的工具。"
            )
            return try Self.outcome(response)
        }
        let slice = Self.attachmentTextSlice(text, offset: offset, limit: limit)
        response["content"] = .string(slice.content)
        response["offset"] = .number(Double(slice.offset))
        response["next_offset"] = slice.hasMore ? .number(Double(slice.nextOffset)) : .null
        response["has_more"] = .bool(slice.hasMore)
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
