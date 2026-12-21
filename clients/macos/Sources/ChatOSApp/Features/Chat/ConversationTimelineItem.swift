import ChatOSCore
import CoreGraphics
import Foundation

enum ConversationTimelineItem: Identifiable {
    case user(turn: ConversationTurn, isFirst: Bool)
    case additionalUser(turn: ConversationTurn, message: ChatMessage)
    case reply(turn: ConversationTurn, reply: ConversationAssistantReply)
    case prompt(AskUserPrompt)

    var id: String {
        switch self {
        case let .user(turn, _):
            turn.id
        case let .additionalUser(turn, message):
            "turn-\(turn.id)-user-\(message.id)"
        case let .reply(turn, reply):
            "turn-\(turn.id)-reply-\(reply.id)"
        case let .prompt(prompt):
            "ask-user-\(prompt.id)"
        }
    }

    var spacingBefore: CGFloat {
        switch self {
        case let .user(_, isFirst):
            isFirst ? 0 : 22
        case .additionalUser, .reply, .prompt:
            14
        }
    }

    static func build(
        turns: [ConversationTurn],
        promptsByTurnID: [String: [AskUserPrompt]],
        unattachedPrompts: [AskUserPrompt],
        liveTasks: [String: [ConversationLiveCard]] = [:]
    ) -> [ConversationTimelineItem] {
        ChatOSPerformanceSignpost.measure(.conversationTimelineBuild) {
            var messages: [PositionedMessage] = []
            messages.reserveCapacity(
                turns.reduce(into: unattachedPrompts.count) {
                    $0 += 1 + $1.additionalUserMessages.count + $1.assistantReplies.count
                        + (promptsByTurnID[$1.id]?.count ?? 0)
                }
            )

            for turn in turns {
                messages.append(PositionedMessage(
                    item: .user(turn: turn, isFirst: false),
                    message: turn.userMessage,
                    // A revision-zero Turn is only a local optimistic placeholder. Its
                    // sequence is computed from primary Turns, not from the latest global
                    // message ordinal, so treating it as durable puts every newly sent
                    // message ahead of outstanding replies until the Host refresh arrives.
                    fallbackOrdinal: turn.revision > 0 && turn.sequence > 0
                        ? UInt64(turn.sequence)
                        : nil,
                    insertionIndex: messages.count
                ))
                for message in turn.additionalUserMessages {
                    messages.append(PositionedMessage(
                        item: .additionalUser(turn: turn, message: message),
                        message: message,
                        insertionIndex: messages.count
                    ))
                }
                for reply in replies(for: turn) {
                    messages.append(PositionedMessage(
                        item: .reply(turn: turn, reply: reply),
                        message: reply.message,
                        insertionIndex: messages.count
                    ))
                }
            }

            // A long-running turn can receive callbacks or follow-up user messages after a
            // newer turn has already started. Grouping the UI by turn therefore produces a
            // visibly impossible timeline (for example 16:54 before 16:38). Merge every
            // persisted message globally instead. Storage ordinals are the authoritative
            // order; timestamps are retained as the legacy fallback.
            let allMessagesHaveOrdinals = messages.allSatisfy { $0.ordinal != nil }
            messages.sort {
                if allMessagesHaveOrdinals, $0.ordinal != $1.ordinal {
                    return $0.ordinal! < $1.ordinal!
                }
                if $0.createdAt != $1.createdAt { return $0.createdAt < $1.createdAt }
                if $0.ordinal != $1.ordinal {
                    return ($0.ordinal ?? .max) < ($1.ordinal ?? .max)
                }
                return $0.insertionIndex < $1.insertionIndex
            }

            var items = messages.map(\.item)
            // Live cards are not stored messages. Do not let their lack of an
            // ordinal change how persisted messages from different turns sort.
            for turn in turns {
                guard let cards = liveTasks[turn.id] else { continue }
                let replies = replies(for: turn)
                for card in cards where !replies.contains(where: { card.matches($0.taskCallback) }) {
                    items.append(.reply(turn: turn, reply: card.reply(for: turn)))
                }
            }
            let prompts = turns.flatMap { promptsByTurnID[$0.id] ?? [] } + unattachedPrompts
            for prompt in prompts.sorted(by: promptIsOrderedBefore) {
                insert(prompt, into: &items, messages: messages)
            }

            var hasPrimaryUser = false
            return items.map { item in
                guard case let .user(turn, _) = item else { return item }
                defer { hasPrimaryUser = true }
                return .user(turn: turn, isFirst: !hasPrimaryUser)
            }
        }
    }

    private struct PositionedMessage {
        let item: ConversationTimelineItem
        let ordinal: UInt64?
        let createdAt: Date
        let insertionIndex: Int

        init(
            item: ConversationTimelineItem,
            message: ChatMessage,
            fallbackOrdinal: UInt64? = nil,
            insertionIndex: Int
        ) {
            self.item = item
            self.ordinal = message.storageOrdinal ?? fallbackOrdinal
            self.createdAt = message.createdAt
            self.insertionIndex = insertionIndex
        }
    }

    private static func promptIsOrderedBefore(_ lhs: AskUserPrompt, _ rhs: AskUserPrompt) -> Bool {
        let left = lhs.createdAt ?? lhs.updatedAt ?? .distantFuture
        let right = rhs.createdAt ?? rhs.updatedAt ?? .distantFuture
        if left != right { return left < right }
        return lhs.id < rhs.id
    }

    private static func insert(
        _ prompt: AskUserPrompt,
        into items: inout [ConversationTimelineItem],
        messages: [PositionedMessage]
    ) {
        guard let promptDate = prompt.createdAt ?? prompt.updatedAt else {
            items.append(.prompt(prompt))
            return
        }
        let messageIndex = messages.firstIndex { $0.createdAt > promptDate } ?? messages.endIndex
        var insertionIndex = 0
        var seenMessages = 0
        while insertionIndex < items.count {
            if case .prompt = items[insertionIndex] {
                insertionIndex += 1
                continue
            }
            guard seenMessages < messageIndex else { break }
            seenMessages += 1
            insertionIndex += 1
        }
        items.insert(.prompt(prompt), at: insertionIndex)
    }

    private static func replies(for turn: ConversationTurn) -> [ConversationAssistantReply] {
        if !turn.assistantReplies.isEmpty {
            return turn.assistantReplies
        }
        return turn.finalAssistantMessage.map {
            [ConversationAssistantReply(message: $0)]
        } ?? []
    }
}
