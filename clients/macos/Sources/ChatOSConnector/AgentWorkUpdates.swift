import ChatOSCore
import Foundation

extension PostgresAgentGroupChatStore {
    func resumeMessage(_ context: LocalAgentChatRunContext, for request: LocalAgentDirectTaskRequest) throws -> TaskResumeMessage? {
        guard context.ownerUserID == request.source.ownerUserID, context.roomID == request.source.roomID,
              context.agentID == request.source.agentID, context.triggerMessageID != request.source.triggerMessageID,
              request.acceptsWorkMessage(context.selectedProjects),
              let message = try readMessage(ownerUserID: context.ownerUserID, messageID: context.triggerMessageID),
              let source = TaskMessageSource(message, context: context) else { return nil }
        return TaskResumeMessage(room_id: context.roomID, agent_id: context.agentID, message_id: message.id,
                                 source_order: try workMessageOrder(context), source: source)
    }

    private func workMessageOrder(_ context: LocalAgentChatRunContext) throws -> Int64 {
        try scalarInt64("""
            SELECT insertion_order FROM project_agent_messages WHERE owner_user_id=? AND room_id=? AND id=?
            """, [.text(context.ownerUserID), .text(context.roomID), .text(context.triggerMessageID)])
    }

    func stageWorkUpdate(_ command: GuideTaskCommand, context: LocalAgentChatRunContext) throws -> (UUID, GuideTaskCommand) {
        let operation = UUID()
        var update = command
        try transaction {
            guard update.owner_user_id == context.ownerUserID, update.room_id == context.roomID,
                  update.agent_id == context.agentID, update.message_id == context.triggerMessageID,
                  try hasMessageGrant(.taskExecution, context: context) else { throw AgentGroupChatError.permissionDenied }
            // Only an actual, scoped message can be redelivered after its chat run ends.
            guard update.source != nil else { return }
            guard let message = try readMessage(ownerUserID: update.owner_user_id, messageID: update.message_id),
                  update.source == TaskMessageSource(message, context: context)
            else { throw AgentGroupChatError.conflict }
            update.source_order = try workMessageOrder(context)
            try execute("""
                INSERT INTO local_agent_work_outbox(owner_user_id,operation,graph_id,command_json)
                VALUES (?,?,?,?)
                """, [.text(update.owner_user_id), .text(operation.uuidString), .text(update.graph_id),
                      .text(try encodeJSON(update))])
        }
        return (operation, update)
    }

    func pendingWorkUpdates(owner: String) throws -> [(UUID, GuideTaskCommand)] {
        try query("""
            SELECT operation,command_json FROM local_agent_work_outbox
            WHERE owner_user_id=? ORDER BY insertion_order
            """, [.text(owner)]) { row in
            let update = try JSONDecoder().decode(GuideTaskCommand.self, from: Data(Self.string(row, 1).utf8))
            guard let id = UUID(uuidString: Self.string(row, 0)), update.owner_user_id == owner,
                  update.type == "guide_task" else { throw AgentGroupChatError.conflict }
            return (id, update)
        }
    }

    func finishWorkUpdate(_ update: GuideTaskCommand, operation: UUID, accepted: Bool) throws {
        guard update.source != nil else { return }
        try transaction {
            let saved = try query("""
                DELETE FROM local_agent_work_outbox WHERE owner_user_id=? AND operation=? AND graph_id=?
                RETURNING command_json
                """, [.text(update.owner_user_id), .text(operation.uuidString), .text(update.graph_id)]) {
                try JSONDecoder().decode(GuideTaskCommand.self, from: Data(Self.string($0, 0).utf8))
            }.first
            guard let saved else { return }
            guard saved == update else { throw AgentGroupChatError.conflict }
            guard accepted else { return }
            for graph in update.graphs {
                try linkWorkMessage(owner: update.owner_user_id, graph: graph, message: update.message_id)
            }
        }
    }
}

extension NativeLocalAgentDirectProjectTasks {
    func sendWorkUpdate(_ update: GuideTaskCommand, operation: UUID, store: PostgresAgentGroupChatStore) async throws {
        do {
            try await client.guide(update, operation: operation)
        } catch NativeLocalAgentHostError.hostError(let code, _, let retryable)
                    where !retryable && ["not_found", "invalid_command", "invalid_request", "conflict",
                                         "command_mismatch", "command_replay_expired"].contains(code) {
            try await store.finishWorkUpdate(update, operation: operation, accepted: false)
            throw AgentGroupChatError.conflict
        }
        try await store.finishWorkUpdate(update, operation: operation, accepted: true)
    }

    /// Reconcile only the same message, attempt, versions and operation ID.
    /// A missing acknowledgement never authorizes a new attempt or a wider selection.
    func recoverWorkUpdates(owner: String, store: PostgresAgentGroupChatStore) async throws {
        for (operation, update) in try await store.pendingWorkUpdates(owner: owner) {
            try Task.checkCancellation()
            do {
                guard let message = try await store.message(ownerUserID: owner, roomID: update.room_id,
                                                           messageID: update.message_id) else {
                    try await store.finishWorkUpdate(update, operation: operation, accepted: false)
                    continue
                }
                var valid = true
                for graph in update.graphs {
                    guard let request = try await store.directTaskRequest(ownerUserID: owner, graphID: graph),
                          request.source.agentID == update.agent_id, request.source.roomID == message.roomID,
                          request.acceptsWorkMessage(message.selectedProjects),
                          update.source?.content == message.content, update.source?.senderKind == message.senderKind,
                          try await validateWorkTarget(request, store: store)
                    else { valid = false; break }
                }
                guard valid else {
                    try await store.finishWorkUpdate(update, operation: operation, accepted: false)
                    continue
                }
                try await sendWorkUpdate(update, operation: operation, store: store)
            } catch is CancellationError { throw CancellationError() }
            catch { continue } // A failed delivery must not suppress unrelated task receipts.
        }
    }
}
