import ChatOSAgentRuntime
import Foundation

/// Keep original turns for ordinal recall and the final summary even when the
/// short context passed to the model has been compressed.
struct VoiceCallMemory {
    private(set) var turns = [AgentMessage]()
    private var lastPlayback: UUID?
    private(set) var digest = ""
    private var covered = 0

    mutating func user(_ text: String) {
        lastPlayback = nil
        turns.append(.init(role: .user, content: text))
    }

    mutating func played(_ text: String, reply: UUID) {
        if lastPlayback == reply, let last = turns.indices.last {
            turns[last].content += text
        } else {
            turns.append(.init(role: .assistant, content: text))
            lastPlayback = reply
        }
    }

    var recent: [AgentMessage] { Array(turns.dropFirst(covered).suffix(40)) }

    struct Batch {
        let start: Int
        let messages: [AgentMessage]
        let previous: String
    }

    var batch: Batch? {
        let remaining = turns.dropFirst(covered)
        guard remaining.count > 32 || remaining.reduce(0, { $0 + $1.content.count }) > 10_000 else { return nil }
        var budget = 6_000
        var end = turns.count
        while end > covered, turns.count - end < 24 {
            budget -= turns[end - 1].content.count
            if budget < 0 { break }
            end -= 1
        }
        // The last answer may still have a second segment in flight.
        let prefix = turns[covered..<min(end, turns.count - 1)]
        guard !prefix.isEmpty else { return nil }
        return Batch(start: covered, messages: Array(prefix.prefix(24)), previous: digest)
    }

    mutating func apply(_ value: String, for batch: Batch) {
        guard batch.start == covered, !value.isEmpty else { return }
        digest = value
        covered += batch.messages.count
    }

    /// Run before appending the question. "我上上句说的那个项目怎么样"
    /// remains a contextual follow-up, not a request for a verbatim quote.
    func recall(_ question: String) -> String? {
        var query = VoicePolicy.compact(question)
        if query.range(of: #"^[我你](?:上上|上一|第一)句话?呢$"#, options: .regularExpression) != nil {
            query = String(query.dropLast()) + "说了什么"
        }
        let pattern = #"^(?:你还记得|你记得|还记得|请问|重复一下|复述一下)?(我|你)(?:刚才|刚刚)?(上上句话?|上赏句话?|上上去|上上一句话?|倒数第二句|上(?:一)?句话?|上依据|前一句话?|第一句话?|最开始|一开始|刚才|刚刚)(?:说|讲|问)(?:过|了|的|的是|了些)?(?:什么|啥|哪句|什么话)(?:吗|啊|呢|呀|来着)?$"#
        guard let match = try? NSRegularExpression(pattern: pattern)
            .firstMatch(in: query, range: NSRange(query.startIndex..., in: query)),
              let speaker = Range(match.range(at: 1), in: query),
              let position = Range(match.range(at: 2), in: query) else { return nil }
        let user = query[speaker] == "我"
        let ordinal = query[position]
        let history = turns.lazy.filter { $0.role == (user ? .user : .assistant) }
        let line: AgentMessage?
        if ["第一句", "第一句话", "最开始", "一开始"].contains(String(ordinal)) {
            line = history.first
        } else {
            let second = ordinal.hasPrefix("上上") || ordinal.hasPrefix("上赏") || ordinal == "倒数第二句"
            line = history.reversed().dropFirst(second ? 1 : 0).first
        }
        guard let line else { return "这次通话里还没说到那一句。" }
        guard !VoicePolicy.sensitive(line.content) else { return "那句话里有隐私信息，我就不念出来了。" }
        return (user ? "你说的是，" : "我说的是，") + line.content
    }
}
