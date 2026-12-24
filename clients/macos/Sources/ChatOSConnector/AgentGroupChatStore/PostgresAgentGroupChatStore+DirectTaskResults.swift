import ChatOSCore
import Foundation

extension LocalAgentDirectTaskRequest {
    func resultKey(version: UInt64) -> String {
        "direct-task-result:\(graphID):\(version)"
    }

    func receipt(status: String, content: String) -> ProjectAgentMessageDraft {
        .init(
            senderKind: .agent, senderID: source.agentID,
            content: String(content.prefix(64_000)).trimmingCharacters(in: .whitespacesAndNewlines),
            replyToMessageID: source.triggerMessageID, sourceRunID: source.runID,
            causationID: "\(graphID)-\(status)", rootMessageID: source.rootMessageID,
            selectedProjects: project.map { [$0] } ?? []
        )
    }
}

extension PostgresAgentGroupChatStore {
    /// Commit the result, manager wake and publication cursor together. The original
    /// Human message remains the authority. The receipt is data, never a new request.
    func publishDirectTaskResult(
        _ request: LocalAgentDirectTaskRequest, status: String, version: UInt64, content: String
    ) throws -> Bool {
        let source = request.source
        let owner = source.ownerUserID
        return try transaction {
            let locked = try query("""
                SELECT published_task_version, finished FROM local_agent_direct_task_dispatches
                WHERE owner_user_id = ? AND graph_id = ? FOR UPDATE
                """, [.text(owner), .text(request.graphID)]) { row in
                    (row.text(0).flatMap(UInt64.init), row.integer(1) != 0)
                }.first
            guard let (previous, finished) = locked,
                  try directTaskRequest(ownerUserID: owner, graphID: request.graphID) == request else {
                throw AgentGroupChatError.conflict
            }
            if let previous, previous > version || (previous == version && finished) { return false }

            let result = try postMessageIdempotently(
                ownerUserID: owner, roomID: source.roomID,
                draft: request.receipt(status: "\(status)-v\(version)", content: content)
            )
            if status != "cancelled", try activeDirectTaskProfile(request) != nil {
                // Bind a pre-existing receipt by its envelope, independent of
                // the UI's localized Markdown formatting.
                let message = result.message
                guard message.senderKind == .agent, message.senderID == source.agentID,
                      message.replyToMessageID == source.triggerMessageID, message.sourceRunID == source.runID,
                      message.rootMessageID == source.rootMessageID,
                      message.selectedProjects == (request.project.map { [$0] } ?? []) else {
                    throw AgentGroupChatError.conflict
                }
                let delivery = ProjectAgentDelivery(
                    id: UUID().uuidString.lowercased(), ownerUserID: owner, roomID: source.roomID,
                    messageID: source.triggerMessageID, rootMessageID: source.rootMessageID,
                    targetAgentID: source.agentID, triggerKind: .directTaskResult,
                    status: .pending, attempt: 0, hopCount: source.hopCount,
                    deduplicationKey: request.resultKey(version: version),
                    createdAtUnixMs: result.message.createdAtUnixMs
                )
                try AgentDeliveryRepository.insert(database, deliveries: [delivery], preparedStatement: recordPreparedStatement)
            }
            try recordDirectTaskPublication(
                ownerUserID: owner, graphID: request.graphID, status: status, version: version, finished: true
            )
            return true
        }
    }

    /// Never substitute another task from the recent list. A retry can supersede
    /// this delivery even after it was claimed, including during restart recovery.
    func directTaskResult(_ context: LocalAgentChatRunContext) throws -> DirectTaskInboxItem? {
        guard context.selectedProjects != nil, context.lane == .manager,
              let wake = try readDelivery(ownerUserID: context.ownerUserID, deliveryID: context.deliveryID),
              wake.triggerKind == .directTaskResult, wake.status == .running,
              wake.roomID == context.roomID, wake.targetAgentID == context.agentID,
              wake.messageID == context.triggerMessageID, wake.rootMessageID == context.rootMessageID else { return nil }
        let key = wake.deduplicationKey.split(separator: ":")
        guard key.count == 3, let version = UInt64(key[2]),
              let request = try directTaskRequest(ownerUserID: context.ownerUserID, graphID: String(key[1])),
              request.resultKey(version: version) == wake.deduplicationKey,
              request.source.ownerUserID == context.ownerUserID, request.source.agentID == context.agentID,
              request.source.roomID == context.roomID, request.source.triggerMessageID == context.triggerMessageID,
              request.source.selectedProjects == context.selectedProjects, try activeDirectTaskProfile(request) != nil,
              let status = try query("""
                SELECT published_status FROM local_agent_direct_task_dispatches
                WHERE owner_user_id = ? AND graph_id = ? AND finished = 1 AND published_task_version = ?
                """, [.text(context.ownerUserID), .text(request.graphID), .integer(Int64(clamping: version))],
                row: { Self.string($0, 0) }).first,
              let receipt = try AgentMessageRepository.findByCausationID(
                database, ownerUserID: context.ownerUserID, roomID: context.roomID,
                causationID: "\(request.graphID)-\(status)-v\(version)",
                preparedStatement: recordPreparedStatement, row: readMessage
              ), let notice = DirectTaskNotice(receipt) else { return nil }
        return DirectTaskInboxItem(notice)
    }
}
