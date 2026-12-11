import ChatOSAgentRuntime
import ChatOSCore
import Foundation
import SQLite3

struct LocalAgentDirectTaskRequest: Codable, Sendable, Equatable {
    let graphID: String
    let source: LocalAgentChatRunContext
    let project: ProjectAgentMessageProject
    let signature: String
    let command: LocalAgentJSONValue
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

    func pendingDirectTasks(ownerUserID: String) throws -> [(LocalAgentDirectTaskRequest, String?, Int64)] {
        try query("""
            SELECT request_json, published_status, progress_cursor FROM local_agent_direct_task_dispatches
            WHERE owner_user_id = ? AND finished = 0 ORDER BY graph_id
            """, [.text(ownerUserID)]) { statement in
            let request = try JSONDecoder().decode(LocalAgentDirectTaskRequest.self, from: Data(Self.string(statement, 0).utf8))
            return (request, Self.optionalString(statement, 1), sqlite3_column_int64(statement, 2))
        }
    }

    func advanceDirectTaskProgress(ownerUserID: String, graphID: String, cursor: Int64) throws {
        try execute("""
            UPDATE local_agent_direct_task_dispatches SET progress_cursor = MAX(progress_cursor, ?)
            WHERE owner_user_id = ? AND graph_id = ?
            """, [.integer(cursor), .text(ownerUserID), .text(graphID)])
    }

    func recordDirectTaskPublication(ownerUserID: String, graphID: String, status: String, finished: Bool) throws {
        try execute("""
            UPDATE local_agent_direct_task_dispatches SET published_status = ?, finished = ?
            WHERE owner_user_id = ? AND graph_id = ? AND finished = 0
            """, [.text(status), .integer(finished ? 1 : 0), .text(ownerUserID), .text(graphID)])
    }
}

/// The team-chat database keeps the durable source and delivery intent. The Host keeps the Task,
/// execution state, locks and acceptance. The stable graph and publication IDs bridge the stores.
public actor NativeLocalAgentDirectProjectTasks {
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
        _ = try await ensureGraph(saved)
        return taskReceipt(project: project, graphID: graphID)
    }

    private func taskReceipt(project: ProjectAgentMessageProject, graphID: String) -> AgentToolOutcome {
        .init("已提交「\(project.name)」后台任务。进度和结果会回到这条私聊。\n任务编号：\(graphID)")
    }

    private func ensureGraph(_ request: LocalAgentDirectTaskRequest) async throws -> LocalAgentTaskGraph {
        let owner = request.source.ownerUserID
        let graph: LocalAgentTaskGraph
        do {
            graph = try await client.graph(ownerUserID: owner, graphID: request.graphID)
        } catch NativeLocalAgentHostError.hostError("not_found", _, _) {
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
              input["agent_direct_room_id"] == .string(request.source.roomID) else {
            throw NativeLocalAgentHostError.invalidResponse
        }
        await wakeWorker()
        return graph
    }

    public func drain(ownerUserID: String) async throws {
        guard drainingOwners.insert(ownerUserID).inserted else { return }
        defer { drainingOwners.remove(ownerUserID) }
        let store = try await groupChat.store()
        for (request, publishedStatus, progressCursor) in try await store.pendingDirectTasks(ownerUserID: ownerUserID) {
            try Task.checkCancellation()
            do {
                let graph = try await ensureGraph(request)
                let task = graph.tasks[0]
                let finished = ["succeeded", "failed", "cancelled", "blocked"].contains(task.status)
                if task.status == "running", task.status != publishedStatus {
                    try await publish(request, status: "running", content: "**\(task.title) · 开始执行**", store: store)
                    try await store.recordDirectTaskPublication(
                        ownerUserID: ownerUserID, graphID: request.graphID, status: task.status, finished: false
                    )
                }
                let latest = finished
                    ? try await client.runs(ownerUserID: ownerUserID, taskID: task.taskID, limit: 1).first : nil
                if let runID = task.activeRunID ?? latest?.runID {
                    try await publishProgress(request, task: task, runID: runID, after: progressCursor, store: store)
                }
                guard finished, task.status != publishedStatus else { continue }
                let status: String = switch task.status {
                case "succeeded": "已完成"
                case "failed": "执行失败"
                case "cancelled": "已取消"
                default: "需要处理阻塞"
                }
                let detail = latest?.terminalOutcome?.conversationDisplayText
                let finalText = detail.flatMap { $0.isEmpty ? nil : $0 } ?? task.resultSummary
                let content = ["**\(task.title) · \(status)**", finalText].compactMap { $0 }.joined(separator: "\n\n")
                try await publish(request, status: task.status, content: content, store: store)
                try await store.recordDirectTaskPublication(
                    ownerUserID: ownerUserID, graphID: request.graphID, status: task.status, finished: finished
                )
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                // The durable intent remains pending for the next pass; an unavailable project
                // or Host request must not prevent other project results from being delivered.
                continue
            }
        }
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
                causationID: "\(request.graphID)-\(status)", selectedProjects: [request.project]
            )
        )
        await groupChat.publishChange(.init(ownerUserID: source.ownerUserID, roomID: source.roomID,
                                            agentID: source.agentID, kind: .roomUpdated))
    }

}
