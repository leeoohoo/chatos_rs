import ChatOSConnector
import ChatOSCore
import SwiftUI

struct AgentSchedulerIssue: Equatable {
    let deliveryID: String
    let agentID: String
    let modelFailureID: UUID?
    let outcome: LocalAgentGroupChatScheduler.DeliveryAttemptOutcome
    let message: String
    let automaticallyRetrying: Bool

    init(_ receipt: LocalAgentGroupChatScheduler.DeliveryAttemptReceipt) {
        deliveryID = receipt.deliveryID
        agentID = receipt.agentID
        modelFailureID = receipt.modelFailureID
        outcome = receipt.outcome
        automaticallyRetrying = receipt.automaticallyRetrying
        let fallback = switch receipt.outcome {
        case .failed: "Agent 运行失败。"
        case .suspended: "Agent 已暂停，运行检查点已保存。"
        case .completed: ""
        }
        message = receipt.detail ?? fallback
    }
}

enum AgentSchedulerIssueReducer {
    /// Both chat views reconcile delayed scheduler notifications against the same durable state.
    static func refreshed(_ issue: AgentSchedulerIssue, store: PostgresAgentGroupChatStore,
                          owner: String, room: String?) async throws -> AgentSchedulerIssue? {
        guard let delivery = try await store.delivery(ownerUserID: owner, deliveryID: issue.deliveryID),
              delivery.roomID == room else { return nil }
        switch delivery.status {
        case .completed, .cancelled, .superseded: return nil
        case .failed:
            if issue.automaticallyRetrying {
                return .init(.init(deliveryID: delivery.id, agentID: delivery.targetAgentID,
                                   outcome: .failed, detail: delivery.lastError))
            }
            if let event = issue.modelFailureID {
                guard let run = try await store.run(ownerUserID: owner, deliveryID: issue.deliveryID),
                      run.canRetryUnavailableModel, run.events.last?.id == event else { return nil }
            }
        case .pending, .running:
            if issue.modelFailureID != nil { return nil }
        }
        return issue
    }

    nonisolated static func loadSchedulerRoomIDs(
        receipts: [LocalAgentGroupChatScheduler.DeliveryAttemptReceipt],
        ownerUserID: String,
        service: NativeAgentGroupChatService
    ) async throws -> [String: String] {
        guard !receipts.isEmpty else { return [:] }
        let store = try await service.store()
        return try await store.deliveries(
            ownerUserID: ownerUserID,
            deliveryIDs: receipts.map(\.deliveryID)
        ).mapValues(\.roomID)
    }

    /// Account draining is intentionally global so Relay deliveries continue in conversations
    /// that are not visible. Presentation is local: only results for the visible room may change
    /// its issue, and a later completion clears the issue for that same delivery.
    static func reconcile(
        current: AgentSchedulerIssue?,
        receipts: [LocalAgentGroupChatScheduler.DeliveryAttemptReceipt],
        roomIDByDeliveryID: [String: String],
        roomID: String
    ) -> AgentSchedulerIssue? {
        var issues: [String: (order: Int, issue: AgentSchedulerIssue)] = [:]
        if let current {
            issues[current.deliveryID] = (-1, current)
        }
        for (order, receipt) in receipts.enumerated()
        where roomIDByDeliveryID[receipt.deliveryID] == roomID {
            switch receipt.outcome {
            case .completed:
                issues.removeValue(forKey: receipt.deliveryID)
            case .failed, .suspended:
                issues[receipt.deliveryID] = (order, AgentSchedulerIssue(receipt))
            }
        }
        return issues.values.max(by: { $0.order < $1.order })?.issue
    }
}

struct AgentModelFailureBanner: View {
    let issue: AgentSchedulerIssue
    var name: String? = nil
    let retry: () async -> Void
    let dismiss: () -> Void
    @State private var busy = false

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
            Text([name, issue.message].compactMap { $0 }.joined(separator: " · "))
                .textSelection(.enabled).lineLimit(3)
                .frame(maxWidth: .infinity, alignment: .leading)
            if busy {
                ProgressView().controlSize(.small)
            } else {
                Button("重试模型请求") {
                    busy = true
                    Task { await retry(); busy = false }
                }.help("从中断处继续，保留已完成的工具结果。")
                Button("关闭", systemImage: "xmark", action: dismiss)
                    .labelStyle(.iconOnly).buttonStyle(.plain)
            }
        }
        .font(.callout)
        .padding(.horizontal, 18).padding(.vertical, 10)
        .background(Color.orange.opacity(0.08))
    }
}
