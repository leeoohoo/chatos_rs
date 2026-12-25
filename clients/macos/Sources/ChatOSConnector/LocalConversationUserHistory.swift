import Foundation

/// Read original messages and subsequent user guidance directly from local turns. Context contains the turn
/// index only. Never use recalled text, assistant output or task callbacks as authority.
struct LocalConversationUserHistory: Sendable {
    struct Entry: Sendable {
        let message: LocalAgentConversationMessageRecord
        let attachments: [LocalAgentConversationAttachmentRecord]

        var text: String? {
            switch message.content {
            case .string(let text): return text
            case .object(let fields):
                guard case .string(let text)? = fields["text"] else { return nil }
                return text
            default: return nil
            }
        }
    }

    private let client: NativeLocalAgentConversationClient
    private let conversation: LocalAgentConversationRecord
    private var remaining: ArraySlice<LocalAgentConversationTurnRecord>
    private var buffer: [Entry] = []

    init(client: NativeLocalAgentConversationClient, detail: LocalAgentConversationDetail,
         turnID: String, runID: String) throws {
        guard let current = detail.turns.first(where: { $0.turnID == turnID }),
              current.runID == runID, current.conversationID == detail.conversation.conversationID else {
            throw NativeLocalAgentHostError.invalidResponse
        }
        self.client = client
        conversation = detail.conversation
        remaining = detail.turns[...]
    }

    mutating func next() async throws -> Entry? {
        try Task.checkCancellation()
        if let entry = buffer.popLast() { return entry }
        guard !remaining.isEmpty else { return nil }
        // Context is ordered by creation time. Resolve ties with the actual message ordinal.
        var start = max(remaining.startIndex, remaining.endIndex - 16)
        // An older turn may have been resumed after another turn started.
        // Include overlapping turns so later guidance cannot be skipped.
        for index in remaining[..<start].indices.reversed()
            where remaining[index].updatedAtUnixMs >= remaining[start].createdAtUnixMs {
            start = index
        }
        let turns = remaining[start...]
        remaining = remaining[..<start]
        let page = try await client.history(
            ownerUserID: conversation.ownerUserID, conversationID: conversation.conversationID,
            localTurnIDs: turns.map(\.turnID)
        )
        guard page.conversation.resource == conversation.resource,
              page.conversation.version == conversation.version else {
            throw NativeLocalAgentHostError.invalidResponse
        }
        for turn in turns {
            let users = page.messages.filter { $0.turnID == turn.turnID && $0.role == "user" }
            guard turn.conversationID == conversation.conversationID,
                  users.contains(where: { $0.messageID == turn.userMessageID }),
                  page.turns.contains(where: {
                      $0.turnID == turn.turnID && $0.userMessageID == turn.userMessageID && $0.runID == turn.runID
                  }) else { throw NativeLocalAgentHostError.invalidResponse }
            for message in users {
                buffer.append(Entry(message: message, attachments: page.attachments.filter {
                    $0.turnID == turn.turnID && $0.messageID == message.messageID
                }))
            }
        }
        buffer.sort { $0.message.ordinal < $1.message.ordinal }
        return buffer.popLast()
    }
}
