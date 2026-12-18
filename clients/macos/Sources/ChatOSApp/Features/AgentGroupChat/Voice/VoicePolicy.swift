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

    /// Never read code, tool payloads, secrets or half a long technical paragraph aloud.
    static func spoken(_ original: String) -> String {
        let fallback = String(localized: "回复中有详细内容，请查看聊天记录。")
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
