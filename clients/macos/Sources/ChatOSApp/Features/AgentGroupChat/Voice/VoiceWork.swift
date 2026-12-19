import ChatOSConnector
import ChatOSCore
import Foundation

@MainActor
final class VoiceWork {
    let delivery: ProjectAgentDelivery
    let question: String
    let reference: String?
    let turn: Int
    var status = VoiceTaskStatus.pending
    var statusUnavailable = false
    var received = false
    var notified = false
    var suppressed = false
    var lastResult: String?
    var monitor: Task<Void, Never>?
    var rendering: Task<Void, Never>?

    init(delivery: ProjectAgentDelivery, question: String, reference: String?, turn: Int) {
        self.delivery = delivery
        self.question = question
        self.reference = reference
        self.turn = turn
    }

    var active: Bool { !suppressed && (status == .pending || status == .running) }

    // Retry read-only storage failures. Never replay a submission, approval
    // or cancellation, and never retry a revoked route.
    func pollStatus(
        read: () async throws -> VoiceTaskStatus,
        wait: (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    ) async throws -> VoiceTaskStatus {
        var delays = [Duration.milliseconds(500), .seconds(1), .seconds(2)].makeIterator()
        while true {
            try Task.checkCancellation()
            guard active else { throw CancellationError() }
            do {
                let state = try await read()
                try Task.checkCancellation()
                guard active else { throw CancellationError() }
                statusUnavailable = false
                status = state
                return state
            } catch let error as AgentGroupChatError {
                try Task.checkCancellation()
                guard active else { throw CancellationError() }
                statusUnavailable = true
                guard case .storage = error, let delay = delays.next() else { throw error }
                try await wait(delay)
            }
        }
    }

    func stop() {
        suppressed = true
        monitor?.cancel()
        rendering?.cancel()
    }

    var subject: String {
        let line = (reference ?? "") + question
        if line.contains("天气") { return "天气" }
        if line.contains("汇率") { return "汇率" }
        if line.contains("股价") { return "股价" }
        if line.contains("进度") { return "进度" }
        if line.contains("代码") { return "代码" }
        if line.contains("文件") { return "文件" }
        return "刚才那件事"
    }

    var notice: String {
        if status == .pending { return update }
        if ["天气", "汇率", "股价"].contains(subject) { return "我在查\(subject)，有结果就告诉你。" }
        return "我在看\(subject)，咱们可以接着聊。"
    }

    var update: String {
        switch status {
        case .pending: return "还在排队，有结果我就告诉你。"
        case .running: return "\(subject)还在处理中，有结果我就告诉你。"
        case .completed: return lastResult ?? "请求处理完了，我还没收到具体结果。"
        case .failed: return "刚才的请求没能完成。"
        case .needsReview: return "刚才的请求需要你先检查确认。"
        case .cancelled: return "刚才的请求已经取消了。"
        }
    }

    var context: String {
        let topic = VoicePolicy.sensitive(question) ? subject : String(question.prefix(160))
        if statusUnavailable { return "\(topic)（暂时无法确认请求状态）" }
        return "\(topic)（请求状态 \(status.rawValue)）"
    }

    var followUpContext: String? {
        guard !VoicePolicy.sensitive(question) else { return nil }
        var lines = [String(question.prefix(140))]
        if let reference { lines.insert(String(reference.prefix(140)), at: 0) }
        if let lastResult, !VoicePolicy.sensitive(lastResult) { lines.append(String(lastResult.prefix(100))) }
        return lines.joined(separator: "\n")
    }

    enum Control { case progress, cancel, cancelProject }

    static func control(_ line: String) -> Control? {
        if isCancellation(line) { return line.contains("取消") ? .cancelProject : .cancel }
        return isProgress(line) ? .progress : nil
    }

    static func selection(_ line: String, from jobs: [VoiceWork]) -> VoiceWork? {
        switch line {
        case "第一个", "第一件", "前一个", "第1个": return jobs.first
        case "第二个", "第二件", "第2个": return jobs.dropFirst().first
        case "上一个", "刚才那个", "最后一个", "最近那个": return jobs.last
        default:
            let candidates = jobs.filter { line == $0.question || line == $0.subject }
            return candidates.count == 1 ? candidates.first : nil
        }
    }

    static func isProgress(_ line: String) -> Bool {
        ["好了没", "好了没有", "好了么", "好了吗", "有结果了吗", "查到了吗", "查到没", "查到了没",
         "怎么样了", "进度如何", "进度怎么样", "处理好了吗", "还要多久", "查得怎么样了", "做完了吗",
         "刚才那个怎么样了", "刚才的任务怎么样了", "刚才那件事怎么样了"].contains(line)
    }

    static func isCancellation(_ line: String) -> Bool {
        ["算了", "算了吧", "不用了", "不用查了", "不查了", "别查了", "不用做了", "取消", "先取消",
         "取消刚才的任务", "取消刚才任务", "取消刚才那个", "取消这个任务", "取消查询", "取消刚才的查询",
         "停掉刚才的任务", "取消上一个任务"].contains(line)
    }

    static func isCorrection(_ line: String) -> Bool {
        ["换成", "改成", "改查", "不对", "我是说", "不是", "那换成", "那改成", "还是查", "改为"].contains(where: line.hasPrefix)
    }

    /// Carry over a short query only when there is an obvious connection.
    /// Never synthesize an executable instruction from the previous answer.
    func isQueryContinuation(_ line: String) -> Bool {
        guard !VoicePolicy.sensitive(question), !VoicePolicy.needsReview(question) else { return false }
        let source = (reference ?? "") + question
        let lookup = ["天气", "汇率", "股价", "气温", "查询", "搜索", "帮我查"].contains(where: source.contains)
        if Self.isCorrection(line), lookup || ["看看", "检查", "读取", "查一下"].contains(where: source.contains) {
            return !["不是", "不对", "不是吧", "不是这个意思", "我是说"].contains(line)
        }
        guard lookup, line.count <= 9, !["你呢", "我呢", "然后呢", "为什么呢", "怎么了", "那你呢", "那我呢"].contains(line)
        else { return false }
        return line.hasSuffix("呢") || line.hasPrefix("那查") || line.hasPrefix("再查")
    }
}
