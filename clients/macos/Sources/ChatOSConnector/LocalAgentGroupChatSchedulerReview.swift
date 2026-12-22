import ChatOSAgentRuntime
import ChatOSCore
import Foundation

extension LocalAgentGroupChatScheduler {
    /// A write/billable interruption is a real task blocker, not an actively running Todo.
    /// Keep the delivery and Run resumable, but make the shared task board and manager wake-up
    /// reflect that Human review is required.
    func suspendTodoForReview(
        store: PostgresAgentGroupChatStore,
        ownerUserID: String,
        delivery: ProjectAgentDelivery,
        runID: String?,
        detail: String
    ) async throws {
        guard delivery.triggerKind == .todo,
              let todo = try await store.todoForDelivery(
                ownerUserID: ownerUserID,
                deliveryID: delivery.id
              ) else { return }
        let timestamp = now()
        var currentTodo = try await store.agentTodo(
            ownerUserID: ownerUserID,
            agentID: delivery.targetAgentID,
            todoID: todo.id
        )
        guard currentTodo?.status == .inProgress || currentTodo?.status == .pending else { return }
        do {
            currentTodo = try await store.updateAgentTodo(
                ownerUserID: ownerUserID,
                agentID: delivery.targetAgentID,
                todoID: todo.id,
                update: .init(
                    status: .blocked,
                    blockedReason: "执行中断，需检查后重试：\(detail)"
                ),
                nowUnixMs: timestamp
            )
        } catch AgentGroupChatError.conflict {
            currentTodo = try await store.agentTodo(
                ownerUserID: ownerUserID,
                agentID: delivery.targetAgentID,
                todoID: todo.id
            )
        }
        guard currentTodo?.status == .blocked else { return }
        _ = try await store.appendAgentTodoProgress(
            ownerUserID: ownerUserID,
            agentID: delivery.targetAgentID,
            todoID: todo.id,
            kind: .blocked,
            runID: runID,
            stage: "needs_review",
            detail: detail,
            assetUpdateSuggestions: [],
            nowUnixMs: timestamp
        )
        _ = try await store.enqueueAgentTodoStatus(
            ownerUserID: ownerUserID,
            agentID: delivery.targetAgentID,
            todoID: todo.id,
            excludingAgentID: nil,
            nowUnixMs: timestamp
        )
        await service.publishChange(.init(
            ownerUserID: ownerUserID,
            roomID: todo.teamRoomID,
            agentID: delivery.targetAgentID,
            kind: .roomUpdated
        ))
    }

    func failDeliveryAndNotifyManager(
        store: PostgresAgentGroupChatStore,
        ownerUserID: String,
        delivery: ProjectAgentDelivery,
        runID: String?,
        detail: String,
        stage: String
    ) async throws {
        let timestamp = now()
        let todo = delivery.triggerKind == .todo
            ? try await store.todoForDelivery(
                ownerUserID: ownerUserID,
                deliveryID: delivery.id
            )
            : nil
        _ = try await store.failDelivery(
            ownerUserID: ownerUserID,
            deliveryID: delivery.id,
            error: detail,
            nowUnixMs: timestamp
        )
        guard let todo else { return }
        var currentTodo = try await store.agentTodo(
            ownerUserID: ownerUserID,
            agentID: delivery.targetAgentID,
            todoID: todo.id
        )
        if currentTodo?.status == .inProgress {
            do {
                currentTodo = try await store.updateAgentTodo(
                    ownerUserID: ownerUserID,
                    agentID: delivery.targetAgentID,
                    todoID: todo.id,
                    update: .init(status: .blocked, blockedReason: detail),
                    nowUnixMs: timestamp
                )
            } catch AgentGroupChatError.conflict {
                // A concurrent manager cancellation is authoritative. Re-read the terminal
                // state below and emit only the idempotent status wake-up it still needs.
                currentTodo = try await store.agentTodo(
                    ownerUserID: ownerUserID,
                    agentID: delivery.targetAgentID,
                    todoID: todo.id
                )
            }
        }
        if todo.status == .inProgress, currentTodo?.status == .blocked {
            _ = try await store.appendAgentTodoProgress(
                ownerUserID: ownerUserID,
                agentID: delivery.targetAgentID,
                todoID: todo.id,
                kind: .blocked,
                runID: runID,
                stage: stage,
                detail: detail,
                assetUpdateSuggestions: [],
                nowUnixMs: timestamp
            )
        }
        guard let terminalTodo = currentTodo,
              [.blocked, .completed, .cancelled].contains(terminalTodo.status) else { return }
        _ = try await store.enqueueAgentTodoStatus(
            ownerUserID: ownerUserID,
            agentID: delivery.targetAgentID,
            todoID: todo.id,
            excludingAgentID: nil,
            nowUnixMs: timestamp
        )
    }
}
