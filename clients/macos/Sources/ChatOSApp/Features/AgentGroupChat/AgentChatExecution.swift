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

/// One foreground room pass or one background account pass. Keep database
/// lookups and the mapping from receipts to conversations out of both views.
struct AgentChatSchedulerPass: Sendable {
    let receipts: [LocalAgentGroupChatScheduler.DeliveryAttemptReceipt]
    let rooms: [String: String]

    static func run(scheduler: LocalAgentGroupChatScheduler, service: NativeAgentGroupChatService,
                    owner: String, roomID: String?) async throws -> Self {
        let receipts: [LocalAgentGroupChatScheduler.DeliveryAttemptReceipt]
        if let roomID {
            receipts = try await scheduler.drainCommunication(ownerUserID: owner, roomID: roomID)
        } else {
            receipts = try await scheduler.drainAccount(ownerUserID: owner)
        }
        try Task.checkCancellation()
        guard !receipts.isEmpty else { return .init(receipts: [], rooms: [:]) }
        let store = try await service.store()
        let rooms = try await store.deliveries(
            ownerUserID: owner, deliveryIDs: receipts.map(\.deliveryID)
        ).mapValues(\.roomID)
        try Task.checkCancellation()
        return .init(receipts: receipts, rooms: rooms)
    }
}

struct AgentSchedulerIssueReducer {
    // A scheduler pass can return long after the same issue arrived via
    // the room stream. Keep recent dismissals through that duplicate report.
    private var dismissed: [AgentSchedulerIssue] = []

    mutating func dismiss(_ issue: AgentSchedulerIssue) {
        dismissed.removeAll { $0.deliveryID == issue.deliveryID }
        dismissed.append(issue)
        if dismissed.count > 64 { dismissed.removeFirst() }
    }

    /// Both chat views reconcile delayed scheduler notifications against the same durable state.
    private static func refreshed(_ issue: AgentSchedulerIssue, delivery: ProjectAgentDelivery,
                                  store: PostgresAgentGroupChatStore, owner: String) async throws -> AgentSchedulerIssue? {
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

    mutating func reconcile(
        current: [AgentSchedulerIssue],
        receipts: [LocalAgentGroupChatScheduler.DeliveryAttemptReceipt],
        roomIDByDeliveryID: [String: String],
        roomID: String
    ) -> [AgentSchedulerIssue] {
        var issues = current
        for receipt in receipts where roomIDByDeliveryID[receipt.deliveryID] == roomID {
            let issue = AgentSchedulerIssue(receipt)
            if dismissed.contains(issue) || issues.contains(issue) { continue }
            dismissed.removeAll { $0.deliveryID == receipt.deliveryID }
            issues.removeAll { $0.deliveryID == receipt.deliveryID }
            if receipt.outcome != .completed { issues.append(issue) }
        }
        return issues
    }

    static func refreshed(_ current: [AgentSchedulerIssue], store: PostgresAgentGroupChatStore,
                          owner: String, room: String?) async throws -> [AgentSchedulerIssue] {
        var result: [AgentSchedulerIssue] = []
        // The store accepts at most 500 delivery IDs per query.
        for offset in stride(from: 0, to: current.count, by: 500) {
            let batch = current[offset...].prefix(500)
            try Task.checkCancellation()
            let deliveries = try await store.deliveries(ownerUserID: owner, deliveryIDs: batch.map(\.deliveryID))
            for issue in batch {
                guard let delivery = deliveries[issue.deliveryID], delivery.roomID == room else { continue }
                if let live = try await refreshed(issue, delivery: delivery, store: store, owner: owner) {
                    result.append(live)
                }
            }
        }
        return result
    }
}

struct AgentSchedulerIssuesBanner: View {
    let issues: [AgentSchedulerIssue]
    let name: (String) -> String
    let retry: (AgentSchedulerIssue) async -> Void
    let dismiss: (AgentSchedulerIssue) -> Void
    @State private var selectedID: String?
    @State private var busyID: String?

    var body: some View {
        if let issue = issues.first(where: { $0.deliveryID == selectedID }) ?? issues.last {
            HStack(spacing: 10) {
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                if issues.count > 1 {
                    Menu("全部异常（\(issues.count)）") {
                        ForEach(issues, id: \.deliveryID) { item in
                            Button("\(name(item.agentID)) · \(item.message.prefix(70))") {
                                selectedID = item.deliveryID
                            }
                        }
                    }
                    .fixedSize()
                }
                Text("\(name(issue.agentID)) · \(issue.message)")
                    .textSelection(.enabled).lineLimit(3).help(issue.message)
                    .frame(maxWidth: .infinity, alignment: .leading)
                if busyID == issue.deliveryID {
                    ProgressView().controlSize(.small)
                } else {
                    if issue.modelFailureID != nil {
                        Button("重试模型请求") {
                            busyID = issue.deliveryID
                            Task { await retry(issue); busyID = nil }
                        }
                        .disabled(busyID != nil)
                        .help("从中断处继续，保留已完成的工具结果。")
                    }
                    Button("关闭当前异常", systemImage: "xmark") { dismiss(issue) }
                        .labelStyle(.iconOnly).buttonStyle(.plain)
                }
            }
            .font(.callout)
            .padding(.horizontal, 18).padding(.vertical, 10)
            .background(Color.orange.opacity(0.08))
        }
    }
}
