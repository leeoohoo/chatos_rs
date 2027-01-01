import ChatOSCore
import Foundation

/// Durable identity for one explicit continuation. Store a digest of the
/// Host instruction, not a second copy of its tool catalog or sensitive text.
private struct ResumeIntent: Codable {
    let operation: UUID
    let message: String
    let expectedVersion: UInt64
    let index: Int
    let digest: String
    let note: String?
    var observed: Bool?

    func encoded() throws -> String {
        String(decoding: try JSONEncoder().encode(self), as: UTF8.self)
    }

    static func digest(_ text: String) -> String {
        NativePluginManifestLoader.sha256(text.trimmingCharacters(in: .whitespacesAndNewlines))
    }
}

private extension LocalAgentTaskRecord {
    var recordedInstructions: [LocalAgentJSONValue] {
        guard case let .object(input) = input, case let .array(items)? = input["retry_instructions"] else { return [] }
        return items
    }
}

extension PostgresAgentGroupChatStore {
    func prepareResume(_ context: LocalAgentChatRunContext, request: LocalAgentDirectTaskRequest,
                       task: LocalAgentTaskRecord, instruction: String, note: String?) throws -> UUID {
        let owner = context.ownerUserID
        return try transaction {
            try checkReplyAuthority(owner: owner, delivery: context.deliveryID, requiresRunning: true)
            guard try canControlDirectTask(request, from: context) else { throw AgentGroupChatError.permissionDenied }
            let existing = try lockedIntent(request)
            guard try taskReportingID(owner: owner, graph: request.graphID) != context.triggerMessageID else {
                throw DirectTaskDecisionError("本条消息已续办该任务，请查询最新进度。")
            }
            let digest = ResumeIntent.digest(instruction)
            if let existing {
                guard existing.expectedVersion == task.version else {
                    throw DirectTaskDecisionError("原任务状态已变化，请查询最新进度。")
                }
                if existing.message == context.triggerMessageID && existing.digest == digest {
                    return existing.operation
                }
                // The Host still has the same stopped version. Its version
                // check admits only one competing instruction for that version.
            }
            let intent = ResumeIntent(operation: UUID(), message: context.triggerMessageID,
                expectedVersion: task.version, index: task.recordedInstructions.count, digest: digest, note: note)
            try writeIntent(intent, request: request)
            return intent.operation
        }
    }

    private func lockedIntent(_ request: LocalAgentDirectTaskRequest) throws -> ResumeIntent? {
        let rows = try query("""
            SELECT pending_resume FROM local_agent_direct_task_dispatches
             WHERE owner_user_id = ? AND graph_id = ? FOR UPDATE
            """, [.text(request.source.ownerUserID), .text(request.graphID)]) { Self.optionalString($0, 0) }
        guard let row = rows.first else { throw AgentGroupChatError.conflict }
        guard let row else { return nil }
        return try JSONDecoder().decode(ResumeIntent.self, from: Data(row.utf8))
    }

    private func writeIntent(_ intent: ResumeIntent?, request: LocalAgentDirectTaskRequest) throws {
        try execute("""
            UPDATE local_agent_direct_task_dispatches SET pending_resume = ?
            WHERE owner_user_id = ? AND graph_id = ?
            """, [.optionalText(try intent?.encoded()), .text(request.source.ownerUserID), .text(request.graphID)])
    }

    /// Repair a missing IPC reply or a failed local commit from Host facts.
    /// Never issue a command during reconciliation. A version increase alone
    /// could also be cancellation or a retry initiated by another client.
    func reconcileResume(_ request: LocalAgentDirectTaskRequest, task: LocalAgentTaskRecord) throws {
        guard task.graphID == request.graphID, task.taskID == request.taskID,
              task.ownerUserID == request.source.ownerUserID else { throw AgentGroupChatError.conflict }
        try transaction {
            guard var intent = try lockedIntent(request), task.version >= intent.expectedVersion else { return }
            if task.version == intent.expectedVersion {
                // A crash before transmission must not keep polling a stopped
                // task. Keep the key for a future lookup, event or explicit retry.
                if intent.observed != true {
                    intent.observed = true
                    try writeIntent(intent, request: request)
                }
                return
            }
            let instructions = task.recordedInstructions
            if instructions.indices.contains(intent.index), case let .string(text) = instructions[intent.index],
               ResumeIntent.digest(text) == intent.digest {
                try recordDirectTaskPublication(ownerUserID: request.source.ownerUserID, graphID: request.graphID,
                    status: "retry_scheduled", version: intent.expectedVersion + 1, finished: false,
                    continuationID: intent.message, continuationNote: intent.note)
            }
            try writeIntent(nil, request: request)
        }
    }
}
