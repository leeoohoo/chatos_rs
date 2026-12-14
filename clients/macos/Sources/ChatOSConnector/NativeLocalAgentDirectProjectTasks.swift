import ChatOSAgentRuntime
import ChatOSCore
import Foundation
import OSLog
import SQLite3

struct LocalAgentDirectTaskRequest: Codable, Sendable, Equatable {
    let graphID: String
    let source: LocalAgentChatRunContext
    let project: ProjectAgentMessageProject
    let signature: String
    let command: LocalAgentJSONValue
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

    public var isTerminal: Bool {
        taskStatus.map { ["succeeded", "failed", "cancelled", "blocked"].contains($0) } ?? false
    }
}

struct LocalAgentDirectTaskPublication: Sendable {
    let request: LocalAgentDirectTaskRequest
    let status: String?
    let version: UInt64?
    let progressCursor: Int64
    let finished: Bool
}

extension SQLiteAgentGroupChatStore {
    func saveDirectTaskRequest(_ request: LocalAgentDirectTaskRequest) throws {
        let json = String(decoding: try JSONEncoder().encode(request), as: UTF8.self)
        try execute("""
            INSERT OR IGNORE INTO local_agent_direct_task_dispatches(owner_user_id, graph_id, request_json)
            VALUES (?, ?, ?)
            """, [.text(request.source.ownerUserID), .text(request.graphID), .text(json)])
    }

    func directTaskRequest(ownerUserID: String, graphID: String) throws -> LocalAgentDirectTaskRequest? {
        try query("""
            SELECT request_json FROM local_agent_direct_task_dispatches WHERE owner_user_id = ? AND graph_id = ?
            """, [.text(ownerUserID), .text(graphID)]) { statement in
            try JSONDecoder().decode(LocalAgentDirectTaskRequest.self, from: Data(Self.string(statement, 0).utf8))
        }.first
    }

    func directTaskRequests(ownerUserID: String, agentID: String) throws -> [(LocalAgentDirectTaskRequest, Bool)] {
        try query("""
            SELECT dispatch.request_json, dispatch.published_status IS NOT NULL
            FROM local_agent_direct_task_dispatches dispatch
            JOIN project_agent_messages message
              ON message.owner_user_id = dispatch.owner_user_id
             AND message.id = json_extract(dispatch.request_json, '$.source.triggerMessageID')
             AND message.room_id = json_extract(dispatch.request_json, '$.source.roomID')
            WHERE dispatch.owner_user_id = ? AND json_extract(dispatch.request_json, '$.source.agentID') = ?
            ORDER BY dispatch.finished ASC, message.created_at_unix_ms DESC, dispatch.graph_id DESC
            LIMIT 30
            """, [.text(ownerUserID), .text(agentID)]) { statement in
                let request = try JSONDecoder().decode(
                    LocalAgentDirectTaskRequest.self, from: Data(Self.string(statement, 0).utf8)
                )
                return (request, sqlite3_column_int(statement, 1) != 0)
            }
    }

    func pendingDirectTasks(
        ownerUserID: String, includeFinished: Bool = false, changedGraphIDs: Set<String> = []
    ) throws -> [LocalAgentDirectTaskPublication] {
        let graphIDs = String(decoding: try JSONEncoder().encode(changedGraphIDs.sorted()), as: UTF8.self)
        return try query("""
            SELECT request_json, published_status, published_task_version, progress_cursor, finished
            FROM local_agent_direct_task_dispatches
            WHERE owner_user_id = ?
              AND (finished = 0 OR ? = 1 OR graph_id IN (SELECT value FROM json_each(?)))
            ORDER BY graph_id
            """, [.text(ownerUserID), .integer(includeFinished ? 1 : 0), .text(graphIDs)]) { statement in
            let request = try JSONDecoder().decode(LocalAgentDirectTaskRequest.self, from: Data(Self.string(statement, 0).utf8))
            let rawVersion = sqlite3_column_type(statement, 2) == SQLITE_NULL ? nil : sqlite3_column_int64(statement, 2)
            return .init(
                request: request, status: Self.optionalString(statement, 1),
                version: rawVersion.flatMap(UInt64.init(exactly:)),
                progressCursor: sqlite3_column_int64(statement, 3),
                finished: sqlite3_column_int(statement, 4) != 0
            )
        }
    }

    func advanceDirectTaskProgress(ownerUserID: String, graphID: String, cursor: Int64) throws {
        try execute("""
            UPDATE local_agent_direct_task_dispatches SET progress_cursor = MAX(progress_cursor, ?)
            WHERE owner_user_id = ? AND graph_id = ?
            """, [.integer(cursor), .text(ownerUserID), .text(graphID)])
    }

    func recordDirectTaskPublication(
        ownerUserID: String, graphID: String, status: String, version: UInt64, finished: Bool
    ) throws {
        let version = Int64(clamping: version)
        try execute("""
            UPDATE local_agent_direct_task_dispatches
            SET published_status = ?, published_task_version = ?, finished = ?
            WHERE owner_user_id = ? AND graph_id = ?
              AND (published_task_version IS NULL OR published_task_version <= ?)
            """, [.text(status), .integer(version), .integer(finished ? 1 : 0),
                  .text(ownerUserID), .text(graphID), .integer(version)])
    }
}

/// The team-chat database keeps the durable source and delivery intent. The Host keeps the Task,
/// execution state, locks and acceptance. The stable graph and publication IDs bridge the stores.
public actor NativeLocalAgentDirectProjectTasks {
    private static let logger = Logger(subsystem: "com.chatos.swift-client", category: "DirectProjectTasks")
    private let client: NativeLocalAgentTaskClient
    private let controls: NativeLocalAgentControlPlaneClient
    private let conversations: NativeLocalAgentProjectConversationService
    private let projectService: NativeLocalProjectsService
    private let groupChat: NativeAgentGroupChatService
    private let wakeWorker: @Sendable () async -> Void
    private var drainingOwners: Set<String> = []

    public init(
        host: any LocalAgentHostClientServicing,
        conversations: NativeLocalAgentProjectConversationService,
        projects: NativeLocalProjectsService,
        groupChat: NativeAgentGroupChatService,
        wakeWorker: @escaping @Sendable () async -> Void
    ) {
        client = .init(host: host)
        controls = .init(host: host)
        self.conversations = conversations
        projectService = projects
        self.groupChat = groupChat
        self.wakeWorker = wakeWorker
    }

    public func start(
        context: LocalAgentChatRunContext, project: ProjectAgentMessageProject, call: AgentToolCall
    ) async throws -> AgentToolOutcome {
        let store = try await groupChat.store()
        guard let run = try await store.run(ownerUserID: context.ownerUserID, deliveryID: context.deliveryID),
              run.context == context,
              let delivery = try await store.delivery(ownerUserID: context.ownerUserID, deliveryID: context.deliveryID),
              delivery.status == .running,
              let trigger = try await store.message(
                ownerUserID: context.ownerUserID, roomID: context.roomID, messageID: context.triggerMessageID
              ), trigger.senderKind == .human, trigger.selectedProjects == context.selectedProjects,
              context.selectedProjects?.contains(project) == true else {
            return .failure("当前消息没有授权在此项目发起任务。")
        }

        let key = NativePluginManifestLoader.sha256(context.runID + "\n" + call.id)
        let graphID = "agent-direct-graph-\(key)"
        let signature = NativePluginManifestLoader.sha256(project.id + "\n" + call.arguments)
        if let saved = try await store.directTaskRequest(ownerUserID: context.ownerUserID, graphID: graphID) {
            guard saved.source == context, saved.project == project, saved.signature == signature else {
                return .failure("同一次工具调用不能更换任务或项目。")
            }
            _ = try await ensureGraph(saved)
            await wakeWorker()
            return taskReceipt(project: project, graphID: graphID)
        }

        let arguments = try LocalAgentChatToolProvider.arguments(call)
        let title = try LocalAgentChatToolProvider.requiredString(arguments, key: "title")
        let objective = try LocalAgentChatToolProvider.requiredString(arguments, key: "objective")
        let capabilities = try LocalAgentChatToolProvider.optionalStringArray(arguments, key: "capabilities")
        let supported = [
            "project_read": "CodeMaintainerRead",
            "project_write": "CodeMaintainerWrite",
            "terminal": "TerminalController",
        ]
        guard !capabilities.isEmpty, capabilities.allSatisfy({ supported[$0] != nil }) else {
            return .failure("项目任务需要选择本轮工作所需的受支持能力。")
        }
        let boundedCapabilities = Set(capabilities.compactMap { supported[$0] } + ["CodeMaintainerRead"]).sorted()
        let projectContext = try await projectService.pluginContext(ownerUserID: context.ownerUserID, projectID: project.id)
        let conversationID = try await conversations.ensureBoundProject(
            ownerUserID: context.ownerUserID, projectID: project.id, name: projectContext.projectName ?? project.name
        )
        let models = try await controls.latestModels(ownerUserID: context.ownerUserID)
        guard let model = models.first(where: { $0.modelConfigRef == run.modelConfigID }) else {
            return .failure("当前 Agent 的模型尚未同步到后台任务运行时。")
        }
        let capability = try await controls.latestCapabilities(ownerUserID: context.ownerUserID, profileKey: "task_execution")
        let taskID = "agent-direct-task-\(key)"
        let toolOptions: LocalAgentJSONValue = .object([
            "requires_execution": .bool(true),
            "enabled_builtin_kinds": .array(boundedCapabilities.map(LocalAgentJSONValue.string)),
            "external_mcp_config_ids": .array([]),
            "plugin_hints": .array([]),
            "plugin_release_snapshots": .array([]),
        ])
        let input: LocalAgentJSONValue = .object([
            "objective": .string(objective),
            "prompt": .string("Work in the bound project.\n\n\(objective)"),
            "description": .string(objective),
            "source_user_message": .string(trigger.content),
            "source_conversation_id": .string(conversationID),
            "agent_direct_room_id": .string(context.roomID),
            "agent_direct_message_id": .string(trigger.id),
            "agent_id": .string(context.agentID),
            "project_id": .string(project.id),
            "project_name": .string(project.name),
            "acceptance_report_version": .number(1),
            "acceptance_criteria": .array([]),
            "acceptance_criteria_grounded": .bool(true),
            "tool_options": toolOptions,
        ])
        let command: LocalAgentJSONValue = .object([
            "type": .string("create_direct_project_task_graph"), "owner_user_id": .string(context.ownerUserID),
            "graph_id": .string(graphID), "source_entity_type": .string("agent_direct_message"),
            "source_entity_id": .string(trigger.id),
            "tasks": .array([.object([
                "task_id": .string(taskID), "title": .string(title), "profile_key": .string("task_execution"),
                "model_config_ref": .string(model.modelConfigRef),
                "model_config_revision": .string(model.modelConfigRevision),
                "capability_policy_revision": .string(capability.capabilityPolicyRevision),
                "input": input, "max_iterations": .number(Double(run.policy.maximumModelCalls)),
            ])]),
        ])
        let request = LocalAgentDirectTaskRequest(
            graphID: graphID, source: context, project: project, signature: signature, command: command
        )
        try await store.saveDirectTaskRequest(request)
        guard let saved = try await store.directTaskRequest(ownerUserID: context.ownerUserID, graphID: graphID),
              saved.signature == signature else { return .failure("已有不同内容的任务使用了相同调用 ID。") }
        await groupChat.publishChange(.init(
            ownerUserID: context.ownerUserID, roomID: context.roomID, agentID: context.agentID, kind: .roomUpdated
        ))
        _ = try await ensureGraph(saved)
        await wakeWorker()
        return taskReceipt(project: project, graphID: graphID)
    }

    public func activity(ownerUserID: String, agentID: String) async throws -> [LocalAgentDirectTaskActivity] {
        let store = try await groupChat.store()
        let requests = try await store.directTaskRequests(ownerUserID: ownerUserID, agentID: agentID)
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
                    projectName: request.project.name, title: title, taskStatus: nil, runStatus: nil, activity: nil
                ))
                continue
            }
            let task = graph.tasks[0]
            let run: LocalAgentRunRecord?
            if let runID = task.activeRunID {
                run = try await client.run(ownerUserID: ownerUserID, runID: runID)
            } else if ["succeeded", "failed", "cancelled", "blocked"].contains(task.status) {
                run = try await client.runs(ownerUserID: ownerUserID, taskID: task.taskID, limit: 1).first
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
                projectName: request.project.name, title: task.title, taskStatus: task.status,
                runStatus: run?.status, activity: presentation
            ))
        }
        return activities
    }

    private func taskReceipt(project: ProjectAgentMessageProject, graphID: String) -> AgentToolOutcome {
        .init("已提交「\(project.name)」后台任务。进度和结果会回到这条私聊。\n任务编号：\(graphID)")
    }

    private func ensureGraph(
        _ request: LocalAgentDirectTaskRequest, createIfMissing: Bool = true
    ) async throws -> LocalAgentTaskGraph {
        let owner = request.source.ownerUserID
        let graph: LocalAgentTaskGraph
        do {
            graph = try await client.graph(ownerUserID: owner, graphID: request.graphID)
        } catch NativeLocalAgentHostError.hostError("not_found", _, _) where createIfMissing {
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
        guard graph.ownerUserID == owner, graph.graphID == request.graphID,
              graph.sourceEntityType == "agent_direct_message", graph.sourceEntityID == request.source.triggerMessageID,
              graph.tasks.count == 1, case let .object(input) = graph.tasks[0].input,
              input["project_id"] == .string(request.project.id),
              input["agent_direct_room_id"] == .string(request.source.roomID),
              input["agent_direct_message_id"] == .string(request.source.triggerMessageID),
              input["agent_id"] == .string(request.source.agentID) else {
            throw NativeLocalAgentHostError.invalidResponse
        }
        return graph
    }

    public func drain(
        ownerUserID: String, reconcileFinished: Bool = false, startedRunIDs: Set<String> = []
    ) async throws {
        guard drainingOwners.insert(ownerUserID).inserted else { return }
        defer { drainingOwners.remove(ownerUserID) }
        let store = try await groupChat.store()
        var changedGraphIDs: Set<String> = []
        for runID in startedRunIDs {
            guard let run = try? await client.run(ownerUserID: ownerUserID, runID: runID),
                  run.ownerEntityType == "task", run.ownerEntityID.hasPrefix("agent-direct-task-")
            else { continue }
            changedGraphIDs.insert("agent-direct-graph-" + run.ownerEntityID.dropFirst("agent-direct-task-".count))
        }
        let publications = try await store.pendingDirectTasks(
            ownerUserID: ownerUserID, includeFinished: reconcileFinished, changedGraphIDs: changedGraphIDs
        )
        for publication in publications {
            try Task.checkCancellation()
            do {
                try await reconcile(publication, store: store)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                Self.logger.error("Private Task reconciliation failed. graph=\(publication.request.graphID, privacy: .public) error_type=\(String(reflecting: type(of: error)), privacy: .public)")
            }
        }
    }

    private func reconcile(
        _ publication: LocalAgentDirectTaskPublication, store: SQLiteAgentGroupChatStore
    ) async throws {
        let request = publication.request
        let owner = request.source.ownerUserID
        let graph = try await ensureGraph(request, createIfMissing: publication.status == nil)
        let task = graph.tasks[0]
        let finished = ["succeeded", "failed", "cancelled", "blocked"].contains(task.status)
        let alreadyPublished = publication.status == task.status && publication.version == task.version
        if finished && alreadyPublished { return }

        if !finished {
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

        let runs = try await client.runs(ownerUserID: owner, taskID: task.taskID, limit: 2)
        if task.status == "blocked", case let .object(input) = task.input,
           case let .object(options)? = input["tool_options"], options["plugin_release_snapshots"] == nil,
           options["enabled_builtin_kinds"] == .array([.string("CodeMaintainerRead")]),
           options["plugin_hints"] == .array([]), options["external_mcp_config_ids"] == .array([]),
           runs.count == 1, let run = runs.first, run.status == "succeeded",
           try await wasBlockedByLegacyToolOptions(ownerUserID: owner, runID: run.runID) {
            let retried = try await client.retry(
                ownerUserID: owner, taskID: task.taskID, expectedVersion: task.version, retryInstruction: nil
            )
            if let reopened = retried.tasks.first(where: { $0.taskID == task.taskID }) {
                try await store.recordDirectTaskPublication(
                    ownerUserID: owner, graphID: request.graphID, status: reopened.status, version: reopened.version,
                    finished: false
                )
            }
            await wakeWorker()
            return
        }

        // Legacy rows used a status-only receipt. Record its version without replaying
        // the visible result when no subsequent attempt has been made.
        if publication.finished, publication.version == nil, publication.status == task.status, runs.count < 2 {
            try await store.recordDirectTaskPublication(
                ownerUserID: owner, graphID: request.graphID, status: task.status, version: task.version, finished: true
            )
            return
        }
        if let runID = runs.first?.runID {
            try await publishProgress(request, task: task, runID: runID, after: publication.progressCursor, store: store)
        }
        let label: String = switch task.status {
        case "succeeded": "已完成"
        case "failed": "执行失败"
        case "cancelled": "已取消"
        default: "需要处理阻塞"
        }
        let detail = runs.first?.terminalOutcome?.conversationDisplayText
        let finalText = detail.flatMap { $0.isEmpty ? nil : $0 } ?? task.resultSummary
        let content = ["**\(task.title) · \(label)**", finalText].compactMap { $0 }.joined(separator: "\n\n")
        try await publish(request, status: "\(task.status)-v\(task.version)", content: content, store: store)
        try await store.recordDirectTaskPublication(
            ownerUserID: owner, graphID: request.graphID, status: task.status, version: task.version, finished: true
        )
    }

    private func wasBlockedByLegacyToolOptions(ownerUserID: String, runID: String) async throws -> Bool {
        let limit: UInt32 = 100
        let page = try await client.events(
            ownerUserID: ownerUserID, runID: runID, limit: limit, eventType: "tool_batch_completed"
        )
        guard page.events.count < Int(limit) else { return false }
        var activationRejected = false
        for event in page.events {
            guard case let .object(payload)? = event.payload,
                  case let .array(invocations)? = payload["invocations"] else { return false }
            for invocation in invocations {
                guard case let .object(tool) = invocation,
                      case let .string(name)? = tool["tool_name"] else { return false }
                switch name {
                case "task_run_process_record_process", "task_run_process_report_outcome":
                    guard tool["execution_route"] == .string("shared"), tool["status"] == .string("succeeded")
                    else { return false }
                case "agent_skill_activate", "capability_search", "list_dir":
                    guard tool["execution_route"] == .string("platform"), tool["status"] == .string("failed")
                    else { return false }
                    if name == "list_dir", tool["error"] == .string("skill_activation_required") { continue }
                    guard let legacyError = NativeLocalAgentPlatformToolError.invalidRunContext.errorDescription,
                          tool["error"] == .string(legacyError) else { return false }
                    if name == "agent_skill_activate" { activationRejected = true }
                default:
                    return false
                }
            }
        }
        return activationRejected
    }

    private func publishProgress(
        _ request: LocalAgentDirectTaskRequest, task: LocalAgentTaskRecord,
        runID: String, after cursor: Int64, store: SQLiteAgentGroupChatStore
    ) async throws {
        let owner = request.source.ownerUserID
        var cursor = cursor
        while !Task.isCancelled {
            let page = try await client.events(
                ownerUserID: owner, runID: runID, afterCursor: cursor, limit: 32, eventType: "tool_batch_completed"
            )
            for event in page.events {
                if let log = NativeLocalAgentMessageTaskGraphService.processLog(from: [event]), !log.isEmpty {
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
        _ request: LocalAgentDirectTaskRequest, status: String, content: String, store: SQLiteAgentGroupChatStore
    ) async throws {
        let source = request.source
        _ = try await store.postMessageIdempotently(
            ownerUserID: source.ownerUserID, roomID: source.roomID,
            draft: .init(
                senderKind: .agent, senderID: source.agentID,
                content: String(content.prefix(64_000)).trimmingCharacters(in: .whitespacesAndNewlines),
                replyToMessageID: source.triggerMessageID, sourceRunID: source.runID,
                causationID: "\(request.graphID)-\(status)", rootMessageID: source.rootMessageID,
                selectedProjects: [request.project]
            )
        )
        await groupChat.publishChange(.init(ownerUserID: source.ownerUserID, roomID: source.roomID,
                                            agentID: source.agentID, kind: .roomUpdated))
    }

}
