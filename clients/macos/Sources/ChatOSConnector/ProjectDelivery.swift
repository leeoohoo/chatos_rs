import ChatOSCore
import Foundation

struct DeliveryTaskRow: Decodable, Equatable, Sendable {
    let graphID, ownerUserID, taskID, title, status: String
    let input: LocalAgentJSONValue
    var displayStatus: String? = nil
    let resultSummary: String?
    let updatedAtUnixMs: Int64
    let version: UInt64

    private enum CodingKeys: String, CodingKey {
        case graphID = "graph_id", ownerUserID = "owner_user_id", taskID = "task_id"
        case title, status, input, version, displayStatus = "display_status"
        case resultSummary = "result_summary", updatedAtUnixMs = "updated_at_unix_ms"
    }
}

/// An optional project review does not change the underlying execution status.
public struct ProjectDelivery: Identifiable, Equatable, Sendable {
    public static let revisionReceived = Notification.Name("ChatOS.projectDeliveryRevisionReceived")

    public enum Stage: String, CaseIterable, Sendable {
        case decision = "等我决定"
        case review = "待重验"
        case blocked = "已阻塞"
        case ready = "已完成"
        case working = "进行中"
        case delivered = "已交付"
        case cancelled = "已取消"
    }

    public struct Review: Equatable, Sendable {
        public let sequence: Int
        public let approved: Bool
        public let note: String
        public let timestamp: Int64
        let basis: String
    }

    public let id: String
    public let title: String
    public let assignee: String
    public let objective: String
    public let outputs: [String]
    public let criteria: [String]
    public let evidence: [String]
    public let result: String
    public let blocker: String
    public let updated: Int64
    public let execution: Stage
    public let todoID: String?
    public let roomID: String?
    public let version: String
    let owner: String
    let project: String
    var reviewHead: Int64 = 0
    var assetBasis = ""
    public internal(set) var assetVersions: [String] = []
    public internal(set) var changedAssets: [String] = []
    public internal(set) var reviews: [Review] = []

    var basis: String { version + "|" + assetBasis }

    public var stage: Stage {
        if todoID != nil || execution == .cancelled { return execution }
        if let latest = reviews.last {
            if latest.approved && latest.basis == basis && execution == .ready { return .delivered }
            return .review
        }
        return changedAssets.isEmpty ? execution : .review
    }

    public static func evidenceLine(_ check: MessageTaskAcceptanceReport.Check) -> String {
        "#\(check.criterionIndex + 1) · \(check.status.rawValue) · \(check.evidence)"
    }

    public var canApprove: Bool { execution == .ready && stage != .delivered }
}

extension NativeLocalAgentMessageTaskGraphService {
    public struct DeliveryPage: Sendable {
        public let items: [ProjectDelivery]
        public let beforeTimestamp: Int64?
        public let beforeID: String?
    }

    public func deliveryPage(
        ownerUserID: String, projectID: String, beforeTimestamp: Int64? = nil, beforeID: String? = nil
    ) async throws -> DeliveryPage {
        let generation = ownerGeneration
        guard try requireOwner() == ownerUserID, !projectID.isEmpty else {
            throw AgentGroupChatError.permissionDenied
        }
        let page = try await client.listGraphs(
            ownerUserID: ownerUserID, projectID: projectID,
            beforeUpdatedAtUnixMs: beforeTimestamp, beforeGraphID: beforeID, limit: 20
        )
        var items: [ProjectDelivery] = []
        if let rows = page.deliveryTasks {
            let ids = Set(page.graphs.map(\.graphID))
            for row in rows {
                guard ids.contains(row.graphID), let item = Self.delivery(row, owner: ownerUserID, project: projectID) else {
                    throw NativeLocalAgentHostError.invalidResponse
                }
                items.append(item)
            }
        } else {
            // Older Hosts and exceptionally large pages return only graph IDs.
            for summary in page.graphs {
                try Task.checkCancellation()
                let graph = try await client.graph(ownerUserID: ownerUserID, graphID: summary.graphID)
                guard graph.ownerUserID == ownerUserID, graph.graphID == summary.graphID else {
                    throw NativeLocalAgentHostError.invalidResponse
                }
                items += graph.tasks.compactMap { Self.delivery($0, owner: ownerUserID, project: projectID) }
            }
        }
        guard generation == ownerGeneration else { throw AgentGroupChatError.permissionDenied }
        return .init(items: items, beforeTimestamp: page.nextBeforeUpdatedAtUnixMs, beforeID: page.nextBeforeGraphID)
    }

    static func delivery(_ task: LocalAgentTaskRecord, owner: String, project: String) -> ProjectDelivery? {
        delivery(.init(graphID: task.graphID, ownerUserID: task.ownerUserID, taskID: task.taskID,
                       title: task.title, status: task.status, input: task.input, resultSummary: task.resultSummary,
                       updatedAtUnixMs: task.updatedAtUnixMs, version: task.version),
                 owner: owner, project: project, displayStatus: taskDisplayStatus(task))
    }

    static func delivery(_ task: DeliveryTaskRow, owner: String, project: String,
                         displayStatus: String? = nil) -> ProjectDelivery? {
        // Older hosts can ignore the optional filter. Never rely on server-side filtering alone.
        guard task.ownerUserID == owner, string("project_id", in: task.input) == project else { return nil }
        let status = displayStatus ?? task.displayStatus ?? taskDisplayStatus(status: task.status, input: task.input, hasRun: false)
        let stage: ProjectDelivery.Stage
        switch status {
        case "cancelled", "superseded": stage = .cancelled
        case "waiting_confirmation", "reviewing_followup", "needs_review": stage = .decision
        case "failed", "blocked", "dependency_blocked", "acceptance_failed", "result_blocked",
             "execution_failed", "evidence_incomplete": stage = .blocked
        default:
            if ["failed", "blocked"].contains(task.status) { stage = .blocked }
            else if task.status == "cancelled" { stage = .cancelled }
            else if task.status == "succeeded" { stage = .ready }
            else { stage = .working }
        }
        return .init(
            id: "task:" + task.taskID, title: task.title, assignee: string("agent_name", in: task.input) ?? "项目会话",
            objective: string("objective", in: task.input) ?? "", outputs: strings("expected_outputs", in: task.input),
            criteria: strings("acceptance_criteria", in: task.input), evidence: [],
            result: task.resultSummary ?? "", blocker: stage == .blocked ? task.resultSummary ?? "请检查任务运行记录" : "",
            updated: task.updatedAtUnixMs, execution: stage, todoID: nil, roomID: nil,
            version: String(task.version), owner: owner, project: project
        )
    }
}

extension NativeLocalAgentMessageTaskGraphService {
    public func currentDeliveryTask(_ item: ProjectDelivery) async throws -> MessageTask {
        let owner = try requireOwner()
        guard item.owner == owner, item.id.hasPrefix("task:") else { throw AgentGroupChatError.permissionDenied }
        let id = String(item.id.dropFirst(5))
        let generation = ownerGeneration
        let graph = try await client.graph(ownerUserID: owner, containingTaskID: id)
        guard generation == ownerGeneration, try requireOwner() == owner, graph.ownerUserID == owner,
              let record = graph.tasks.first(where: { $0.taskID == id }),
              let actual = Self.delivery(record, owner: owner, project: item.project),
              actual.version == item.version,
              actual.execution == item.execution || (actual.execution == .ready && item.execution == .blocked) else {
            throw AgentGroupChatError.conflict
        }
        let detail = try await mapTask(record, dependencies: graph.dependencies, run: nil)
        guard generation == ownerGeneration else { throw AgentGroupChatError.permissionDenied }
        return detail.task
    }
}

extension NativeLocalAgentMessageTaskGraphService {
    func deliveryTarget(owner: String, conversation: String, taskID: String) async throws -> ProjectDelivery {
        guard try requireOwner() == owner else { throw AgentGroupChatError.permissionDenied }
        let graph = try await client.graph(ownerUserID: owner, containingTaskID: taskID)
        guard try requireOwner() == owner, graph.ownerUserID == owner,
              let task = graph.tasks.first(where: { $0.taskID == taskID }),
              Self.string("source_conversation_id", in: task.input) == conversation,
              let project = Self.string("project_id", in: task.input), !project.isEmpty,
              let item = Self.delivery(task, owner: owner, project: project), item.execution != .cancelled else {
            throw NativeCompanionRelayError.conversationResourceNotFound
        }
        return item
    }
}
