import ChatOSAgentRuntime
import ChatOSCore
import Foundation
import OSLog

struct LocalAgentDirectTaskRequest: Codable, Sendable, Equatable {
    let graphID: String
    let source: LocalAgentChatRunContext
    let project: ProjectAgentMessageProject?
    // Only the app can record this ceiling. Missing on earlier receipts means workspace only.
    let computerFileReadWrite: Bool?
    let signature: String
    let command: LocalAgentJSONValue
    var remoteTarget: DirectTaskRemoteTarget? = nil
    // Preserve the verified user label across repeated follow-ups, without
    // exposing a connection ID, host aliases or credentials to the manager.
    var remoteLabel: String? = nil
}

public struct LocalAgentDirectTaskActivity: Identifiable, Equatable, Sendable {
    public let id: String
    public let roomID: String
    public let sourceMessageID: String
    public let projectName: String
    public let title: String
    public let taskStatus: String?
    public let runStatus: String?
    public let activity: PetActivity?

    public var isTerminal: Bool { Self.isTerminal(taskStatus) }

    static func isTerminal(_ status: String?) -> Bool {
        status.map { ["succeeded", "failed", "cancelled", "blocked"].contains($0) } ?? false
    }
}

struct LocalAgentDirectTaskPublication: Sendable {
    let request: LocalAgentDirectTaskRequest
    let status: String?
    let version: UInt64?
    let progressCursor: Int64
    let finished: Bool
}

extension PostgresAgentGroupChatStore {
    func saveDirectTaskRequest(_ request: LocalAgentDirectTaskRequest) throws {
        let json = String(decoding: try JSONEncoder().encode(request), as: UTF8.self)
        try execute("""
            INSERT INTO local_agent_direct_task_dispatches(owner_user_id, graph_id, request_json)
            VALUES (?, ?, ?)
            ON CONFLICT DO NOTHING
            """, [.text(request.source.ownerUserID), .text(request.graphID), .text(json)])
    }

    func directTaskRequest(ownerUserID: String, graphID: String) throws -> LocalAgentDirectTaskRequest? {
        try query("""
            SELECT request_json FROM local_agent_direct_task_dispatches WHERE owner_user_id = ? AND graph_id = ?
            """, [.text(ownerUserID), .text(graphID)]) { statement in
            try JSONDecoder().decode(LocalAgentDirectTaskRequest.self, from: Data(Self.string(statement, 0).utf8))
        }.first
    }

    func directTaskWasPublished(owner: String, graphID: String) throws -> Bool {
        try scalarInt64("""
            SELECT count(*) FROM local_agent_direct_task_dispatches
            WHERE owner_user_id = ? AND graph_id = ? AND published_status IS NOT NULL
            """, [.text(owner), .text(graphID)]) != 0
    }

    func directTaskRequests(ownerUserID: String, agentID: String) throws -> [(LocalAgentDirectTaskRequest, Bool)] {
        try query("""
            SELECT dispatch.request_json, dispatch.published_status IS NOT NULL
            FROM local_agent_direct_task_dispatches dispatch
            JOIN project_agent_messages message
              ON message.owner_user_id = dispatch.owner_user_id
             AND message.id = (dispatch.request_json::json #>> '{source,triggerMessageID}')
             AND message.room_id = (dispatch.request_json::json #>> '{source,roomID}')
            WHERE dispatch.owner_user_id = ? AND (dispatch.request_json::json #>> '{source,agentID}') = ?
            ORDER BY dispatch.finished ASC, message.created_at_unix_ms DESC, dispatch.graph_id DESC
            LIMIT 30 + (SELECT count(*) FROM local_agent_direct_task_dispatches
                        WHERE owner_user_id = ? AND finished = 0 AND request_json::json #>> '{source,agentID}' = ?)
            """, [.text(ownerUserID), .text(agentID), .text(ownerUserID), .text(agentID)]) { statement in
                let request = try JSONDecoder().decode(
                    LocalAgentDirectTaskRequest.self, from: Data(Self.string(statement, 0).utf8)
                )
                return (request, statement.integer(1) != 0)
            }
    }

    func pendingDirectTasks(
        ownerUserID: String, includeFinished: Bool = false, changedGraphIDs: Set<String> = []
    ) throws -> [LocalAgentDirectTaskPublication] {
        // Keep the common polling predicate identical to the partial index.
        var sql = """
            SELECT request_json, published_status, published_task_version, progress_cursor, finished
            FROM local_agent_direct_task_dispatches
            WHERE owner_user_id = ?
            """
        var values: [Value] = [.text(ownerUserID)]
        if !includeFinished {
            if changedGraphIDs.isEmpty {
                sql += " AND finished = 0"
            } else {
                sql += " AND (finished = 0 OR graph_id IN (SELECT value FROM json_array_elements_text(?::json)))"
                values.append(.text(try encodeStrings(changedGraphIDs.sorted())))
            }
        }
        return try query(sql + " ORDER BY graph_id", values) { statement in
            let request = try JSONDecoder().decode(LocalAgentDirectTaskRequest.self, from: Data(Self.string(statement, 0).utf8))
            let rawVersion = statement.text(2) == nil ? nil : statement.integer(2)
            return .init(
                request: request, status: Self.optionalString(statement, 1),
                version: rawVersion.flatMap(UInt64.init(exactly:)),
                progressCursor: statement.integer(3),
                finished: statement.integer(4) != 0
            )
        }
    }

    func advanceDirectTaskProgress(ownerUserID: String, graphID: String, cursor: Int64) throws {
        try execute("""
            UPDATE local_agent_direct_task_dispatches SET progress_cursor = GREATEST(progress_cursor, ?)
            WHERE owner_user_id = ? AND graph_id = ?
            """, [.integer(cursor), .text(ownerUserID), .text(graphID)])
    }

    func recordDirectTaskPublication(
        ownerUserID: String, graphID: String, status: String, version: UInt64, finished: Bool
    ) throws {
        let version = Int64(clamping: version)
        try execute("""
            WITH advanced AS (
                UPDATE local_agent_direct_task_dispatches
                SET published_status = ?, published_task_version = ?, finished = ?
                WHERE owner_user_id = ? AND graph_id = ?
                  AND (published_task_version IS NULL OR published_task_version <= ?)
                RETURNING owner_user_id, graph_id, published_task_version
            )
            UPDATE project_agent_deliveries AS wake
            SET status = 'cancelled', completed_at_unix_ms = ?
            FROM advanced AS d
            WHERE wake.owner_user_id = d.owner_user_id AND wake.status = 'pending'
              AND wake.trigger_kind = 'direct_task_result'
              AND starts_with(wake.deduplication_key, 'direct-task-result:' || d.graph_id || ':')
              AND wake.deduplication_key <> 'direct-task-result:' || d.graph_id || ':' || d.published_task_version
            """, [.text(status), .integer(version), .integer(finished ? 1 : 0),
                  .text(ownerUserID), .text(graphID), .integer(version), .integer(Self.now())])
    }
}

/// The team-chat database keeps the durable source and delivery intent. The Host keeps the Task,
/// execution state, locks and outcomes. The stable graph and publication IDs bridge the stores.
public actor NativeLocalAgentDirectProjectTasks {
    private static let logger = Logger(subsystem: "com.chatos.swift-client", category: "DirectProjectTasks")
    let client: NativeLocalAgentTaskClient
    let remoteClient: NativeLocalAgentRemoteConnectionClient
    private let controls: NativeLocalAgentControlPlaneClient
    private let conversations: NativeLocalAgentProjectConversationService
    let projectService: NativeLocalProjectsService
    let connector: NativeLocalConnectorService?
    let groupChat: NativeAgentGroupChatService
    let wakeWorker: @Sendable () async -> Void
    private struct DrainRequest {
        var includeFinished = false
        var changedRunIDs: Set<String> = []

        mutating func merge(_ other: Self) {
            includeFinished = includeFinished || other.includeFinished
            if includeFinished { changedRunIDs.removeAll() }
            else { changedRunIDs.formUnion(other.changedRunIDs) }
        }
    }
    private var drainingOwners: Set<String> = []
    var changingPause: Set<DirectRoomKey> = []
    private var pendingDrains: [String: DrainRequest] = [:]
    private var retryFinishedGraphs: [String: Set<String>] = [:]

    public init(
        host: any LocalAgentHostClientServicing,
        conversations: NativeLocalAgentProjectConversationService,
        projects: NativeLocalProjectsService,
        groupChat: NativeAgentGroupChatService,
        connector: NativeLocalConnectorService? = nil,
        wakeWorker: @escaping @Sendable () async -> Void
    ) {
        client = .init(host: host)
        remoteClient = .init(host: host)
        controls = .init(host: host)
        self.conversations = conversations
        projectService = projects
        self.connector = connector
        self.groupChat = groupChat
        self.wakeWorker = wakeWorker
    }

    public func start(
        context: LocalAgentChatRunContext, project: ProjectAgentMessageProject?, call: AgentToolCall
    ) async throws -> AgentToolOutcome {
        let store = try await groupChat.store()
        guard call.name == LocalAgentDirectProjectTools.startTaskName, context.lane == .manager,
              let selection = context.selectedProjects,
              selection.isEmpty ? project == nil : project.map(selection.contains) == true,
              let run = try await store.run(ownerUserID: context.ownerUserID, deliveryID: context.deliveryID),
              run.context == context,
              let delivery = try await store.delivery(ownerUserID: context.ownerUserID, deliveryID: context.deliveryID),
              delivery.status == .running, delivery.targetAgentID == context.agentID,
              delivery.roomID == context.roomID, delivery.messageID == context.triggerMessageID,
              let trigger = try await store.message(
                ownerUserID: context.ownerUserID, roomID: context.roomID, messageID: context.triggerMessageID
              ), trigger.senderKind == .human, trigger.senderID == context.ownerUserID,
              trigger.selectedProjects == selection else {
            return .failure("任务范围与当前私聊消息不匹配。")
        }

        let key = NativePluginManifestLoader.sha256(context.runID + "\n" + call.id)
        let graphID = "agent-direct-graph-\(key)"
        let signature = NativePluginManifestLoader.sha256((project?.id ?? "") + "\n" + call.arguments)
        if let saved = try await store.directTaskRequest(ownerUserID: context.ownerUserID, graphID: graphID) {
            guard saved.source == context, saved.project == project, saved.signature == signature else {
                return .failure("同一次工具调用不能更换任务或项目。")
            }
            // Replaying an acknowledged tool call is a read, even if the Host
            // has since pruned the graph. Never create another execution.
            if try await store.directTaskWasPublished(owner: context.ownerUserID, graphID: graphID) {
                return .init("该任务已提交过。请用 agent_project_get_task 查询最新状态。\n任务编号：\(graphID)")
            }
            _ = try await ensureGraph(saved)
            await wakeWorker()
            return taskReceipt(saved)
        }

        let arguments = try LocalAgentChatToolProvider.arguments(call)
        let title = try LocalAgentChatToolProvider.requiredString(arguments, key: "title")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let objective = try LocalAgentChatToolProvider.requiredString(arguments, key: "objective")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard (1...160).contains(title.count), (1...8000).contains(objective.count) else {
            return .failure("任务标题或目标为空或过长。")
        }
        let suggestion = try LocalAgentChatToolProvider.optionalString(arguments, key: "suggested_method")?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard suggestion.count <= 2000 else { return .failure("实现建议过长。") }
        let capabilities = try LocalAgentChatToolProvider.optionalStringArray(arguments, key: "capabilities")
        let supported = LocalAgentDirectProjectTools.capabilities(hasProject: project != nil)
        var fields: Set<String> = ["title", "objective", "capabilities", "suggested_method", "remote_target"]
        if project != nil { fields.insert("project_slot") }
        guard capabilities.allSatisfy({ supported[$0] != nil }),
              Set(arguments.keys).isSubset(of: fields) else {
            return .failure("任务请求超出了本轮授权范围。")
        }
        var kinds = Set(capabilities.compactMap { supported[$0] })
        kinds.insert("TerminalController")
        var remoteTarget: DirectTaskRemoteTarget?
        let remoteLabel = try LocalAgentChatToolProvider.optionalString(arguments, key: "remote_target")?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if let label = remoteLabel {
            do {
                let connections = try await remoteClient.list(ownerUserID: context.ownerUserID)
                remoteTarget = try await store.resolveDirectRemoteTarget(
                    label, context: context, trigger: trigger, project: project, connections: connections
                )
                kinds.insert("RemoteConnectionController")
            } catch let error as DirectTaskRemoteTarget.ResolutionError {
                return .failure(error.localizedDescription)
            }
        }
        let conversationID: String
        let computerFileReadWrite: Bool
        if let project {
            computerFileReadWrite = false
            kinds.insert("CodeMaintainerRead")
            let projectContext = try await projectService.pluginContext(ownerUserID: context.ownerUserID, projectID: project.id)
            conversationID = try await conversations.ensureBoundProject(
                ownerUserID: context.ownerUserID, projectID: project.id, name: projectContext.projectName ?? project.name
            )
        } else {
            let grants = try await store.directMessageGrants(context)
            computerFileReadWrite = grants?.contains(LocalAgentPermission.computerFileReadWrite) == true
            conversationID = try await conversations.ensureBoundConversation(
                ownerUserID: context.ownerUserID, binding: .directRoom(context.roomID), name: "Agent"
            )
        }
        let models = try await controls.latestModels(ownerUserID: context.ownerUserID)
        guard let model = models.first(where: { $0.modelConfigRef == run.modelConfigID }) else {
            return .failure("当前 Agent 的模型尚未同步到后台任务运行时。")
        }
        let capability = try await controls.latestCapabilities(ownerUserID: context.ownerUserID, profileKey: "task_execution")
        let taskID = "agent-direct-task-\(key)"
        let toolOptions: LocalAgentJSONValue = .object([
            "requires_execution": .bool(true),
            "enabled_builtin_kinds": .array(kinds.sorted().map(LocalAgentJSONValue.string)),
            // The dispatch payload grants no arbitrary MCP IDs or plugin versions.
            // The live broker resolves authorized plugins against the durable receipt on each call.
            "external_mcp_config_ids": .array([]),
            "plugin_hints": .array([]),
            "plugin_release_snapshots": .array([]),
        ])
        let language = ChatOSLanguage.promptLanguage(for: context.ownerUserID)
        var instructions = AgentWorkPrompt.directTask.text(language)
        if let connector {
            let scope = try await store.taskToolScope(owner: context.ownerUserID, room: context.roomID, agent: context.agentID)
            instructions += await connector.taskCatalogSummary(owner: context.ownerUserID, scope: scope)
        }
        if project == nil {
            instructions += "\n" + (computerFileReadWrite
                ? (language == .english ? "Read and write files on local and external drives as requested." : "已开启整机读写，可按要求读写本机和外接硬盘文件。")
                : (language == .english ? "File operations are limited to this conversation workspace." : "文件操作仅限当前私聊工作目录。"))
        }
        let english = language == .english
        let goal = english ? "Delegated outcome" : "委托目标"
        let hint = english ? "Optional approach, replace as needed" : "可选方法，可按实际情况替换"
        let prompt = [instructions, "\(goal)\n\(objective)", suggestion.isEmpty ? nil : "\(hint)\n\(suggestion)"]
            .compactMap { $0 }.joined(separator: "\n\n")
        var input: [String: LocalAgentJSONValue] = [
            "objective": .string(objective),
            "prompt": .string(prompt),
            "description": .string(objective),
            "prompt_language": .string(language.rawValue),
            "source_user_message": .string(trigger.content),
            "source_conversation_id": .string(conversationID),
            "agent_direct_room_id": .string(context.roomID),
            "agent_direct_message_id": .string(trigger.id),
            "agent_id": .string(context.agentID),
            "acceptance_report_version": .number(1),
            "tool_options": toolOptions,
        ]
        if let project {
            input["project_id"] = .string(project.id)
            input["project_name"] = .string(project.name)
        }
        if let remoteTarget { input["remote_connection_id"] = .string(remoteTarget.id) }
        let command: LocalAgentJSONValue = .object([
            "type": .string("create_direct_project_task_graph"), "owner_user_id": .string(context.ownerUserID),
            "graph_id": .string(graphID), "source_entity_type": .string("agent_direct_message"),
            "source_entity_id": .string(trigger.id),
            "tasks": .array([.object([
                "task_id": .string(taskID), "title": .string(title), "profile_key": .string("task_execution"),
                "model_config_ref": .string(model.modelConfigRef),
                "model_config_revision": .string(model.modelConfigRevision),
                "capability_policy_revision": .string(capability.capabilityPolicyRevision),
                "input": .object(input), "max_iterations": .number(Double(run.policy.maximumModelCalls)),
            ])]),
        ])
        let request = LocalAgentDirectTaskRequest(
            graphID: graphID, source: context, project: project, computerFileReadWrite: computerFileReadWrite,
            signature: signature, command: command, remoteTarget: remoteTarget, remoteLabel: remoteLabel
        )
        try await store.saveDirectTaskRequest(request)
        guard let saved = try await store.directTaskRequest(ownerUserID: context.ownerUserID, graphID: graphID),
              saved.source == context, saved.project == project, saved.signature == signature else {
            return .failure("已有不同内容的任务使用了相同调用 ID。")
        }
        await groupChat.publishChange(.init(
            ownerUserID: context.ownerUserID, roomID: context.roomID, agentID: context.agentID, kind: .roomUpdated
        ))
        _ = try await ensureGraph(saved)
        await wakeWorker()
        return taskReceipt(saved)
    }

    public func activity(ownerUserID: String, agentID: String) async throws -> [LocalAgentDirectTaskActivity] {
        let store = try await groupChat.store()
        let requests = try await store.directTaskRequests(ownerUserID: ownerUserID, agentID: agentID)
        let held = try await store.pausedDirectRoomIDs(ownerUserID: ownerUserID)
        var pausedRooms = Set<String>()
        for id in Set(requests.map { $0.0.source.roomID }).intersection(held) {
            if try await executionState(ownerUserID: ownerUserID, roomID: id, reconcile: false) == .paused {
                pausedRooms.insert(id)
            }
        }
        var activities: [LocalAgentDirectTaskActivity] = []
        for (request, published) in requests {
            try Task.checkCancellation()
            let graph: LocalAgentTaskGraph
            do {
                graph = try await ensureGraph(request, createIfMissing: false)
            } catch NativeLocalAgentHostError.hostError("not_found", _, _) {
                guard !published, case let .object(command) = request.command,
                      case let .array(tasks)? = command["tasks"], case let .object(task)? = tasks.first,
                      case let .string(title)? = task["title"] else { continue }
                activities.append(.init(
                    id: request.graphID, roomID: request.source.roomID, sourceMessageID: request.source.triggerMessageID,
                    projectName: request.displayName, title: title, taskStatus: nil,
                    runStatus: pausedRooms.contains(request.source.roomID) ? "paused" : nil, activity: nil
                ))
                continue
            }
            let task = graph.tasks[0]
            let run: LocalAgentRunRecord?
            if let runID = task.activeRunID ?? task.terminalRunID {
                do {
                    run = try await client.run(ownerUserID: ownerUserID, runID: runID)
                } catch NativeLocalAgentHostError.hostError("not_found", _, _) where LocalAgentDirectTaskActivity.isTerminal(task.status) {
                    // A retained chat receipt outlives the optional process log.
                    continue
                }
            } else {
                run = nil
            }
            if let run, run.ownerUserID != ownerUserID || run.ownerEntityType != "task" || run.ownerEntityID != task.taskID {
                throw NativeLocalAgentHostError.invalidResponse
            }

            let presentation: PetActivity
            if let run {
                presentation = await NativeLocalAgentPetActivityService.activity(for: run, taskClient: client)
            } else {
                let conversationID: String?
                if case let .object(input) = task.input, case let .string(id)? = input["source_conversation_id"] {
                    conversationID = id
                } else {
                    conversationID = nil
                }
                presentation = .init(
                    id: "local-task:\(task.taskID)", source: .taskExecution, kind: .working,
                    title: task.title, detail: task.resultSummary,
                    route: .init(conversationID: conversationID, taskID: task.taskID),
                    updatedAt: Date(timeIntervalSince1970: Double(task.updatedAtUnixMs) / 1_000)
                )
            }
            activities.append(.init(
                id: request.graphID, roomID: request.source.roomID, sourceMessageID: request.source.triggerMessageID,
                projectName: request.displayName, title: task.title, taskStatus: task.status,
                runStatus: pausedRooms.contains(request.source.roomID) && !LocalAgentDirectTaskActivity.isTerminal(task.status)
                    ? "paused" : run?.status, activity: presentation
            ))
        }
        return activities
    }

    private func taskReceipt(_ request: LocalAgentDirectTaskRequest) -> AgentToolOutcome {
        let target = request.remoteTarget == nil ? "" : "已绑定用户点名的服务器。"
        return .init("已提交后台任务（\(request.displayName)）。\(target)执行记录在运行状态，收到结果后请回复用户。\n任务编号：\(request.graphID)")
    }

    /// Revalidate source message, project, agent and graph. Never create work
    /// during cancellation, or cancel a different version after a retry.
    func cancelVoiceProject(_ request: LocalAgentDirectTaskRequest) async throws -> VoiceTaskStatus {
        let graph = try await ensureGraph(request, createIfMissing: false)
        let task = graph.tasks[0]
        switch task.status {
        case "succeeded": return .completed
        case "failed": return .failed
        case "blocked": return .needsReview
        case "cancelled": return .cancelled
        default: break
        }
        try Task.checkCancellation()
        let changed = try await client.cancel(ownerUserID: request.source.ownerUserID, taskID: task.taskID,
                                              expectedVersion: task.version, reason: "user_cancelled_voice_task")
        guard changed.ownerUserID == graph.ownerUserID, changed.graphID == graph.graphID,
              changed.tasks.count == 1, changed.tasks[0].taskID == task.taskID,
              changed.tasks[0].status == "cancelled" else { throw NativeLocalAgentHostError.invalidResponse }
        return .cancelled
    }

    func ensureGraph(
        _ request: LocalAgentDirectTaskRequest, createIfMissing: Bool = true
    ) async throws -> LocalAgentTaskGraph {
        let owner = request.source.ownerUserID
        let graph: LocalAgentTaskGraph
        do {
            graph = try await client.graph(ownerUserID: owner, graphID: request.graphID)
        } catch NativeLocalAgentHostError.hostError("not_found", _, _) where createIfMissing {
            if request.project == nil {
                let store = try await groupChat.store()
                guard try await store.activeDirectTaskProfile(request) != nil else {
                    throw AgentGroupChatError.permissionDenied
                }
            }
            do {
                graph = try await client.createGraph(request.command)
            } catch {
                // A concurrent drain or response loss may happen after the Host commits.
                guard let existing = try? await client.graph(ownerUserID: owner, graphID: request.graphID) else {
                    throw error
                }
                graph = existing
            }
        }
        try validate(graph, for: request)
        return graph
    }

    func validate(_ graph: LocalAgentTaskGraph, for request: LocalAgentDirectTaskRequest) throws {
        guard graph.ownerUserID == request.source.ownerUserID, graph.graphID == request.graphID,
              graph.tasks.count == 1, graph.tasks[0].ownerUserID == graph.ownerUserID,
              graph.tasks[0].graphID == graph.graphID,
              graph.sourceEntityType == "agent_direct_message", graph.sourceEntityID == request.source.triggerMessageID,
              case let .object(input) = graph.tasks[0].input, let original = request.input,
              original.allSatisfy({ input[$0.key] == $0.value }),
              request.matchesSelection, request.matchesRemoteScope(input),
              input["project_id"] == request.project.map({ .string($0.id) }),
              input["source_conversation_id"] == request.input?["source_conversation_id"],
              graph.tasks[0].taskID == request.taskID,
              input["agent_direct_room_id"] == .string(request.source.roomID),
              input["agent_direct_message_id"] == .string(request.source.triggerMessageID),
              input["agent_id"] == .string(request.source.agentID) else {
            throw NativeLocalAgentHostError.invalidResponse
        }
    }

    public func drain(ownerUserID: String, events: [LocalAgentEventRecord]) async throws {
        // Cancelling a blocked task preserves its historical run. No new run
        // will arrive to bring this previously finished receipt back into scope.
        let changed = Set(events.lazy.filter {
            $0.eventType == "task_run_created" || $0.eventType == "task_cancelled"
        }.map(\.runID))
        guard !changed.isEmpty || events.contains(where: {
            ["task_state_reconciled", "run_succeeded", "run_failed", "run_cancelled",
             "run_needs_review", "task_graph_created", "tool_batch_completed"].contains($0.eventType)
        }) else { return }
        try await drain(ownerUserID: ownerUserID, changedRunIDs: changed)
    }

    public func drain(
        ownerUserID: String, reconcileFinished: Bool = false, changedRunIDs: Set<String> = []
    ) async throws {
        // A Host await can interleave a timer tick, a retry event and a full
        // reconciliation. Record the work before deciding who drives the loop.
        pendingDrains[ownerUserID, default: .init()].merge(
            .init(includeFinished: reconcileFinished, changedRunIDs: changedRunIDs)
        )
        guard drainingOwners.insert(ownerUserID).inserted else { return }
        defer { drainingOwners.remove(ownerUserID) }
        while let request = pendingDrains.removeValue(forKey: ownerUserID) {
            do {
                try Task.checkCancellation()
                try await drainOnce(ownerUserID: ownerUserID, request: request)
            } catch {
                // The next wake must also cover any interrupted retry or full scan.
                pendingDrains[ownerUserID, default: .init()].merge(request)
                throw error
            }
        }
    }

    private func drainOnce(ownerUserID: String, request: DrainRequest) async throws {
        let store = try await groupChat.store()
        if request.includeFinished {
            for roomID in try await store.pausedDirectRoomIDs(ownerUserID: ownerUserID) {
                try Task.checkCancellation()
                _ = try? await executionState(ownerUserID: ownerUserID, roomID: roomID)
            }
        }
        var changedGraphIDs = retryFinishedGraphs[ownerUserID] ?? []
        var includeFinished = request.includeFinished
        for runID in request.changedRunIDs {
            try Task.checkCancellation()
            guard let run = try? await client.run(ownerUserID: ownerUserID, runID: runID) else {
                try Task.checkCancellation()
                includeFinished = true
                break
            }
            guard run.ownerEntityType == "task", run.ownerEntityID.hasPrefix("agent-direct-task-")
            else { continue }
            changedGraphIDs.insert("agent-direct-graph-" + run.ownerEntityID.dropFirst("agent-direct-task-".count))
        }
        let publications = try await store.pendingDirectTasks(
            ownerUserID: ownerUserID, includeFinished: includeFinished, changedGraphIDs: changedGraphIDs
        )
        var failed = Set<String>()
        for publication in publications {
            try Task.checkCancellation()
            do {
                try await reconcile(publication, store: store)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                if publication.finished { failed.insert(publication.request.graphID) }
                Self.logger.error("Private Task reconciliation failed. graph=\(publication.request.graphID, privacy: .public) error_type=\(String(reflecting: type(of: error)), privacy: .public)")
            }
        }
        // Unfinished rows are polled automatically. Retry failed refreshes on
        // the next wake without spinning while the Host is disconnected.
        retryFinishedGraphs[ownerUserID] = failed.isEmpty ? nil : failed
    }

    private func reconcile(
        _ publication: LocalAgentDirectTaskPublication, store: PostgresAgentGroupChatStore
    ) async throws {
        let request = publication.request
        let owner = request.source.ownerUserID
        let graph: LocalAgentTaskGraph
        do {
            graph = try await ensureGraph(request, createIfMissing: publication.status == nil)
        } catch NativeLocalAgentHostError.hostError("not_found", _, _) where publication.finished {
            // The versioned report remains available locally after Host retention.
            return
        } catch AgentGroupChatError.permissionDenied where request.project == nil {
            // An archived room cannot receive a cancellation message.
            try await store.recordDirectTaskPublication(
                ownerUserID: owner, graphID: request.graphID, status: "cancelled", version: 1, finished: true
            )
            return
        }
        let task = graph.tasks[0]
        let finished = ["succeeded", "failed", "cancelled", "blocked"].contains(task.status)
        let alreadyPublished = publication.status == task.status && publication.version == task.version
        if task.status == "cancelled" {
            if try await store.publishDirectCancellation(request, task: task) {
                await notifyRoom(request.source)
            }
            return
        }
        if finished && alreadyPublished { return }

        if !finished {
            if task.status == "ready", !alreadyPublished, case let .object(input) = task.input,
               case let .array(instructions)? = input["retry_instructions"], !instructions.isEmpty {
                try await publish(
                    request, status: "running-v\(task.version)", content: "**\(task.title) · 准备重试**", store: store
                )
            }
            if task.status == "running" && !alreadyPublished {
                try await publish(
                    request, status: "running-v\(task.version)", content: "**\(task.title) · 开始执行**", store: store
                )
            }
            if !alreadyPublished {
                try await store.recordDirectTaskPublication(
                    ownerUserID: owner, graphID: request.graphID, status: task.status, version: task.version,
                    finished: false
                )
            }
            if let runID = task.activeRunID {
                try await publishProgress(request, task: task, runID: runID, after: publication.progressCursor, store: store)
            }
            return
        }

        // Legacy rows used a status-only receipt. Record its version without replaying
        // the visible result when no subsequent attempt has been made.
        if publication.finished, publication.version == nil, publication.status == task.status,
           try await client.runs(ownerUserID: owner, taskID: task.taskID, limit: 2).count < 2 {
            try await store.recordDirectTaskPublication(
                ownerUserID: owner, graphID: request.graphID, status: task.status, version: task.version, finished: true
            )
            return
        }
        let run: LocalAgentRunRecord?
        if let runID = task.terminalRunID {
            run = try await client.run(ownerUserID: owner, runID: runID)
            guard run?.ownerUserID == owner, run?.ownerEntityType == "task", run?.ownerEntityID == task.taskID else {
                throw NativeLocalAgentHostError.invalidResponse
            }
            try await publishProgress(request, task: task, runID: runID, after: publication.progressCursor, store: store)
        } else {
            run = nil
        }
        let issue = DirectTaskIssue(run: run)
        if !publication.finished, let run, !issue.needsReview, issue.isInternal || issue.question != nil,
           ["blocked", "failed"].contains(task.status),
           try await canResume(request, store: store),
           let instruction = try await continuation(issue, request: request, task: task, run: run, store: store) {
            // A lost reply is reconciled on the next drain. Never publish the stale block
            // after a concurrent retry has advanced the Host version.
            do {
                _ = try await retry(request, task: task, instruction: instruction, store: store)
                pendingDrains[owner, default: .init()].merge(.init())
                return
            } catch NativeLocalAgentHostError.hostError(_, _, false) {
                // A permanent rejection must not leave the original outcome invisible.
                let current = try await ensureGraph(request, createIfMissing: false)
                guard current.tasks[0].version == task.version else { return }
            }
        }
        let label: String = switch task.status {
        case "succeeded": "已完成"
        case "failed": "执行失败"
        default: issue.label
        }
        let detail = run?.terminalOutcome?.conversationDisplayText
        var finalText = detail.flatMap { $0.isEmpty ? nil : $0 } ?? task.resultSummary
        if task.status == "blocked" || task.status == "failed" {
            if let question = issue.question {
                // The execution detail still contains the full report and technical evidence.
                finalText = question
            } else if finalText?.isEmpty != false {
                finalText = issue.evidence
            }
        }
        let content = ["**\(task.title) · \(label)**", finalText].compactMap { $0 }.joined(separator: "\n\n")
        if try await store.publishDirectTaskResult(request, status: task.status, version: task.version, content: content) {
            await notifyRoom(request.source)
        }
    }

    private func publishProgress(
        _ request: LocalAgentDirectTaskRequest, task: LocalAgentTaskRecord,
        runID: String, after cursor: Int64, store: PostgresAgentGroupChatStore
    ) async throws {
        let owner = request.source.ownerUserID
        var cursor = cursor
        while !Task.isCancelled {
            let page = try await client.events(
                ownerUserID: owner, runID: runID, afterCursor: cursor, limit: 32, eventType: "tool_batch_completed"
            )
            for event in page.events {
                if let log = NativeLocalAgentMessageTaskGraphService.processLog(from: [event], for: .directChat), !log.isEmpty {
                    try await publish(
                        request, status: "progress-\(event.cursor)",
                        content: "**\(task.title) · 进度**\n\n\(log)", store: store
                    )
                }
            }
            guard page.nextCursor > cursor else { return }
            cursor = page.nextCursor
            try await store.advanceDirectTaskProgress(ownerUserID: owner, graphID: request.graphID, cursor: cursor)
            if page.events.count < 32 { return }
        }
    }

    private func publish(
        _ request: LocalAgentDirectTaskRequest, status: String, content: String, store: PostgresAgentGroupChatStore
    ) async throws {
        let source = request.source
        _ = try await store.postMessageIdempotently(
            ownerUserID: source.ownerUserID, roomID: source.roomID,
            draft: request.receipt(status: status, content: content)
        )
        await notifyRoom(source)
    }

    private func notifyRoom(_ source: LocalAgentChatRunContext) async {
        await groupChat.publishChange(.init(ownerUserID: source.ownerUserID, roomID: source.roomID,
                                            agentID: source.agentID, kind: .roomUpdated))
    }

}
