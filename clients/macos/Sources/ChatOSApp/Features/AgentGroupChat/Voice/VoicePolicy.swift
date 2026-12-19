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
            result.append(VoicePolicy.spoken(message.content))
        }
        return result
    }
}

enum VoicePolicy {
    static func needsReview(_ text: String) -> Bool {
        let lower = text.lowercased()
        return ["删", "改", "写入", "覆盖", "发布", "部署", "付款", "支付", "转账", "发送", "提交", "推送",
                "执行", "运行", "同意", "批准", "确认", "授权", "停止", "取消", "重置", "密码", "密钥",
                "安装", "清空", "清理", "上传", "分享", "不要", "别", "禁止", "不许", "关闭", "邮件", "下单", "合并",
                "delete", "remove", "send", "approve", "pay", "push", "deploy", "commit", "reset", "don't", "do not", "merge"]
            .contains { lower.contains($0) }
            || lower.range(of: #"[0-9/\\]|[一二三四五六七八九零〇]{3}"#, options: .regularExpression) != nil
    }

    /// Prefer the normal Agent for work, live data and requests needing prior state.
    /// Ambiguous short questions can also be escalated by the tool-free model.
    static func requiresAgent(_ text: String) -> Bool {
        let lower = text.lowercased().filter { !$0.isWhitespace }
        return lower.count > 120 || [
            "项目", "任务", "进度", "工作区", "团队", "待办", "审批", "权限", "工具", "插件", "提醒", "日程",
            "代码", "文件", "目录", "仓库", "分支", "打包", "替换", "修复", "命令", "终端", "数据库",
            "查一下", "查下", "搜索", "搜一下", "帮我查", "看看", "读取", "记录", "上次", "之前", "最新", "实时",
            "天气", "几点", "几号", "星期几", "现在时间", "现在是几", "股价", "汇率", "新闻", "打开", "创建", "生成", "新建", "保存",
            "project", "file", "git", "run", "task", "schedule", "weather", "latest", "search", "tool",
            "approve", "permission", "today", "time", "remind", "build", "install", "update", "check"
        ].contains(where: lower.contains) || needsReview(lower.replacingOccurrences(
            of: #"[0-9一二三四五六七八九零〇]"#, with: "", options: .regularExpression
        ))
    }

    /// Never read code, tool payloads, secrets or half a long technical paragraph aloud.
    static func spoken(_ original: String) -> String {
        let fallback = String(localized: "详细内容请看通话字幕。")
        let text = original.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !["```", "~~~", "http", "|", "://", "sk-", "密码", "密钥", "token", "password", "secret", "bearer ", "api_key", "验证码", "私钥", "-----begin", "/users/", "/home/", "ssh-"].contains(where: text.lowercased().contains),
              !text.hasPrefix("{"), !text.hasPrefix("[") else { return fallback }
        let plain = text.replacingOccurrences(of: #"[*#_>`]"#, with: "", options: .regularExpression)
        guard plain.count > 74 else { return plain.isEmpty ? fallback : plain }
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
