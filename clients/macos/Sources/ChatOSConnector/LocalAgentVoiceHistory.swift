import ChatOSAgentRuntime
import ChatOSCore
import Foundation

/// Only use the engine's projection. A chat message may remain visible after
/// its underlying memory has been corrected or forgotten.
struct LocalAgentVoiceHistory: Encodable, Sendable {
    enum Kind: String, Encodable {
        case summary = "call_summary"
        case user = "user_text"
        case agent = "agent_text"
        case memory = "memory"
    }

    let kind: Kind
    let text: String

    static func project(_ context: AgentMemoryContext) -> [Self] {
        func item(_ kind: Kind, _ raw: String, limit: Int) -> Self? {
            let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty, !VoicePrivacy.sensitive(text) else { return nil }
            let excerpt = text.count <= limit ? text
                : String(text.prefix(limit / 2)) + "…" + String(text.suffix(limit / 2 - 1))
            return .init(kind: kind, text: excerpt)
        }
        let facts = context.blocks.compactMap { item(.memory, $0.text, limit: 600) }.prefix(8)
        var calls = 0, texts = 0
        var recent = [Self]()
        for record in context.recentRecords.reversed() {
            let message = record.message
            guard [.user, .assistant].contains(message.role), message.toolCalls.isEmpty,
                  message.toolCallID == nil, message.content != DirectChatMemory.callMarker,
                  message.content != "请处理本次私聊消息。" else { continue }
            if message.role == .assistant, message.content.hasPrefix(DirectChatMemory.summaryPrefix) {
                let text = String(message.content.dropFirst(DirectChatMemory.summaryPrefix.count))
                if calls < 4, let summary = item(.summary, text, limit: 800) {
                    recent.append(summary)
                    calls += 1
                }
            } else if texts < 6, let text = item(message.role == .user ? .user : .agent, message.content, limit: 200) {
                recent.append(text)
                texts += 1
            }
            if calls == 4 && texts == 6 { break }
        }
        return Array(facts) + recent.reversed()
    }
}
