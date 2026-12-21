import Foundation

enum VoiceTurnPolicy {
    // Onset detection itself needs ~160ms of speech after a pause.
    static let continuationDelay = Duration.milliseconds(680)

    static func isBackchannel(_ text: String) -> Bool {
        ["", "嗯", "嗯嗯", "呃", "啊", "哦", "唔", "噢", "哎"].contains(VoicePolicy.compact(text))
    }

    static func stopPlayback(_ text: String) -> Bool {
        ["别说了", "停止朗读", "不要念了", "别念了", "先别说了", "停一下"].contains(VoicePolicy.compact(text))
    }

    // VAD has already waited for silence. Only hold incomplete phrases.
    static func needsContinuation(_ text: String) -> Bool {
        let line = VoicePolicy.compact(text)
        return ["然后", "但是", "所以", "因为", "不过", "还有", "比如", "就是说", "我想", "我想问", "我想问一下",
                "我想知道", "帮我", "帮我查", "帮我查一下", "看一下", "我打算", "我准备", "换成", "改成",
                "不对", "我的意思是", "我是说", "不是", "那个", "如果", "要不", "等一下我"].contains(where: line.hasSuffix)
            || ["我原来", "我本来", "我原本", "本来打算"].contains(where: line.hasPrefix)
                && !["后来", "但是", "现在", "结果"].contains(where: line.contains)
    }

    static func join(_ head: String, _ tail: String) -> String {
        let next = tail.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !head.isEmpty, !next.isEmpty else { return head + next }
        let separator = head.last?.isASCII == true && next.first?.isASCII == true ? " " : ""
        return head + separator + next
    }
}
