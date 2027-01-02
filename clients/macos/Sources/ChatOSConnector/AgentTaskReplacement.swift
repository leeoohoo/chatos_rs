import ChatOSAgentRuntime
import ChatOSCore
import Foundation

/// A blocked attempt has ended, but the Host can still cancel its workflow.
enum AgentTaskState {
    static func active(_ status: String?) -> Bool {
        status == "pending" || status == "ready" || status == "running"
    }
    static func cancellable(_ status: String?, version: UInt64?) -> Bool {
        (version ?? 0) > 0 && (active(status) || status == "blocked")
    }
    static func ended(_ status: String?) -> Bool {
        status == "succeeded" || status == "cancelled" || allowsRetry(status)
    }
    static func allowsRetry(_ status: String?) -> Bool { status == "blocked" || status == "failed" }
}

extension LocalAgentTaskRecord {
    var directCancellable: Bool { AgentTaskState.cancellable(status, version: version) }
}

struct DirectTaskDecisionError: Error {
    let message: String
    init(_ message: String) { self.message = message }
}

struct DirectTaskDecisions {
    var replace: [String: UInt64] = [:]
    let keep: Set<String>

    // A result wake already keeps every other task. Normalize this no-op
    // before computing the call identity so retries cannot create duplicates.
    static func resultArguments(_ arguments: [String: Any]) throws -> [String: Any] {
        let decisions = try Self(arguments)
        guard decisions.replace.isEmpty else {
            throw DirectTaskDecisionError("任务回执不能替换其他任务。续办时会保留原有任务。")
        }
        var normalized = arguments
        normalized.removeValue(forKey: "keep_task_refs")
        return normalized
    }

    init(_ arguments: [String: Any]) throws {
        let refs = try LocalAgentChatToolProvider.optionalStringArray(arguments, key: "keep_task_refs")
        let targets = try LocalAgentChatToolProvider.optionalObjectArray(arguments, key: "replaces")
        let invalid = DirectTaskDecisionError("请使用查询到的 task_ref 和 version，每个任务只能选择替换或保留一次。")
        keep = Set(refs)
        guard keep.count == refs.count, targets.count <= 50,
              !targets.isEmpty || arguments["replaces"] == nil,
              !keep.isEmpty || arguments["keep_task_refs"] == nil else { throw invalid }
        for item in targets {
            guard Set(item.keys) == ["task_ref", "version"], let ref = item["task_ref"] as? String,
                  !keep.contains(ref), replace[ref] == nil,
                  let version = try LocalAgentChatToolProvider.optionalInteger(item, key: "version"),
                  version > 0, Double(exactly: version) != nil else { throw invalid }
            replace[ref] = UInt64(version)
        }
    }
}

/// Compare resolved execution scopes, never a claim of "read-only" in the title.
/// This only determines whether an earlier task needs an explicit decision.
/// The Host remains responsible for execution locks.
struct DirectTaskAccess {
    private let scoped: Bool
    private let projectReadOnly: Bool
    private let remote: String?

    init(project: ProjectAgentMessageProject?, computer: Bool, kinds: Set<String>, remote: String?) {
        self.remote = remote
        scoped = project != nil && !computer && kinds.contains("CodeMaintainerRead")
            && kinds.isSubset(of: ["CodeMaintainerRead", "CodeMaintainerWrite", "TerminalController", "RemoteConnectionController"])
            && kinds.contains("RemoteConnectionController") == (remote != nil)
            && (remote == nil || kinds.contains("TerminalController"))
        projectReadOnly = !kinds.contains("CodeMaintainerWrite")
    }

    func independent(of prior: DirectTaskAccess) -> Bool {
        guard scoped, prior.scoped, remote == nil || remote != prior.remote else { return false }
        return projectReadOnly || prior.projectReadOnly
    }

    func independent(of request: LocalAgentDirectTaskRequest) -> Bool {
        guard let project = request.project, request.computerFileReadWrite == false,
              let input = request.input, input["owned_paths"] == nil,
              request.matchesRemoteScope(input),
              case let .object(options)? = input["tool_options"], options["requires_execution"] == .bool(true),
              ["external_mcp_config_ids", "plugin_hints", "plugin_release_snapshots"].allSatisfy({
                  options[$0] == nil || options[$0] == .array([])
              }), case let .array(values)? = options["enabled_builtin_kinds"] else { return false }
        let kinds = values.compactMap { if case let .string(name) = $0 { return name }; return nil }
        guard kinds.count == values.count else { return false }
        return independent(of: DirectTaskAccess(project: project, computer: false, kinds: Set(kinds),
                                                 remote: request.remoteTarget?.id))
    }
}

struct DirectReplacement {
    let taskID: String
    let version: UInt64
}

extension PostgresAgentGroupChatStore {
    // Only a later text turn can supersede work. The original
    // message is also attached to result wakes and is not fresh authority.
    func isDirectControlTurn(_ context: LocalAgentChatRunContext) throws -> Bool {
        guard context.messageTools.contains(.tasks),
              let delivery = try delivery(ownerUserID: context.ownerUserID, deliveryID: context.deliveryID),
              [.mention, .defaultAgent, .agentMention].contains(delivery.triggerKind), delivery.status == .running,
              delivery.targetAgentID == context.agentID, delivery.messageID == context.triggerMessageID,
              delivery.roomID == context.roomID else { return false }
        return try scalarInt64("""
            SELECT count(*) FROM project_agent_messages WHERE owner_user_id = ? AND room_id = ? AND id = ?
              AND voice_call_id IS NULL
              AND voice_task_reference IS NULL AND COALESCE(causation_id, '') NOT LIKE 'voice-task-%'
            """, [.text(context.ownerUserID), .text(context.roomID), .text(context.triggerMessageID)]) == 1
    }

    func canControlDirectTask(_ request: LocalAgentDirectTaskRequest, from context: LocalAgentChatRunContext) throws -> Bool {
        let source = request.source
        guard source.ownerUserID == context.ownerUserID, source.agentID == context.agentID,
              source.roomID == context.roomID,
              try isDirectControlTurn(context), try canManageAgentTasks(context),
              try activeDirectTaskProfile(request) != nil else { return false }
        return try scalarInt64("""
            SELECT count(*) FROM project_agent_messages old JOIN project_agent_messages newer
              ON newer.owner_user_id = old.owner_user_id AND newer.room_id = old.room_id
            WHERE old.owner_user_id = ? AND old.room_id = ? AND old.id = ? AND newer.id = ?
              AND old.insertion_order < newer.insertion_order AND old.voice_call_id IS NULL
              AND old.voice_task_reference IS NULL AND COALESCE(old.causation_id, '') NOT LIKE 'voice-task-%'
            """, [.text(source.ownerUserID), .text(source.roomID), .text(source.triggerMessageID),
                  .text(context.triggerMessageID)]) == 1
    }

    func discardRejectedDispatch(_ request: LocalAgentDirectTaskRequest) throws {
        try execute("""
            DELETE FROM local_agent_direct_task_dispatches WHERE owner_user_id = ? AND graph_id = ?
              AND published_status IS NULL AND request_json::json->>'signature' = ?
            """, [.text(request.source.ownerUserID), .text(request.graphID), .text(request.signature)])
    }
}

extension NativeLocalAgentDirectProjectTasks {
    func replacementTargets(
        _ decisions: DirectTaskDecisions, context: LocalAgentChatRunContext, project: ProjectAgentMessageProject?,
        access: DirectTaskAccess, store: PostgresAgentGroupChatStore
    ) async throws -> [DirectReplacement] {
        let stale = DirectTaskDecisionError("旧任务不在本次可替换范围或版本已变化。请用 agent_project_get_task 重新核对。")
        guard try await store.isDirectControlTurn(context) else {
            guard decisions.replace.isEmpty, decisions.keep.isEmpty else { throw stale }
            return []
        }
        let requests = try await store.directTaskRequests(
            ownerUserID: context.ownerUserID, agentID: context.agentID, includeHistory: false
        ).filter { request, _ in
            request.source.roomID == context.roomID && request.project?.id == project?.id
                && request.source.triggerMessageID != context.triggerMessageID
        }
        var pending = decisions.replace
        var keep = decisions.keep
        var unresolved: [String] = []
        var active: [String] = []
        var targets: [DirectReplacement] = []
        for (request, _) in requests {
            try Task.checkCancellation()
            guard try await store.canControlDirectTask(request, from: context) else { continue }
            if pending[request.graphID] == nil, !keep.contains(request.graphID) {
                // A resumed graph already belongs to the current instruction.
                // Only explicit replacements can cancel it, with a live version.
                let continued = try await store.taskReportingID(owner: context.ownerUserID, graph: request.graphID)
                    == context.triggerMessageID
                if continued || access.independent(of: request) { continue }
            }
            let task: LocalAgentTaskRecord
            do {
                task = try await ensureGraph(request, createIfMissing: false).tasks[0]
            } catch NativeLocalAgentHostError.hostError("not_found", _, _) {
                throw DirectTaskDecisionError("尚未核实旧任务 \(request.graphID) 的状态，请查询后再派发。")
            }
            guard AgentTaskState.active(task.status) else { continue }
            active.append(request.graphID)
            if let version = pending.removeValue(forKey: request.graphID) {
                guard version == task.version else { throw stale }
                targets.append(.init(taskID: request.taskID, version: version))
            } else if keep.remove(request.graphID) == nil {
                let title = VoicePrivacy.sensitive(task.title) ? "" : String(task.title.prefix(120))
                unresolved.append("\(request.graphID) version=\(task.version) \(task.status) \(title)")
            }
        }
        guard pending.isEmpty else { throw stale }
        if !keep.isEmpty {
            let eligible = active.sorted().joined(separator: ", ")
            throw DirectTaskDecisionError("未派发。keep_task_refs 仅限当前会话、目标项目下更早消息的 pending、ready 或 running 任务。排除 blocked 和已结束任务。当前可选引用 [\(eligible)]。逐项核对，保留独立任务。")
        }
        if !unresolved.isEmpty {
            throw DirectTaskDecisionError("""
                未派发。请用 agent_project_get_task 核实下列旧任务。按最新用户要求在 replaces 中传入冲突任务的 task_ref 和 version，\
                只在 keep_task_refs 中列出下列任务中需要保留的引用。仅查进度时不要派发。
                \(unresolved.prefix(12).joined(separator: "\n"))
                """)
        }
        return targets
    }

    func submitDirectTask(
        _ request: LocalAgentDirectTaskRequest, store: PostgresAgentGroupChatStore
    ) async throws -> AgentToolOutcome {
        let graph: LocalAgentTaskGraph
        do {
            graph = try await ensureGraph(request)
        } catch let error as DirectTaskDecisionError {
            return .failure(error.message)
        } catch AgentGroupChatError.conflict {
            return .failure("旧任务状态已改变，未确认替换。请用 agent_project_get_task 重新核对。")
        }
        await wakeWorker()
        var facts = taskFacts(request, task: graph.tasks[0], context: request.source)
        if case let .array(ids)? = request.input?["supersedes_task_ids"] {
            var cancelled: [LocalAgentJSONValue] = []
            do {
                for id in ids {
                    guard case let .string(value) = id, value.hasPrefix("agent-direct-task-") else {
                        throw NativeLocalAgentHostError.invalidResponse
                    }
                    let ref = "agent-direct-graph-" + value.dropFirst("agent-direct-task-".count)
                    guard let old = try await store.directTaskRequest(ownerUserID: request.source.ownerUserID, graphID: ref),
                          old.taskID == value, old.source.ownerUserID == request.source.ownerUserID,
                          old.source.agentID == request.source.agentID, old.source.roomID == request.source.roomID,
                          old.project?.id == request.project?.id else { throw AgentGroupChatError.permissionDenied }
                    let task = try await confirmCancellation(old, successor: request.taskID, store: store)
                    cancelled.append(.object(["task_ref": .string(ref), "status": .string(task.status),
                                              "version": .number(Double(task.version))]))
                }
                facts["verified_cancellations"] = .array(cancelled)
            } catch is CancellationError { throw CancellationError() }
            catch {
                facts["instruction"] = .string("新任务已提交。旧任务取消状态尚未全部核实，先逐项查询，不要重复派发或声称已停止。")
            }
        }
        return try LocalAgentChatToolProvider.outcome(facts)
    }
}
