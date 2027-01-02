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
    var environment: String? = nil
    // App-resolved, never inferred from the message's other selected projects.
    var composeReadProjects: [ProjectAgentMessageProject]? = nil
    var work: AgentWorkBinding? = nil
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
    public var version: UInt64? = nil

    public var isTerminal: Bool { AgentTaskState.ended(taskStatus) }
    public var canCancel: Bool { AgentTaskState.cancellable(taskStatus, version: version) }
}

struct LocalAgentDirectTaskPublication: Sendable {
    let request: LocalAgentDirectTaskRequest
    let status: String?
    let version: UInt64?
    let progressCursor: Int64
    let finished: Bool
    var pendingResume: Bool = false
}

extension PostgresAgentGroupChatStore {
    func saveDirectTaskRequest(_ request: LocalAgentDirectTaskRequest) throws {
        let json = String(decoding: try JSONEncoder().encode(request), as: UTF8.self)
        try transaction {
            try checkReplyAuthority(owner: request.source.ownerUserID, delivery: request.source.deliveryID)
            try execute("""
                INSERT INTO local_agent_direct_task_dispatches(owner_user_id, graph_id, request_json, work_ref)
                VALUES (?, ?, ?, ?)
                ON CONFLICT DO NOTHING
                """, [.text(request.source.ownerUserID), .text(request.graphID), .text(json), .optionalText(request.work?.ref)])
            if database.changes == 0,
               try directTaskRequest(ownerUserID: request.source.ownerUserID, graphID: request.graphID) != request {
                throw AgentGroupChatError.conflict
            }
        }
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

    func directTaskRequests(ownerUserID: String, agentID: String, includeHistory: Bool) throws -> [(LocalAgentDirectTaskRequest, Bool)] {
        try query("""
            SELECT dispatch.request_json, dispatch.published_status IS NOT NULL
            FROM local_agent_direct_task_dispatches dispatch
            JOIN project_agent_messages message
              ON message.owner_user_id = dispatch.owner_user_id
             AND message.id = (dispatch.request_json::json #>> '{source,triggerMessageID}')
             AND message.room_id = (dispatch.request_json::json #>> '{source,roomID}')
            WHERE dispatch.owner_user_id = ? AND (dispatch.request_json::json #>> '{source,agentID}') = ?
            AND (dispatch.finished = 0 OR ? = 1)
            ORDER BY dispatch.finished ASC, message.created_at_unix_ms DESC, dispatch.graph_id DESC
            LIMIT 30 + (SELECT count(*) FROM local_agent_direct_task_dispatches
                        WHERE owner_user_id = ? AND finished = 0 AND request_json::json #>> '{source,agentID}' = ?)
            """, [.text(ownerUserID), .text(agentID), .integer(includeHistory ? 1 : 0), .text(ownerUserID), .text(agentID)]) { statement in
                // A partial legacy payload must not suppress unrelated activity.
                let request = try? JSONDecoder().decode(
                    LocalAgentDirectTaskRequest.self, from: Data(Self.string(statement, 0).utf8)
                )
                return request.map { ($0, statement.integer(1) != 0) }
            }.compactMap { $0 }
    }

    func pendingDirectTasks(
        ownerUserID: String, includeFinished: Bool = false, changedGraphIDs: Set<String> = []
    ) throws -> [LocalAgentDirectTaskPublication] {
        // Keep the common polling predicate identical to the partial index.
        var sql = """
            SELECT request_json, published_status, published_task_version, progress_cursor, finished, pending_resume IS NOT NULL
            FROM local_agent_direct_task_dispatches
            WHERE owner_user_id = ?
            """
        var values: [Value] = [.text(ownerUserID)]
        let unconfirmed = "(pending_resume IS NOT NULL AND pending_resume::json->>'observed' IS NULL)"
        if !includeFinished {
            if changedGraphIDs.isEmpty {
                sql += " AND (finished = 0 OR \(unconfirmed))"
            } else {
                sql += " AND (finished = 0 OR \(unconfirmed) OR graph_id IN (SELECT value FROM json_array_elements_text(?::json)))"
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
                finished: statement.integer(4) != 0, pendingResume: statement.integer(5) != 0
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
        ownerUserID: String, graphID: String, status: String, version: UInt64, finished: Bool,
        continuationID: String? = nil, continuationNote: String? = nil
    ) throws {
        if let continuationID {
            // A running or even final receipt can win the IPC race. Attach the
            // continuation independently without overwriting a newer request.
            try transaction {
                try execute("""
                    UPDATE local_agent_direct_task_dispatches
                       SET continuation_message_id = ?, continuation_note = ?, continuation_version = ?
                     WHERE owner_user_id = ? AND graph_id = ?
                       AND (continuation_version IS NULL OR continuation_version < ?)
                    """, [.text(continuationID), .optionalText(continuationNote), .integer(Int64(clamping: version)),
                          .text(ownerUserID), .text(graphID), .integer(Int64(clamping: version))])
                if database.changes == 1 {
                    try linkWorkMessage(owner: ownerUserID, graph: graphID, message: continuationID)
                }
                try advancePublication(ownerUserID: ownerUserID, graphID: graphID, status: status,
                                       version: version, finished: finished)
            }
        } else {
            try advancePublication(ownerUserID: ownerUserID, graphID: graphID, status: status,
                                   version: version, finished: finished)
        }
    }

    private func advancePublication(
        ownerUserID: String, graphID: String, status: String, version: UInt64, finished: Bool
    ) throws {
        let version = Int64(clamping: version)
        try execute("""
            WITH advanced AS (
                UPDATE local_agent_direct_task_dispatches
                SET published_status = ?, published_task_version = ?, finished = ?
                WHERE owner_user_id = ? AND graph_id = ?
                  AND (published_task_version IS NULL OR published_task_version < ?
                       OR (published_task_version = ? AND finished = 0 AND ? <> 'retry_scheduled'))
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
                  .text(ownerUserID), .text(graphID), .integer(version), .integer(version), .text(status), .integer(Self.now())])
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

    func workspaceConversationID(owner: String, room: String) async throws -> String? {
        try await conversations.existingConversationID(ownerUserID: owner, binding: .directRoom(room))
    }
    let projectService: NativeLocalProjectsService
    let connector: NativeLocalConnectorService?
    let groupChat: NativeAgentGroupChatService
    let releaseRun: @Sendable (String) async -> Void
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
    // Actor reentrancy can admit another retry between Host commit and publication.
    var retryingGraphs: Set<String> = []
    var changingPause: Set<DirectRoomKey> = []
    private var pendingDrains: [String: DrainRequest] = [:]
    private var retryFinishedGraphs: [String: Set<String>] = [:]

    public init(
        host: any LocalAgentHostClientServicing,
        conversations: NativeLocalAgentProjectConversationService,
        projects: NativeLocalProjectsService,
        groupChat: NativeAgentGroupChatService,
        connector: NativeLocalConnectorService? = nil,
        releaseRun: @escaping @Sendable (String) async -> Void = { _ in },
        wakeWorker: @escaping @Sendable () async -> Void
    ) {
        client = .init(host: host)
        remoteClient = .init(host: host)
        controls = .init(host: host)
        self.conversations = conversations
        projectService = projects
        self.connector = connector
        self.groupChat = groupChat
        self.releaseRun = releaseRun
        self.wakeWorker = wakeWorker
    }

    public func start(
        context: LocalAgentChatRunContext, project: ProjectAgentMessageProject?, call: AgentToolCall
    ) async throws -> AgentToolOutcome {
        let store = try await groupChat.store()
        guard call.name == LocalAgentTaskTools.startTaskName, context.messageTools.contains(.taskExecution),
              let selection = context.selectedProjects,
              selection.isEmpty ? project == nil : project.map(selection.contains) == true,
              let run = try await store.run(ownerUserID: context.ownerUserID, deliveryID: context.deliveryID),
              run.context == context,
              let delivery = try await store.delivery(ownerUserID: context.ownerUserID, deliveryID: context.deliveryID),
              delivery.status == .running, delivery.targetAgentID == context.agentID,
              delivery.roomID == context.roomID, delivery.messageID == context.triggerMessageID,
              let trigger = try await store.message(
                ownerUserID: context.ownerUserID, roomID: context.roomID, messageID: context.triggerMessageID
              ), context.isGroupChat || (trigger.senderKind == .human && trigger.senderID == context.ownerUserID),
              trigger.selectedProjects == selection else {
            return .failure("任务范围与当前消息不匹配。")
        }

        if delivery.triggerKind == .directTaskResult {
            do {
                try await verifyTaskResult(context, store: store, forDispatch: true)
            } catch let error as DirectTaskDecisionError { return .failure(error.message) }
        }
        guard try await store.hasMessageGrant(.taskExecution, context: context) else {
            return .failure("任务授权已变化。")
        }
        var arguments = try LocalAgentChatToolProvider.arguments(call)
        if delivery.triggerKind == .directTaskResult {
            do { arguments = try DirectTaskDecisions.resultArguments(arguments) }
            catch let error as DirectTaskDecisionError { return .failure(error.message) }
            if let previous = try LocalAgentChatToolProvider.optionalString(arguments, key: "continue_task_ref") {
                guard try await store.currentTaskResult(context)?.request.graphID == previous else {
                    return .failure("接续对象与当前任务回执不匹配。")
                }
                arguments.removeValue(forKey: "continue_task_ref")
            }
        }
        let slot = try LocalAgentChatToolProvider.optionalInteger(arguments, key: "project_slot")
        let expectedSlot = project.flatMap { context.projectSlot($0.id) }
        guard slot == nil ? selection.count <= 1 : slot.map(Int.init) == expectedSlot else {
            return .failure("任务目标与本轮项目编号不匹配。")
        }
        let composeProjects: [ProjectAgentMessageProject]?
        do {
            composeProjects = try LocalAgentTaskTools.composeProjects(arguments, context: context, project: project)
        } catch {
            return .failure("Compose 只读依赖必须是本轮选择的其他项目编号，不能重复。")
        }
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
        let criteria = try LocalAgentChatToolProvider.optionalStringArray(arguments, key: "acceptance_criteria")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        let environment = try LocalAgentChatToolProvider.optionalString(arguments, key: "environment")?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard criteria.count <= 12, Set(criteria).count == criteria.count,
              criteria.allSatisfy({ (1...500).contains($0.count) }),
              (environment.map { (1...240).contains($0.count) && !VoicePrivacy.sensitive($0) } ?? true) else {
            return .failure("请提供可核对的验收条件和不含凭据的环境说明。")
        }
        let capabilities = try LocalAgentChatToolProvider.optionalStringArray(arguments, key: "capabilities")
        let supported = LocalAgentTaskTools.capabilities(for: context)
        var fields: Set<String> = ["title", "objective", "capabilities", "suggested_method", "acceptance_criteria", "environment", "remote_target", "replaces", "keep_task_refs"]
        if project != nil {
            fields.insert("project_slot")
            if supported["terminal"] != nil { fields.insert("terminal_directory") }
            if context.messageTools.contains(.personalTools) { fields.insert("file_scope") }
        }
        fields.formUnion(["continue_task_ref", "independent"])
        if composeProjects != nil { fields.insert("compose_read_slots") }
        if supported["terminal"] == nil { fields.remove("remote_target") }
        else { fields.insert("reuse_remote_target") }
        guard capabilities.allSatisfy({ supported[$0] != nil }),
              Set(arguments.keys).isSubset(of: fields) else {
            return .failure("任务请求超出了本轮授权范围。")
        }
        let identity = try AgentTaskCallIdentity(context: context, project: project, call: call, arguments: arguments)
        let graphID = identity.key
        let prior: LocalAgentDirectTaskRequest?
        do {
            prior = try await store.resolveTaskCall(identity, context: context, project: project)
        } catch let error as DirectTaskDecisionError {
            return .failure(error.message)
        }
        if let saved = prior {
            // Replaying an acknowledged tool call is a read, even if the Host
            // has since pruned the graph. Never create another execution.
            if saved.source != context { return try existingTaskReference(saved, context: context) }
            if try await store.directTaskWasPublished(owner: context.ownerUserID, graphID: saved.graphID) {
                return try existingTaskReference(saved, context: context)
            }
            return try await submitDirectTask(saved, store: store)
        }

        var kinds = Set(capabilities.compactMap { supported[$0] })
        if let terminal = supported["terminal"] { kinds.insert(terminal) }
        var remoteTarget: DirectTaskRemoteTarget?
        var remoteLabel = try LocalAgentChatToolProvider.optionalString(arguments, key: "remote_target")?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let reuseRemote = try LocalAgentChatToolProvider.optionalBoolean(arguments, key: "reuse_remote_target") == true
        if reuseRemote && (remoteLabel != nil || trigger.causationID?.hasPrefix("voice-task-") == true) {
            return .failure("接续远程任务须沿用同一项目中的唯一历史目标，不能同时指定新目标或更改语音任务。")
        }
        let predecessor: LocalAgentDirectTaskRequest?
        do {
            predecessor = try await voicePredecessor(context: context, trigger: trigger, project: project,
                                                     label: remoteLabel, requestedKinds: kinds, store: store)
        } catch is CancellationError { throw CancellationError() }
        catch { return .failure("无法核实原任务的项目、权限、远程连接或执行版本，请重新确认更正范围。") }
        if let predecessor {
            guard (composeProjects ?? []).allSatisfy({ predecessor.composeReadProjects?.contains($0) == true }) else {
                return .failure("不能扩大原任务的 Compose 文件范围。")
            }
            remoteLabel = predecessor.remoteLabel
            remoteTarget = predecessor.remoteTarget
            if remoteTarget != nil { kinds.insert("RemoteConnectionController") }
        } else if remoteLabel != nil || reuseRemote {
            do {
                let connections = try await remoteClient.list(ownerUserID: context.ownerUserID)
                if let label = remoteLabel {
                    remoteTarget = try await store.resolveDirectRemoteTarget(
                        label, context: context, trigger: trigger, project: project, connections: connections
                    )
                } else {
                    let previous = try await store.previousRemoteTarget(
                        context: context, trigger: trigger, project: project, connections: connections
                    )
                    remoteLabel = previous.0
                    remoteTarget = previous.1
                }
                kinds.insert("RemoteConnectionController")
            } catch let error as DirectTaskRemoteTarget.ResolutionError {
                return .failure(error.localizedDescription)
            }
        }
        let handoff = delivery.triggerKind == .directTaskResult
            ? try await store.taskHandoff(context, project: project, remote: remoteTarget) : nil
        var directory = try LocalAgentChatToolProvider.optionalString(arguments, key: "terminal_directory")
        var gitOriginPin: String?
        let conversationID: String
        let computerFileReadWrite: Bool
        if let project {
            let fileScope = try LocalAgentChatToolProvider.optionalString(arguments, key: "file_scope") ?? "project"
            guard ["project", "computer"].contains(fileScope) else { return .failure("文件范围无效。") }
            computerFileReadWrite = fileScope == "computer"
            if computerFileReadWrite {
                guard try await store.directMessageGrants(context)?.contains(LocalAgentPermission.computerFileReadWrite) == true,
                      predecessor == nil || predecessor?.computerFileReadWrite == true
                else { return .failure("当前任务没有整机文件授权。") }
            }
            kinds.insert("CodeMaintainerRead")
            let projectContext = try await projectService.pluginContext(ownerUserID: context.ownerUserID, projectID: project.id)
            if supported["terminal"] != nil {
                let root = try? await projectService.taskRoot(owner: context.ownerUserID, context: projectContext)
                if let path = directory ?? handoff?.directory, path != "." {
                    let valid = root.map { TaskHandoff.validDirectory(path, root: $0) } ?? false
                    if !valid && directory != nil { return .failure("终端目录必须是项目内已有的相对目录。") }
                    directory = valid ? path : nil
                }
                // Snapshot before the first writable command. A continuation
                // cannot redirect desktop credentials by editing .git/config.
                if let root {
                    gitOriginPin = handoff?.originPin
                    if gitOriginPin == nil {
                        gitOriginPin = try? await ProjectGitTransport.captureOrigin(root: root)
                    }
                }
                try Task.checkCancellation()
            }
            conversationID = try await conversations.ensureBoundProject(
                ownerUserID: context.ownerUserID, projectID: project.id, name: projectContext.projectName ?? project.name
            )
        } else {
            let grants = try await store.directMessageGrants(context)
            computerFileReadWrite = grants?.contains(LocalAgentPermission.computerFileReadWrite) == true &&
                (predecessor == nil || predecessor?.computerFileReadWrite == true)
            conversationID = try await conversations.ensureBoundConversation(
                ownerUserID: context.ownerUserID, binding: .directRoom(context.roomID), name: "Agent"
            )
        }
        let targets: [DirectReplacement]
        do {
            let decisions = try DirectTaskDecisions(arguments)
            let access = DirectTaskAccess(project: project, computer: computerFileReadWrite,
                                          kinds: kinds, remote: remoteTarget?.id)
            targets = try await replacementTargets(decisions, context: context, project: project,
                                                   access: access, store: store)
        } catch let error as DirectTaskDecisionError {
            return .failure(error.message)
        }
        let models = try await controls.latestModels(ownerUserID: context.ownerUserID)
        guard let model = models.first(where: { $0.modelConfigRef == run.modelConfigID }) else {
            return .failure("当前 Agent 的模型尚未同步到后台任务运行时。")
        }
        let capability = try await controls.latestCapabilities(ownerUserID: context.ownerUserID, profileKey: "task_execution")
        let taskID = "agent-direct-task-" + graphID.dropFirst("agent-direct-graph-".count)
        let toolOptions: LocalAgentJSONValue = .object([
            "requires_execution": .bool(true),
            "enabled_builtin_kinds": .array(kinds.sorted().map(LocalAgentJSONValue.string)),
            // The dispatch payload grants no arbitrary MCP IDs or plugin versions.
            // The live broker resolves authorized plugins against the durable receipt on each call.
            "external_mcp_config_ids": .array([]),
            "plugin_hints": .array([]),
            "plugin_release_snapshots": .array([]),
        ])
        let language = run.checkpoint.agentPromptLanguage
        let profile = try await store.taskAgentProfile(context)
        let actorIdentity = run.identity ?? AgentIdentitySnapshot(profile)
        let work: AgentWorkBinding
        do {
            let priorRef = try LocalAgentChatToolProvider.optionalString(arguments, key: "continue_task_ref")
            let independent = try LocalAgentChatToolProvider.optionalBoolean(arguments, key: "independent") == true
            work = try await store.resolveWork(context, delivery: delivery, trigger: trigger, previous: priorRef,
                                               separate: independent ? graphID : nil, predecessor: predecessor)
        } catch let error as DirectTaskDecisionError { return .failure(error.message) }
        var instructions = LocalAgentPromptCatalog.render(
            .directTask, language: language, values: ["limit": String(AgentChatMediaFormat.maximumMessageMiB)]
        )
        if supported["terminal"] == nil {
            instructions += "\n" + LocalAgentPromptCatalog.render(.projectReadTask, language: language)
        }
        if let connector {
            let scope = try await store.taskToolScope(owner: context.ownerUserID, room: context.roomID, agent: context.agentID)
            instructions += await connector.taskCatalogSummary(owner: context.ownerUserID, scope: scope)
        }
        if project == nil || computerFileReadWrite {
            instructions += "\n" + LocalAgentPromptCatalog.render(
                computerFileReadWrite ? .taskComputerFiles : .taskWorkspace, language: language
            )
        }
        let goal = LocalAgentPromptCatalog.render(.taskGoal, language: language, values: ["objective": objective])
        let hint = suggestion.isEmpty ? nil : LocalAgentPromptCatalog.render(
            .taskMethod, language: language, values: ["suggestion": suggestion]
        )
        let environmentNote = environment.map { (language == .english ? "Test environment (context only) " : "验收环境（仅作背景）") + $0 }
        let prompt = [instructions, goal, environmentNote, hint].compactMap { $0 }.joined(separator: "\n\n")
        var input: [String: LocalAgentJSONValue] = [
            "objective": .string(objective),
            "prompt": .string(prompt),
            "description": .string(objective),
            "prompt_language": .string(language.rawValue),
            "source_user_message": .string(trigger.content),
            "source_sender_kind": .string(trigger.senderKind.rawValue),
            "source_conversation_id": .string(conversationID),
            "agent_direct_room_id": .string(context.roomID),
            "agent_direct_message_id": .string(trigger.id),
            "agent_id": .string(context.agentID),
            "agent_identity": actorIdentity.taskIdentity(context),
            "agent_work": try await store.workContext(work, context: context, project: project, remote: remoteTarget,
                                                     excluding: handoff == nil ? nil : delivery.deduplicationKey),
            "acceptance_report_version": .number(1),
            "tool_options": toolOptions,
        ]
        // These permissions are enforced by the native broker and are not
        // otherwise present in the Host input. The digest grants no authority.
        if composeProjects != nil || computerFileReadWrite || remoteTarget != nil {
            let scope = [String(computerFileReadWrite), String(remoteTarget?.version ?? 0)]
                + (composeProjects ?? []).map(\.id).sorted()
            let encoded = try JSONEncoder().encode(scope)
            input["agent_scope_digest"] = .string(NativePluginManifestLoader.sha256(String(decoding: encoded, as: UTF8.self)))
        }
        if !suggestion.isEmpty, !VoicePrivacy.sensitive(suggestion) {
            input["agent_suggested_method"] = .string(suggestion)
        }
        if !criteria.isEmpty {
            input["acceptance_criteria"] = .array(criteria.map(LocalAgentJSONValue.string))
        }
        if let project {
            input["project_id"] = .string(project.id)
            input["project_name"] = .string(project.name)
            if let directory, directory != "." { input["terminal_directory"] = .string(directory) }
            if let gitOriginPin { input["project_git_origin_sha256"] = .string(gitOriginPin) }
        }
        if let handoff { input["agent_handoff"] = handoff.value }
        if !targets.isEmpty {
            input["supersedes_task_ids"] = .array(targets.map { .string($0.taskID) })
            input["direct_replacement_versions"] = .array(targets.map { .number(Double($0.version)) })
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
            signature: identity.signature, command: command, remoteTarget: remoteTarget, remoteLabel: remoteLabel, environment: environment,
            composeReadProjects: composeProjects, work: work
        )
        let saved: LocalAgentDirectTaskRequest
        do {
            guard let admitted = try await store.resolveTaskCall(
                identity, context: context, project: project, inserting: request
            ) else { throw AgentGroupChatError.conflict }
            saved = admitted
        } catch let error as DirectTaskDecisionError {
            return .failure(error.message)
        }
        if saved.source != context { return try existingTaskReference(saved, context: context) }
        await groupChat.publishChange(.init(
            ownerUserID: context.ownerUserID, roomID: context.roomID, agentID: context.agentID, kind: .roomUpdated
        ))
        return try await submitDirectTask(saved, store: store)
    }

    private func existingTaskReference(
        _ saved: LocalAgentDirectTaskRequest, context: LocalAgentChatRunContext
    ) throws -> AgentToolOutcome {
        var receipt: [String: LocalAgentJSONValue] = [
            "task_ref": .string(saved.graphID), "same_request": .bool(true),
            "instruction": .string("该任务已有记录，未重复派发。用 agent_project_get_task 核实当前状态。")
        ]
        if let id = saved.project?.id, let slot = context.projectSlot(id) {
            receipt["project_slot"] = .number(Double(slot))
            if !VoicePrivacy.sensitive(saved.displayName) { receipt["project"] = .string(saved.displayName) }
        }
        return try LocalAgentChatToolProvider.outcome(receipt)
    }

    public func activity(ownerUserID: String, agentID: String, includeHistory: Bool = true) async throws -> [LocalAgentDirectTaskActivity] {
        let store = try await groupChat.store()
        let requests = try await store.directTaskRequests(ownerUserID: ownerUserID, agentID: agentID, includeHistory: includeHistory)
        guard !requests.isEmpty else { return [] }
        let held = try await store.pausedDirectRoomIDs(ownerUserID: ownerUserID)
        var roomStates: [String: DirectRoomExecutionState] = [:]
        for id in Set(requests.map { $0.0.source.roomID }).intersection(held) {
            roomStates[id] = try await executionState(ownerUserID: ownerUserID, roomID: id, reconcile: false)
        }
        return try await activitySummaries(requests, owner: ownerUserID, agent: agentID, roomStates: roomStates)
    }

    // Creation, retry and lookup describe the same ownership and status. Ending a
    // communication cycle does not stop the independently scheduled task.
    func taskFacts(
        _ request: LocalAgentDirectTaskRequest, task: LocalAgentTaskRecord, context: LocalAgentChatRunContext
    ) -> [String: LocalAgentJSONValue] {
        var facts: [String: LocalAgentJSONValue] = [
            "task_ref": .string(request.graphID), "status": .string(task.status),
            "status_scope": .string("task_execution"), "assignment_origin": .string("agent"),
            "version": .number(Double(task.version)),
            "same_request": .bool(request.source.triggerMessageID == context.triggerMessageID)
        ]
        if !VoicePrivacy.sensitive(task.title) { facts["title"] = .string(task.title) }
        if request.project != nil, !VoicePrivacy.sensitive(request.displayName) { facts["project"] = .string(request.displayName) }
        if let project = request.project, let slot = context.projectSlot(project.id) {
            facts["project_slot"] = .number(Double(slot))
        } else if request.project != nil || context.selectedProjects?.isEmpty == false {
            facts["control_only"] = .bool(true)
            facts["retryable"] = .bool(false)
            return facts
        }
        facts["remote_bound"] = .bool(request.remoteTarget != nil)
        if let work = request.work { facts["work_ref"] = .string(work.ref) }
        if let directory = request.terminalDirectory { facts["terminal_directory"] = .string(directory) }
        if request.source.hasSameReportingScope(as: context.selectedProjects),
           case let .string(method)? = request.input?["agent_suggested_method"], !VoicePrivacy.sensitive(method) {
            facts["suggested_method"] = .string(DirectTaskInboxItem.preview(method, limit: 600))
        }
        if case let .string(objective)? = request.input?["objective"], !VoicePrivacy.sensitive(objective) {
            facts["objective_preview"] = .string(String(objective.prefix(400)))
        }
        facts["updated_at_unix_ms"] = .number(Double(task.updatedAtUnixMs))
        facts["attempt_finished"] = .bool(AgentTaskState.ended(task.status))
        facts["started"] = .bool(task.activeRunID != nil || task.terminalRunID != nil)
        if let environment = request.environment, !VoicePrivacy.sensitive(environment) {
            facts["environment"] = .string(environment)
        }
        if case let .array(criteria)? = request.input?["acceptance_criteria"] {
            facts["acceptance_criteria"] = .array(criteria.filter {
                if case let .string(text) = $0 { return !VoicePrivacy.sensitive(text) }
                return false
            })
        }
        if case let .object(input) = task.input, case let .array(attempts)? = input["retry_instructions"],
           case let .string(latest)? = attempts.last {
            let change = latest.components(separatedBy: AgentTaskToolScope.catalogPrefix)[0]
            if !VoicePrivacy.sensitive(change) {
                facts["latest_instruction"] = .string(DirectTaskInboxItem.preview(DirectTaskReplan.proposedMethod(change), limit: 600))
            }
        }
        if AgentTaskState.active(task.status) {
            facts["result_delivery"] = .string("automatic_wake")
            let phase: String
            if task.activeRunID != nil {
                phase = "执行已启动，按最新进度核实成果。"
            } else if task.displayStatus == "waiting_for_project" {
                phase = "正在等待同一项目的冲突操作释放资源，尚未启动。"
                facts["waiting_for"] = .string("project_lock")
            } else {
                phase = task.status == "pending" ? "等待前置条件，尚未启动。" : "本次快照为 ready。只确认已提交，不据此断言仍在排队。"
            }
            facts["instruction"] = .string(phase + "若剩余工作依赖该结果，用 agent_cycle_complete 结束本轮沟通。结果会自动唤醒你。")
        }
        return facts
    }

    /// Revalidate source message, project, agent and graph. Never create work
    /// during cancellation, or cancel a different version after a retry.
    func cancelVoiceProject(_ request: LocalAgentDirectTaskRequest, expectedVersion: UInt64? = nil) async throws -> VoiceTaskStatus {
        let graph = try await ensureGraph(request, createIfMissing: false)
        let task = graph.tasks[0]
        switch task.status {
        case "succeeded": return .completed
        case "failed": return .failed
        case "blocked": return .needsReview
        case "cancelled": return .cancelled
        default: break
        }
        let store = try await groupChat.store()
        _ = try await cancelVerified(request, version: expectedVersion ?? task.version, origin: .voice, store: store)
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
            let store = try await groupChat.store()
            guard try await store.activeDirectTaskProfile(request) != nil else {
                throw AgentGroupChatError.permissionDenied
            }
            do {
                if try await store.readDelivery(ownerUserID: owner, deliveryID: request.source.deliveryID)?.triggerKind == .directTaskResult {
                    try await verifyTaskResult(request.source, store: store, forDispatch: true)
                }
            } catch let error as DirectTaskDecisionError {
                try await store.discardRejectedDispatch(request)
                throw error
            }
            do {
                graph = try await client.createGraph(request.command)
            } catch NativeLocalAgentHostError.hostError(let code, _, let retryable)
                where (!retryable && ["invalid_request", "invalid_command"].contains(code))
                    || code == "conflict" {
                // A concurrent drain can win. Only clear a definitive rejection after
                // confirming that the Host has no graph. Keep uncertain writes for recovery.
                do {
                    graph = try await client.graph(ownerUserID: owner, graphID: request.graphID)
                } catch NativeLocalAgentHostError.hostError("not_found", _, _) {
                    try await store.discardRejectedDispatch(request)
                    if code == "conflict" {
                        if request.input?["supersedes_task_ids"] != nil { throw AgentGroupChatError.conflict }
                        throw DirectTaskDecisionError("执行端检测到派发冲突，请用 agent_project_get_task 核实原任务，不要重复创建。")
                    }
                    throw DirectTaskDecisionError("执行端拒绝了任务参数，任务未创建。请检查输入长度和参数后再提交。")
                }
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
            LocalAgentEventRecord.runOutcomeEvents.contains($0.eventType)
                || ["task_state_reconciled", "task_graph_created", "tool_batch_completed"].contains($0.eventType)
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
        try await recoverWorkUpdates(owner: ownerUserID, store: store)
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
        } catch AgentGroupChatError.permissionDenied {
            // An archived room cannot receive a cancellation message.
            try await store.recordDirectTaskPublication(
                ownerUserID: owner, graphID: request.graphID, status: "cancelled", version: 1, finished: true
            )
            return
        }
        let task = graph.tasks[0]
        if publication.pendingResume {
            guard !retryingGraphs.contains(request.graphID) else { return }
            try await store.reconcileResume(request, task: task)
        }
        let finished = AgentTaskState.ended(task.status)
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
                    request, version: task.version, status: "running-v\(task.version)", content: "**\(task.title) · 准备重试**", store: store
                )
            }
            if task.status == "running" && !alreadyPublished {
                try await publish(
                    request, version: task.version, status: "running-v\(task.version)", content: "**\(task.title) · 开始执行**", store: store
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
        // Resolve an explicit alternative before publishing. A question or an
        // available plugin alone supplies no new input to the executor.
        if (!publication.finished || publication.pendingResume), let run, issue.hasAlternative, AgentTaskState.allowsRetry(task.status),
           try await canResume(request, store: store),
           let instruction = try await recoveryInstructionIfAvailable(issue, task: task, run: run) {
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
        case "succeeded": "执行已结束"
        case "failed": "执行失败"
        default: issue.label
        }
        let detail = issue.diagnostic ?? run?.terminalOutcome?.conversationDisplayText
        let finalText = detail.flatMap { $0.isEmpty ? nil : $0 }
            ?? task.displayResultSummary ?? issue.evidence
        let question = issue.question.flatMap { finalText?.contains($0) == true ? nil : $0 }
        let content = ["**\(task.title) · \(label)**", finalText, question].compactMap { $0 }.joined(separator: "\n\n")
        if try await store.publishDirectTaskResult(request, status: task.status, version: task.version, content: content) {
            await notifyRoom(request.source)
        }
    }

    private func recoveryInstructionIfAvailable(
        _ issue: DirectTaskIssue, task: LocalAgentTaskRecord, run: LocalAgentRunRecord
    ) async throws -> String? {
        do {
            let history = try await client.runs(ownerUserID: task.ownerUserID, taskID: task.taskID)
            return issue.recoveryInstruction(for: task, run: run, history: history)
        } catch is CancellationError { throw CancellationError() }
        catch {
            // Missing history precludes automatic retry, not delivery of the saved result.
            try Task.checkCancellation()
            return nil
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
                        request, version: task.version, status: "progress-\(event.cursor)",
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
        _ request: LocalAgentDirectTaskRequest, version: UInt64, status: String, content: String, store: PostgresAgentGroupChatStore
    ) async throws {
        if try await store.publishDirectProgress(request, version: version, status: status, content: content) {
            await notifyRoom(request.source)
        }
    }

    func notifyRoom(_ source: LocalAgentChatRunContext) async {
        await groupChat.publishChange(.init(ownerUserID: source.ownerUserID, roomID: source.roomID,
                                            agentID: source.agentID, kind: .roomUpdated))
    }

}
