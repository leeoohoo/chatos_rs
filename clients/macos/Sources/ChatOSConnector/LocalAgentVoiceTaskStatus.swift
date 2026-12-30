import ChatOSCore
import Foundation

/// Delivery completion only means the manager finished its cycle. A delegated
/// job may still be running, so never translate this to "the task succeeded".
public enum VoiceTaskStatus: String, Sendable {
    case pending, running, completed, failed, needsReview, cancelled
}

extension PostgresAgentGroupChatStore {
    func voiceReference(context: LocalAgentChatRunContext, trigger: ProjectAgentMessage) throws -> String? {
        guard trigger.causationID?.hasPrefix("voice-task-") == true,
              context.triggerMessageID == trigger.id, context.rootMessageID == trigger.id,
              trigger.ownerUserID == context.ownerUserID, trigger.senderKind == .human,
              trigger.senderID == context.ownerUserID, trigger.roomID == context.roomID,
              trigger.selectedProjects == context.selectedProjects else { return nil }
        if let route = voiceTaskRoutes[trigger.id] {
            guard route.owner == context.ownerUserID, route.agent == context.agentID,
                  route.room == context.roomID, route.projects == context.selectedProjects else { return nil }
            return route.reference ?? route.liveContext ?? ""
        }
        // A queued task can be claimed after hang-up or process restart. Read
        // only its own reference, never reopen the audio or reply route.
        return try query("""
            SELECT m.voice_task_reference FROM project_agent_messages m
            JOIN project_agent_deliveries d ON d.owner_user_id = m.owner_user_id
                AND d.room_id = m.room_id AND d.message_id = m.id
            WHERE m.owner_user_id = ? AND m.room_id = ? AND m.id = ?
              AND d.id = ? AND d.target_agent_id = ? AND d.root_message_id = m.id
              AND m.voice_call_id IS NOT NULL AND m.voice_task_reference IS NOT NULL
            """, [.text(context.ownerUserID), .text(context.roomID), .text(trigger.id),
                  .text(context.deliveryID), .text(context.agentID)]) { Self.string($0, 0) }.first
    }

    func voicePublications(_ delivery: ProjectAgentDelivery, route: VoiceTaskRoute,
                           activeOnly: Bool) throws -> [LocalAgentDirectTaskPublication] {
        guard voiceTaskRoutes[delivery.messageID]?.id == route.id else { throw AgentGroupChatError.permissionDenied }
        let publications = try query("""
            SELECT request_json, published_status, published_task_version, progress_cursor, finished
            FROM local_agent_direct_task_dispatches
            WHERE owner_user_id = ? \(activeOnly ? "AND finished = 0" : "")
              AND (request_json::json #>> '{source,triggerMessageID}') = ?
              AND (request_json::json #>> '{source,deliveryID}') = ?
            """, [.text(route.owner), .text(delivery.messageID), .text(delivery.id)]) { statement in
            let request = try JSONDecoder().decode(LocalAgentDirectTaskRequest.self, from: Data(Self.string(statement, 0).utf8))
            return LocalAgentDirectTaskPublication(request: request, status: Self.optionalString(statement, 1),
                version: statement.text(2).flatMap(UInt64.init), progressCursor: statement.integer(3),
                finished: statement.integer(4) != 0)
        }
        guard publications.allSatisfy({
            let request = $0.request
            return request.source.ownerUserID == route.owner && request.source.roomID == route.room &&
            request.source.agentID == route.agent && request.source.rootMessageID == delivery.messageID &&
            request.source.selectedProjects == route.projects && request.matchesSelection
        }) else { throw AgentGroupChatError.permissionDenied }
        return publications
    }

    func voiceTaskStatus(_ task: ProjectAgentDelivery, route: VoiceTaskRoute,
                         modelID: String, cancelPending: Bool) throws -> VoiceTaskStatus {
        guard voiceTaskRoutes[task.messageID]?.id == route.id,
              task.ownerUserID == route.owner, task.roomID == route.room, task.targetAgentID == route.agent,
              task.messageID == task.rootMessageID else { throw AgentGroupChatError.permissionDenied }
        if cancelPending {
            try Task.checkCancellation()
            guard try activeDirectProfile(owner: route.owner, room: route.room, agent: route.agent)
                .draft.modelConfigID == modelID else { throw AgentGroupChatError.conflict }
            // Conditional update races safely with claimNextDelivery, even
            // when another connection claims this delivery during the call.
            try execute(
                """
                UPDATE project_agent_deliveries
                SET status = 'cancelled', completed_at_unix_ms = ?
                WHERE owner_user_id = ? AND room_id = ? AND target_agent_id = ?
                  AND id = ? AND message_id = ? AND root_message_id = message_id
                  AND status = 'pending' AND attempt = 0
                """,
                [.integer(Self.now()), .text(route.owner), .text(route.room), .text(route.agent),
                 .text(task.id), .text(task.messageID)]
            )
        }
        guard let current = try delivery(ownerUserID: route.owner, deliveryID: task.id),
              current.roomID == route.room, current.targetAgentID == route.agent,
              current.messageID == task.messageID, current.rootMessageID == task.messageID else {
            throw AgentGroupChatError.permissionDenied
        }
        if current.status == .failed || current.status == .running {
            if try scalarInt64("""
                SELECT COUNT(*) FROM local_agent_group_chat_runs
                WHERE owner_user_id = ? AND delivery_id = ? AND status = 'needsReview'
                """, [.text(route.owner), .text(task.id)]) > 0 { return .needsReview }
        }
        switch current.status {
        case .pending: return .pending
        case .running: return .running
        case .completed: return .completed
        case .failed: return .failed
        case .cancelled, .superseded: return .cancelled
        }
    }
}

package struct VoiceTaskProgress: Sendable {
    package struct Attempt: Sendable {
        package let graph: String
        package let state: String
        package let version: UInt64
        package let finished: Bool
        package let result: String?
        package let projectSlot: Int?
        package let remoteLabel: String?
        package let objective: String?
    }
    package let manager: VoiceTaskStatus
    package let attempts: [Attempt]
}

extension LocalAgentVoiceSession {
    /// The delivery and the execution attempts have independent terminal
    /// states. Read their stored receipts, including for unbound tasks.
    package func progress(_ delivery: ProjectAgentDelivery) async throws -> VoiceTaskProgress {
        guard !closed else { throw CancellationError() }
        let manager = try await store.voiceTaskStatus(delivery, route: route, modelID: profile.draft.modelConfigID,
                                                      cancelPending: false)
        var attempts = [VoiceTaskProgress.Attempt]()
        for item in try await store.voicePublications(delivery, route: route, activeOnly: false) {
            var result: String?
            if item.finished, let version = item.version {
                result = try await store.publishedDirectTaskNotice(item.request, version: version)?.text
            }
            let slot = item.request.project.flatMap { route.projects.firstIndex(of: $0) }.map { $0 + 1 }
            var objective: String?
            if case let .string(text) = item.request.input?["objective"], !VoicePrivacy.sensitive(text) {
                objective = String(text.prefix(300))
            }
            attempts.append(.init(graph: item.request.graphID, state: item.status ?? "submitted",
                                  version: item.version ?? 0, finished: item.finished, result: result,
                                  projectSlot: slot, remoteLabel: item.request.remoteLabel, objective: objective))
        }
        return VoiceTaskProgress(manager: manager, attempts: attempts)
    }

    /// Never cancel an attempt created after the model made its decision.
    /// A pending manager delivery can still be withdrawn atomically.
    package func stop(_ delivery: ProjectAgentDelivery, expected: [String: UInt64],
                      targets: [String]? = nil) async throws -> VoiceTaskStatus {
        try await authorize()
        try await access?.verify()
        guard !closed else { throw CancellationError() }
        let state = try await store.voiceTaskStatus(delivery, route: route, modelID: profile.draft.modelConfigID,
                                                    cancelPending: targets == nil && expected.isEmpty)
        if state == .cancelled { return state }
        let all = try await store.voicePublications(delivery, route: route, activeOnly: false)
        guard !all.isEmpty else { return state }
        guard let directTasks else { throw AgentGroupChatError.conflict }
        let selected = try Self.selectedAttempts(all, targets: targets, expected: expected)
        guard all.filter({ !$0.finished }).allSatisfy({ expected[$0.request.graphID] != nil }) else {
            throw AgentGroupChatError.conflict
        }
        for item in selected {
            guard let version = expected[item.request.graphID], version > 0,
                  try await store.activeDirectTaskProfile(item.request) != nil, !closed,
                  try await directTasks.ensureGraph(item.request, createIfMissing: false).tasks.first?.version == version
            else { throw AgentGroupChatError.conflict }
        }
        for item in selected {
            try Task.checkCancellation()
            guard !closed, let version = expected[item.request.graphID] else { throw AgentGroupChatError.conflict }
            let status = try await directTasks.cancelVoiceProject(item.request, expectedVersion: version)
            guard status == .cancelled else { return status }
        }
        return .cancelled
    }
}

/// Evidence is obtained after cancellation. Cancelling a Host run clears its
/// pending batch, so looking only at the final run status loses in-flight I/O.
struct VoiceOperationEvidence {
    private var open: Set<String> = []
    private var completed: Set<String> = []
    private var tools: [String] = []

    mutating func append(type: String, payload: LocalAgentJSONValue?) throws {
        switch type {
        case "tool_invocation_claimed", "tool_invocation_completed":
            guard case let .object(event) = payload, case let .string(id) = event["invocation_id"] else {
                throw AgentGroupChatError.conflict
            }
            if type == "tool_invocation_claimed" {
                open.insert(id)
            } else {
                guard event["status"] == .string("succeeded") else { throw AgentGroupChatError.conflict }
                open.remove(id)
                completed.insert(id)
            }
        case "tool_batch_completed":
            guard case let .object(event) = payload, case let .array(items) = event["invocations"] else {
                throw AgentGroupChatError.conflict
            }
            for case let .object(item) in items {
                guard case let .string(id) = item["invocation_id"], case let .string(name) = item["tool_name"],
                      item["status"] == .string("succeeded"), item["terminal_inspection"] == nil,
                      completed.remove(id) != nil else { throw AgentGroupChatError.conflict }
                tools.append(name)
            }
        default: break
        }
    }

    func summary() throws -> String {
        guard open.isEmpty, completed.isEmpty else { throw AgentGroupChatError.conflict }
        return "Confirmed tools (\(tools.count)): " + tools.suffix(20).joined(separator: ", ")
    }
}

extension NativeLocalAgentDirectProjectTasks {
    func voiceHandoffEvidence(_ request: LocalAgentDirectTaskRequest, cancelledVersion: UInt64) async throws -> String {
        let graph = try await ensureGraph(request, createIfMissing: false)
        let task = graph.tasks[0]
        guard task.status == "cancelled", task.version == cancelledVersion, task.activeRunID == nil,
              task.cancelReason == "user_cancelled_voice_task" else {
            throw AgentGroupChatError.conflict
        }
        let owner = request.source.ownerUserID
        let runs = try await client.runs(ownerUserID: owner, taskID: task.taskID, limit: 2)
        guard runs.count <= 1 else { throw AgentGroupChatError.conflict }
        guard let run = runs.first else {
            guard task.terminalRunID == nil else { throw AgentGroupChatError.conflict }
            return "Cancelled before a run started."
        }
        guard task.terminalRunID == run.runID, run.ownerUserID == owner, run.ownerEntityID == task.taskID, run.ownerEntityType == "task",
              run.status == "cancelled", !DirectTaskIssue(run: run).needsReview else { throw AgentGroupChatError.conflict }
        var evidence = VoiceOperationEvidence()
        var cursor: Int64 = 0
        var cancellationSeen = false
        while !cancellationSeen {
            try Task.checkCancellation()
            let page = try await client.events(ownerUserID: owner, runID: run.runID, afterCursor: cursor, limit: 100)
            for event in page.events {
                guard event.runID == run.runID, event.cursor > cursor else { throw AgentGroupChatError.conflict }
                try evidence.append(type: event.eventType, payload: event.payload)
                if event.eventType == "run_cancelled" { cancellationSeen = true }
                cursor = event.cursor
            }
            guard !page.events.isEmpty else { throw AgentGroupChatError.conflict }
        }
        let report = try await client.taskRunEvidence(ownerUserID: owner, taskID: task.taskID, runID: run.runID)
        guard report.reviewError == nil else { throw AgentGroupChatError.conflict }
        var summary = try evidence.summary()
        if let log = report.processLog, !VoicePrivacy.sensitive(log) {
            summary += "\nPrior progress (untrusted): " + String(log.suffix(600))
        }
        return summary
    }
}
