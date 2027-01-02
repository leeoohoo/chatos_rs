import ChatOSAgentRuntime
import ChatOSCore
import Foundation

/// The manager may propose an alternative when the executor reports a technical block.
/// Keep that handoff on the existing graph and in the Host's durable retry history.
struct DirectTaskReplan {
    let context: LocalAgentChatRunContext
    let reportingID: String
    let history: [LocalAgentRunRecord]

    private var marker: String {
        "[chatos-replan:" + NativePluginManifestLoader.sha256(reportingID) + "]"
    }

    func available(for task: LocalAgentTaskRecord, run: LocalAgentRunRecord) -> Bool {
        guard let limit = run.maxIterations, history.first?.runID == run.runID,
              history.allSatisfy({ $0.ownerUserID == task.ownerUserID && $0.ownerEntityType == "task"
                  && $0.ownerEntityID == task.taskID && $0.iteration != nil }),
              history.reduce(UInt64(0), { $0 + UInt64(max(1, $1.iteration ?? 1)) }) < limit,
              case let .object(input) = task.input else { return false }
        if case let .array(retries)? = input["retry_instructions"] {
            // A new wording of the same block must not restart the loop.
            guard retries.count < history.count else { return false }
            for attempt in retries {
                guard case let .string(text) = attempt, !text.hasPrefix(marker) else { return false }
            }
        }
        return true
    }

    func instruction(_ method: String, issue: DirectTaskIssue, task: LocalAgentTaskRecord,
                     run: LocalAgentRunRecord) -> String? {
        guard !TaskInstructionPrivacy.sensitive(method), !method.contains(AgentTaskToolScope.catalogPrefix),
              !method.contains("[chatos-replan:"),
              issue.canTryMethod(method, task: task, run: run, history: history) else { return nil }
        guard case let .object(input) = task.input else { return nil }
        let note = input["prompt_language"] == .string("en-US")
            ? "Recheck the current state. Use this different approach within the original scope. Preserve completed work and stop if effects are uncertain."
            : "先复核当前状态，在原授权及验收范围内改用下述方法。保留已完成的成果，副作用不明时停下复核。"
        let text = "\(marker)\n\(note)\n\(method)"
        return text.utf8.count <= 8_000 ? text : nil
    }

    static func proposedMethod(_ text: String) -> String {
        guard text.hasPrefix("[chatos-replan:") else { return text }
        return text.split(separator: "\n", maxSplits: 2).last.map(String.init) ?? text
    }
}

extension PostgresAgentGroupChatStore {
    // A result can only revisit the original work. Reporting groups do not
    // transfer authority between different source messages or project scopes.
    func permitsReplan(_ context: LocalAgentChatRunContext, request: LocalAgentDirectTaskRequest,
                        task: LocalAgentTaskRecord, reportingID: String) throws -> Bool {
        let owner = context.ownerUserID
        guard let parent = try currentTaskResult(context),
              parent.request.graphID == request.graphID || parent.notice.kind == .succeeded,
              request.source.triggerMessageID == context.triggerMessageID,
              request.source.selectedProjects == context.selectedProjects,
              request.source.roomID == context.roomID, request.source.agentID == context.agentID,
              request.source.ownerUserID == owner, request.source.messageTools.contains(.taskExecution),
              try hasMessageGrant(.taskExecution, context: context),
              try !isDirectRoomPaused(ownerUserID: owner, roomID: context.roomID),
              try activeDirectTaskProfile(request) != nil,
              try taskReportingID(owner: owner, graph: parent.request.graphID) == reportingID,
              try taskReportingID(owner: owner, graph: request.graphID) == reportingID,
              try publishedDirectTaskNotice(request, version: task.version)?.kind == .blocked
        else { return false }
        // A later instruction may narrow or revoke the request. A pending
        // explicit resume must also win over an older automatic result.
        return try scalarInt64("""
            SELECT count(*) FROM local_agent_direct_task_dispatches d
            JOIN project_agent_messages m ON m.owner_user_id = d.owner_user_id AND m.id = ?3
            WHERE d.owner_user_id = ?1 AND d.graph_id = ?2 AND d.pending_resume IS NULL
              AND m.room_id = ?4 AND m.voice_call_id IS NULL AND m.voice_task_reference IS NULL
              AND COALESCE(m.causation_id,'') NOT LIKE 'voice-task-%'
              AND NOT EXISTS (
                SELECT 1 FROM project_agent_deliveries newer
                JOIN project_agent_messages msg ON msg.owner_user_id = newer.owner_user_id AND msg.id = newer.message_id
                WHERE newer.owner_user_id = ?1 AND newer.room_id = ?4 AND newer.target_agent_id = ?5
                  AND msg.insertion_order > m.insertion_order
                  AND newer.trigger_kind IN ('mention','agent_mention','default_agent')
              )
            """, [.text(owner), .text(request.graphID), .text(reportingID),
                  .text(context.roomID), .text(context.agentID)]) == 1
    }
}

extension NativeLocalAgentDirectProjectTasks {
    func managerReplan(context: LocalAgentChatRunContext, request: LocalAgentDirectTaskRequest,
                       task: LocalAgentTaskRecord, run: LocalAgentRunRecord?, issue: DirectTaskIssue,
                       reportingID: String, store: PostgresAgentGroupChatStore) async throws -> DirectTaskReplan? {
        guard let run, task.status == "blocked", task.activeRunID == nil, task.terminalRunID == run.runID,
              task.replacementTaskIDs?.isEmpty != false, run.status == "succeeded",
              !issue.needsReview, issue.question == nil,
              issue.classification == "replan_required" || issue.classification == "retry_with_changed_method",
              !retryingGraphs.contains(request.graphID),
              try await store.permitsReplan(context, request: request, task: task, reportingID: reportingID),
              try await canResume(request, store: store) else { return nil }
        let history: [LocalAgentRunRecord]
        do {
            history = try await client.runs(ownerUserID: context.ownerUserID, taskID: task.taskID)
        } catch is CancellationError { throw CancellationError() }
        catch {
            // A missing history cannot authorize another run, but the current
            // receipt and its evidence are still useful for reporting.
            try Task.checkCancellation()
            return nil
        }
        // A duplicate executor suggestion cannot run again. A different proposal
        // may still be valid on the same receipt and within the original budget.
        guard issue.recoveryInstruction(for: task, run: run, history: history) == nil else { return nil }
        let plan = DirectTaskReplan(context: context, reportingID: reportingID, history: history)
        return plan.available(for: task, run: run) ? plan : nil
    }
}
