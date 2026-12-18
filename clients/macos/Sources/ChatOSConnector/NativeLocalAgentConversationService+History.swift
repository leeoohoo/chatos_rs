import ChatOSCore

extension NativeLocalAgentConversationService {
    struct MappedReply {
        let record: LocalAgentConversationMessageRecord
        let reply: LocalAgentConversationReplyProjection
        let replacementKey: String?
    }

    static func projectedRepliesByTurn(
        _ page: LocalAgentConversationHistoryPage
    ) -> [String: [MappedReply]]? {
        guard let visible = page.visibleReplies else { return nil }
        var sources: [String: String] = [:]
        for turn in page.turns { sources[turn.turnID] = turn.userMessageID }
        var records: [String: LocalAgentConversationMessageRecord] = [:]
        for message in page.messages where message.role == "assistant" {
            records[message.messageID] = message
        }
        var result: [String: [MappedReply]] = [:]
        for item in visible {
            guard let record = records[item.messageID],
                  let source = sources[record.turnID] else { continue }
            result[record.turnID, default: []].append(MappedReply(
                record: record,
                reply: record.projectedReply(item, sourceUserMessageID: source),
                replacementKey: item.replacementKey
            ))
        }
        return result
    }

    // Compatibility for v53 hosts predating visible_replies. New presentation
    // rules belong in the shared Rust projection.
    static func legacyReplies(
        _ messages: [LocalAgentConversationMessageRecord],
        sourceUserMessageID: String
    ) -> [MappedReply] {
        let assistants = coalescingMainRunTerminalMessages(
            coalescingTaskGraphTerminalMessages(messages.filter { $0.role == "assistant" })
        )
        return assistants.flatMap { record in
            record.replyProjections(sourceUserMessageID: sourceUserMessageID).map {
                MappedReply(record: record, reply: $0, replacementKey: record.replyReplacementKey)
            }
        }
    }

    /// Storage retains every terminal generation for audit and retry history. Main Chat only
    /// presents the newest generation for each Task Graph so a later cancellation or recovery
    /// does not repeat the previous terminal summary and its full delivery.
    static func coalescingTaskGraphTerminalMessages(
        _ messages: [LocalAgentConversationMessageRecord]
    ) -> [LocalAgentConversationMessageRecord] {
        var latestOrdinalByGraphID: [String: UInt64] = [:]
        for message in messages {
            guard let graphID = message.taskGraphTerminalGraphID else { continue }
            latestOrdinalByGraphID[graphID] = max(
                latestOrdinalByGraphID[graphID] ?? 0,
                message.ordinal
            )
        }
        return messages.filter { message in
            guard let graphID = message.taskGraphTerminalGraphID else { return true }
            return latestOrdinalByGraphID[graphID] == message.ordinal
        }
    }

    /// A resumed Main Run may persist more than one terminal generation for audit. Only its
    /// newest user-facing generation belongs in the chat timeline; Task callbacks remain
    /// independent messages and are keyed by their own durable callback identity.
    static func coalescingMainRunTerminalMessages(
        _ messages: [LocalAgentConversationMessageRecord]
    ) -> [LocalAgentConversationMessageRecord] {
        var latestOrdinalByRunID: [String: UInt64] = [:]
        for message in messages {
            guard let runID = message.mainRunTerminalRunID else { continue }
            latestOrdinalByRunID[runID] = max(latestOrdinalByRunID[runID] ?? 0, message.ordinal)
        }
        return messages.filter { message in
            guard let runID = message.mainRunTerminalRunID else { return true }
            return latestOrdinalByRunID[runID] == message.ordinal
        }
    }

    static func orderedConversationReplies(
        _ replies: [ConversationAssistantReply]
    ) -> [ConversationAssistantReply] {
        let indexed = replies.enumerated()
        let allRepliesHaveOrdinals = replies.allSatisfy { $0.message.storageOrdinal != nil }
        return indexed.sorted {
            let lhs = $0.element.message
            let rhs = $1.element.message
            if allRepliesHaveOrdinals, lhs.storageOrdinal != rhs.storageOrdinal {
                return lhs.storageOrdinal! < rhs.storageOrdinal!
            }
            if lhs.createdAt != rhs.createdAt { return lhs.createdAt < rhs.createdAt }
            if lhs.storageOrdinal != rhs.storageOrdinal {
                return (lhs.storageOrdinal ?? .max) < (rhs.storageOrdinal ?? .max)
            }
            return $0.offset < $1.offset
        }
        .map(\.element)
    }
}
