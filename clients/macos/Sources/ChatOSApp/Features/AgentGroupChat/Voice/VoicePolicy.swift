import ChatOSCore
import Foundation

struct VoiceReplyGate {
    let owner: String
    let room: String
    let agent: String
    private(set) var roots: Set<String> = []
    private var consumed: Set<String> = []

    init(owner: String, room: String, agent: String) {
        self.owner = owner
        self.room = room
        self.agent = agent
    }

    mutating func admit(_ messageID: String) { roots.insert(messageID) }

    mutating func replies(_ messages: [ProjectAgentMessage]) -> [String] {
        var result: [String] = []
        for message in messages where message.ownerUserID == owner && message.roomID == room
            && message.senderKind == .agent && message.senderID == agent {
            guard roots.contains(message.rootMessageID) || message.replyToMessageID.map(roots.contains) == true,
                  consumed.insert(message.id).inserted else { continue }
            result.append(VoicePolicy.spoken(message.content, allowExcerpt: false))
        }
        return result
    }
}

enum VoicePolicy {
    static func compact(_ text: String) -> String {
        text.lowercased().filter { !$0.isWhitespace && !"。，、？！,.!?".contains($0) }
    }

    static func needsReview(_ text: String) -> Bool {
        let lower = text.lowercased()
        let simple = compact(text)
        if simple.range(of: #"^(?:第[0-9]{1,2}个呢|(?:今天|明天|后天)?(?:早上|上午|中午|下午|晚上)?[0-9]{1,2}点(?:的)?天气(?:怎么样)?)$"#, options: .regularExpression) != nil {
            return false
        }
        return ["删", "改", "写入", "覆盖", "发布", "部署", "付款", "支付", "转账", "发送", "提交", "推送",
                "执行", "运行", "同意", "批准", "确认", "授权", "停止", "取消", "重置", "密码", "密钥",
                "安装", "清空", "清理", "上传", "分享", "不要", "别", "禁止", "不许", "关闭", "邮件", "下单", "合并",
                "delete", "remove", "send", "approve", "pay", "push", "deploy", "commit", "reset", "don't", "do not", "merge"]
            .contains { lower.contains($0) }
            || lower.range(of: #"[0-9/\\]|[一二三四五六七八九零〇]{3}"#, options: .regularExpression) != nil
    }

    /// Topic words such as 项目/之前 are insufficient. Keep a fast path
    /// for clear actions and let the model decide ambiguous cases.
    static func requiresAgent(_ text: String) -> Bool {
        let line = compact(text)
        if ["刚才", "刚刚", "之前说", "之前聊", "这次通话", "上句", "上一句"].contains(where: line.contains) {
            return false
        }
        if line.range(of: #"^(?:请你|麻烦你|请|帮我|给我|你帮我)?(?:删除|清空|付款|支付|转账|发送|批准|发布|部署|推送|提交|授权|执行|运行|安装|合并)"#,
                      options: .regularExpression) != nil {
            return true
        }
        if ["为什么", "是什么", "怎么用", "什么意思", "我喜欢", "我记得", "我以前", "我昨天"].contains(where: line.contains) {
            return false
        }
        let request = line.replacingOccurrences(of: #"^(?:请你|麻烦你|请|帮我|给我|你帮我|能不能帮我|可以帮我)?"#,
                                                 with: "", options: .regularExpression)
        return ["查一下", "查下", "搜一下", "搜索", "打开", "读取", "新建", "打包", "修复", "提醒我",
                "检查一下项目", "检查代码", "看看最近的工作"].contains(where: request.hasPrefix)
            || ["帮我查", "帮我创建", "项目到哪了", "现在几点", "今天几号", "今天星期几", "实时汇率",
                "最新消息", "最新新闻"].contains(where: line.hasPrefix)
            || line.range(of: #"(天气|气温|股价|汇率)(怎么样|如何|多少|是多少|呢|预报)?$"#, options: .regularExpression) != nil
            || text.lowercased().range(of: #"^(please )?(search|open|build|run|install|deploy|check|remind me)\b"#, options: .regularExpression) != nil
    }

    static func sensitive(_ text: String) -> Bool {
        ["sk-", "密码", "密钥", "token", "password", "secret", "bearer ", "api_key", "api key", "api-key", "private key", "authorization:", "验证码", "私钥",
         "-----begin", "/users/", "/home/", "ssh-", "口令", "凭据"].contains(where: text.lowercased().contains)
    }

    static func resultForSpeech(_ text: String) -> String? {
        guard !sensitive(text), !text.hasPrefix("{"), !text.hasPrefix("[") else { return nil }
        let cleaned = text
            .replacingOccurrences(of: #"(?s)(?:~~~|```).*?(?:~~~|```|$)"#, with: " ", options: .regularExpression)
            .replacingOccurrences(of: #"https?://[^\s，。！？）)]+"#, with: "", options: .regularExpression)
            .split(separator: "\n").filter { !$0.contains("|") }.joined(separator: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty, cleaned.count <= 6_000 else { return nil }
        return cleaned
    }

    // Match English terms next to Chinese text as well as standalone words.
    private static let englishOutcome =
        #"(?<![a-z])(?:no|not|never|without|cannot|fail(?:ed)?|failure|error|denied|pending|"#
        + #"partial(?:ly)?|running|blocked|cancelled|canceled|approv[a-z]*|confirm[a-z]*|"#
        + #"success[a-z]*|succeed[a-z]*|complet[a-z]*|pass(?:ed)?|payment)(?![a-z])|n['’]t(?![a-z])"#

    private static func containsOutcome(_ text: String) -> Bool {
        let lower = text.lowercased()
        return ["未", "不", "没", "无", "否", "错误", "异常", "失败", "拒绝", "阻塞", "取消", "中止", "中断",
                "部分", "通过", "成功", "完成", "已经", "正在", "处理中", "进行中", "等待", "待定",
                "审批", "批准", "确认", "授权", "发布", "部署", "付款", "支付", "转账"].contains(where: lower.contains)
            || lower.range(of: englishOutcome, options: .regularExpression) != nil
    }

    // Preserve the whole safe statement or refer to the caption.
    static func requiresVerbatimResult(_ text: String) -> Bool {
        containsOutcome(text) || text.rangeOfCharacter(from: .decimalDigits) != nil
            || text.range(of: #"[零〇一二两三四五六七八九十百千万亿]+(?:元|度|个|项|次|天|月|年|点|分|秒|成|%|％)"#,
                          options: .regularExpression) != nil
    }

    private static let quantity = try? NSRegularExpression(
        pattern: #"[+−-]?(?:\d+(?:[.,]\d+)*|[零〇一二两三四五六七八九十百千万亿]+)(?:[%％℃°]|[a-zA-Z]+|元|度|个|项|次|天|月|年|点|分|秒|成)?"#
    )

    static func validParaphrase(_ text: String, source: String) -> Bool {
        guard !text.isEmpty, text.count <= 74, spoken(text) == text else { return false }
        if containsOutcome(source) || containsOutcome(text) {
            return source.count <= 74 && spoken(source) == text
        }
        // Even an ordinary result can prompt an invented quantity. Compare in
        // order, preserving signs, decimals, multiplicity and adjacent units.
        guard let regex = quantity else { return false }
        func quantities(_ value: String) -> [String] {
            regex.matches(in: value, range: NSRange(value.startIndex..., in: value)).compactMap {
                Range($0.range, in: value).map { String(value[$0]) }
            }
        }
        return quantities(source) == quantities(text)
    }

    /// Never read code, tool payloads, secrets or half a long technical paragraph aloud.
    static func spoken(_ original: String, allowExcerpt: Bool = true) -> String {
        let fallback = String(localized: "详细内容请看通话字幕。")
        let text = original.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !sensitive(text),
              !["```", "~~~", "http", "|", "://", "<agent>"].contains(where: text.lowercased().contains),
              !text.hasPrefix("{"), !text.hasPrefix("[") else { return fallback }
        // Stripping Markdown markers from inequalities or multiplication
        // would change the actual numbers read out (e.g. 3*4 becomes 34).
        if !allowExcerpt, text.range(of: #"[<>]|[0-9]\s*[*_]+\s*[0-9]"#, options: .regularExpression) != nil {
            return fallback
        }
        let plain = text.replacingOccurrences(of: #"[*#_>`]"#, with: "", options: .regularExpression)
        guard plain.count > 74 else { return plain.isEmpty ? fallback : plain }
        guard allowExcerpt else { return fallback }
        let start = plain.prefix(64)
        guard let end = start.firstIndex(where: { "。！？!?".contains($0) }) else { return fallback }
        return String(start[...end]) + String(localized: "其余内容请看屏幕。")
    }
}

/// Offer one complete, safe sentence early. Only the validated final answer
/// can supply the rest, including for providers that never emit text deltas.
struct VoiceReadout {
    private var buffer = ""
    private var prefix = ""
    private var decided = false

    mutating func receive(_ delta: String) -> String? {
        guard !decided else { return nil }
        buffer += delta
        let text = buffer.trimmingCharacters(in: .whitespacesAndNewlines)
        let end = text.firstIndex(where: { "。！？!?".contains($0) }) ?? text.range(of: ". ")?.lowerBound
        guard let end else {
            if text.count > 64 { decided = true }
            return nil
        }
        decided = true
        let sentence = String(text[...end])
        guard sentence.count <= 64, !sentence.contains("<"), !sentence.contains("`"),
              VoicePolicy.spoken(sentence) == sentence else { return nil }
        prefix = sentence
        return sentence
    }

    func finish(_ answer: String) -> String? {
        let spoken = VoicePolicy.spoken(answer)
        if prefix.isEmpty { return spoken }
        guard spoken.hasPrefix(prefix) else { return nil }
        let rest = spoken.dropFirst(prefix.count).trimmingCharacters(in: .whitespacesAndNewlines)
        return rest.isEmpty ? nil : rest
    }
}
