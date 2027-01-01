import ChatOSCore
import Foundation

enum LocalAgentTurnProcessMapper {
    static func map(_ events: [LocalAgentEventRecord]) -> [TurnProcessNode] {
        var nodes: [TurnProcessNode] = []
        var toolIndexes: [String: [String: Int]] = [:]
        let dispatched = Set(events.compactMap { event in
            event.eventType == "model_request_dispatched" ? modelClaimKey(event) : nil
        })
        for event in events.sorted(by: { $0.cursor < $1.cursor }) {
            if event.eventType == "model_transport_phase",
               event.payload?.object?["phase"]?.string == "request_started",
               let key = modelClaimKey(event), dispatched.contains(key) {
                continue
            }
            if event.eventType == "tool_batch_requested" {
                appendToolCalls(event, nodes: &nodes, indexes: &toolIndexes[event.runID, default: [:]])
                continue
            }
            if let indexes = toolIndexes[event.runID] {
                if updateToolCall(event, nodes: &nodes, indexes: indexes) { continue }
                // The Host closes pending and claimed invocations in the cancellation
                // transaction without emitting a separate result for each tool.
                if event.eventType == "run_cancelled" {
                    for index in indexes.values where [.queued, .streaming].contains(nodes[index].status) {
                        nodes[index].status = .cancelled
                        nodes[index].detail = "任务已取消，未收到工具结果"
                    }
                }
            }
            if let node = node(event) {
                nodes.append(node)
            }
        }
        return nodes
    }

    private static func modelClaimKey(_ event: LocalAgentEventRecord) -> [String]? {
        guard case let .number(version)? = event.payload?.object?["run_version"] else { return nil }
        return [event.runID, String(version)]
    }

    private static func appendToolCalls(
        _ event: LocalAgentEventRecord,
        nodes: inout [TurnProcessNode],
        indexes: inout [String: Int]
    ) {
        let calls = event.payload?.object?["tool_calls"]?.array ?? []
        for (index, value) in calls.enumerated() {
            guard let call = value.object else { continue }
            let callID = call["call_id"]?.string ?? "\(event.eventID)-\(index)"
            let toolName = call["tool_name"]?.string ?? "local_tool"
            indexes[callID] = nodes.count
            nodes.append(.init(
                id: "local-tool:\(event.runID):\(callID)",
                title: "调用工具 · \(displayName(toolName))",
                detail: nil,
                status: .queued,
                kind: .tool,
                timestamp: date(event.createdAtUnixMs)
            ))
        }
    }

    private static func updateToolCall(
        _ event: LocalAgentEventRecord,
        nodes: inout [TurnProcessNode],
        indexes: [String: Int]
    ) -> Bool {
        guard let payload = event.payload?.object,
              let callID = payload["call_id"]?.string,
              let index = indexes[callID] else { return false }
        // Rejection and lease expiry can be the last event for a call. Update
        // the original tool row even when no completion event will follow.
        switch event.eventType {
        case "tool_invocation_claimed":
            nodes[index].status = .streaming
            nodes[index].detail = nil
        case "tool_invocation_approved", "tool_claim_expired_requeued":
            nodes[index].status = .queued
            nodes[index].detail = event.eventType == "tool_invocation_approved" ? "已批准，等待执行" : "工具执行已重新排队"
        case "tool_invocation_rejected":
            nodes[index].status = .failed
            nodes[index].detail = safeDetail(payload["reason"]?.string).map { "工具调用被拒绝 · " + $0 } ?? "工具调用被拒绝"
        case "tool_claim_expired_needs_review":
            nodes[index].status = .failed
            nodes[index].detail = "工具执行租约已过期，结果未确认"
        case "tool_invocation_completed":
            let raw = payload["status"]?.string ?? "failed"
            nodes[index].status = status(raw)
            if raw == "needs_review" {
                nodes[index].detail = safeDetail(payload["error"]?.string).map { "执行结果未确认 · " + $0 } ?? "执行结果未确认"
            } else {
                nodes[index].detail = raw == "succeeded"
                    ? "本地工具执行完成"
                    : safeDetail(payload["error"]?.string) ?? "本地工具执行未完成"
            }
        default: return false
        }
        return true
    }

    private static func node(_ event: LocalAgentEventRecord) -> TurnProcessNode? {
        let payload = event.payload?.object ?? [:]
        let mapped: (String, String?, TurnStatus, TurnProcessNode.Kind)? = switch event.eventType {
        case "conversation_turn_started": ("开始处理", nil, .queued, .update)
        case "run_claimed" where payload["resume_saved_response"] == .bool(true):
            ("正在恢复已保存的模型响应", nil, .streaming, .update)
        case "run_claimed": ("开始准备模型请求", nil, .streaming, .update)
        case "model_request_dispatched": ("已请求模型，等待响应", nil, .streaming, .update)
        case "model_response_saved": ("模型响应已保存，正在处理", nil, .streaming, .update)
        case "model_transport_phase" where payload["phase"]?.string == "request_started":
            ("已请求模型，等待响应", nil, .streaming, .update)
        case "model_transport_phase" where payload["phase"]?.string == "compaction_started":
            ("正在压缩对话上下文", nil, .streaming, .update)
        case "model_transport_phase" where payload["phase"]?.string == "compaction_received":
            ("已收到上下文压缩结果，等待模型输出", nil, .streaming, .update)
        case "model_transport_phase" where payload["phase"]?.string == "compaction_skipped":
            ("已保留原文，等待模型响应", nil, .streaming, .update)
        case "model_transport_phase" where payload["phase"]?.string == "first_model_output":
            ("模型开始返回内容", nil, .streaming, .reasoning)
        case "claim_expired_requeued" where payload["resume_saved_response"] == .bool(true):
            ("已排队恢复模型响应", nil, .queued, .update)
        case "claim_expired_requeued": ("执行租约已过期，重新排队", nil, .queued, .update)
        case "continuation_requested": ("继续推理", nil, .streaming, .reasoning)
        case "retry_scheduled": (
            "等待重试",
            safeDetail(payload["reason"]?.string.map(retryDetail)),
            .queued,
            .update
        )
        case "user_input_requested": ("等待你的回复", nil, .streaming, .update)
        case "conversation_turn_resumed", "run_resumed": (
            "已收到回复，继续执行",
            nil,
            .streaming,
            .update
        )
        case "conversation_guidance_queued": ("已追加指导", nil, .streaming, .update)
        case "task_followup_review_started": ("已暂停后续执行，审查追加要求", nil, .queued, .update)
        case "task_followup_reviewed": ("已处理追加要求", nil, .completed, .update)
        case "task_followup_review_required": ("追加要求尚未完成审查", nil, .failed, .update)
        case "tool_invocation_approved": ("工具调用已批准", nil, .streaming, .tool)
        case "tool_invocation_rejected": ("工具调用被拒绝", nil, .failed, .tool)
        case "tool_claim_expired_requeued": ("工具执行已重新排队", nil, .queued, .tool)
        case "tool_claim_expired_needs_review": (
            "工具执行状态需要检查",
            nil,
            .failed,
            .tool
        )
        case "run_paused": ("执行已暂停", safeDetail(payload["reason"]?.string), .streaming, .update)
        case "run_needs_review", "claim_expired_needs_review": (
            "执行状态需要检查",
            safeDetail(NativeLocalAgentMessageTaskGraphService.needsReviewError(from: [event])),
            .failed,
            .update
        )
        case "task_graph_written_back": (
            "任务已汇总",
            nil,
            status(payload["status"]?.string ?? "succeeded"),
            .task
        )
        case "task_graph_recovery_scheduled": (
            "任务受阻，主会话正在自动协调",
            nil,
            .streaming,
            .task
        )
        case "task_graph_recovery_superseded": (
            "已按你的新消息停止旧的自动协调",
            nil,
            .completed,
            .task
        )
        case "run_succeeded": ("执行完成", nil, .completed, .update)
        case "iteration_limit_reached": ("已达模型调用轮次上限", nil, .failed, .update)
        case "run_failed": (
            "执行失败",
            safeDetail(payload["error"]?.string.map(ModelFailureSummary.detail)),
            .failed,
            .update
        )
        case "run_cancelled": (
            "执行已取消",
            safeDetail(payload["reason"]?.string),
            .cancelled,
            .update
        )
        default: nil
        }
        guard let mapped else { return nil }
        return .init(
            id: event.eventID,
            title: mapped.0,
            detail: mapped.1,
            status: mapped.2,
            kind: mapped.3,
            timestamp: date(event.createdAtUnixMs)
        )
    }

    private static func status(_ value: String) -> TurnStatus {
        switch value.lowercased() {
        case "succeeded", "completed", "ok": .completed
        case "failed", "error", "rejected", "needs_review": .failed
        case "cancelled", "canceled": .cancelled
        case "queued", "pending": .queued
        default: .streaming
        }
    }

    private static func displayName(_ value: String) -> String {
        value.replacingOccurrences(of: "__", with: " · ")
            .replacingOccurrences(of: "_", with: " ")
    }

    private static func retryDetail(_ reason: String) -> String {
        if reason.hasPrefix("{"), let fields = try? JSONSerialization.jsonObject(with: Data(reason.utf8)) as? [String: Any],
           let kind = fields["retry_kind"] as? String, let attempt = fields["next_model_attempt"] as? Int {
            return "\(kind)，等待第 \(attempt) 次模型请求"
        }
        return ModelFailureSummary.detail(reason)
    }

    private static func safeDetail(_ value: String?) -> String? {
        guard let value = value?.trimmingCharacters(in: .whitespacesAndNewlines),
              !value.isEmpty else { return nil }
        let lowered = value.lowercased()
        let sensitive = ["authorization", "api_key", "apikey", "access_token", "password"]
        guard !sensitive.contains(where: lowered.contains) else { return "详细信息已隐藏" }
        return String(value.prefix(1_000))
    }

    private static func date(_ unixMilliseconds: Int64) -> Date {
        Date(timeIntervalSince1970: Double(unixMilliseconds) / 1_000)
    }
}

private extension LocalAgentJSONValue {
    var object: [String: LocalAgentJSONValue]? {
        guard case let .object(value) = self else { return nil }
        return value
    }

    var array: [LocalAgentJSONValue]? {
        guard case let .array(value) = self else { return nil }
        return value
    }

    var string: String? {
        guard case let .string(value) = self else { return nil }
        return value
    }
}
