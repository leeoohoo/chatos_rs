import ChatOSCodeReadWorkerClient
import ChatOSCore
import Foundation

protocol NativeLocalAgentProjectToolExecuting: Sendable {
    func execute(
        ownerUserID: String,
        invocation: LocalAgentToolInvocationRecord
    ) async throws -> LocalAgentJSONValue
    func release(runID: String) async
    func reset() async
}

extension NativeLocalAgentProjectToolExecuting {
    func release(runID _: String) async {}
}

struct NativeLocalAgentTaskExecutionContext: Sendable {
    let conversationID: String
    let projectID: String?
    let applicationContext: LocalConnectorPluginApplicationContext
    let resolvedPath: NativeResolvedProjectPath?
    let executionRootURL: URL
    let workspaceScopeID: String
    let toolAuthorization: NativeLocalAgentTaskToolAuthorization
    let remoteConnectionID: String?
    let requirementPlan: NativeMCPCodeWriteAuthoritativePlan?
    let sourceRunID: String?
    let composeReadRoots: [String]
    let toolScope: AgentTaskToolScope?
    let directFileScope: DirectTaskFileScope?

    init(
        conversationID: String,
        projectID: String?,
        applicationContext: LocalConnectorPluginApplicationContext,
        resolvedPath: NativeResolvedProjectPath?,
        executionRootURL: URL,
        workspaceScopeID: String,
        toolAuthorization: NativeLocalAgentTaskToolAuthorization,
        remoteConnectionID: String? = nil,
        requirementPlan: NativeMCPCodeWriteAuthoritativePlan? = nil,
        sourceRunID: String? = nil,
        composeReadRoots: [String] = [],
        toolScope: AgentTaskToolScope? = nil,
        directFileScope: DirectTaskFileScope? = nil
    ) {
        self.conversationID = conversationID
        self.projectID = projectID
        self.applicationContext = applicationContext
        self.resolvedPath = resolvedPath
        self.executionRootURL = executionRootURL
        self.workspaceScopeID = workspaceScopeID
        self.toolAuthorization = toolAuthorization
        self.remoteConnectionID = remoteConnectionID
        self.requirementPlan = requirementPlan
        self.sourceRunID = sourceRunID
        self.composeReadRoots = composeReadRoots
        self.toolScope = toolScope
        self.directFileScope = directFileScope
    }

    func requireProject() throws -> NativeResolvedProjectPath {
        guard let resolvedPath, projectID != nil else {
            throw NativeLocalAgentPlatformToolError.projectUnavailable
        }
        return resolvedPath
    }

    var executionWorkspace: LocalConnectorWorkspace {
        if let resolvedPath { return resolvedPath.workspace }
        return .init(
            id: workspaceScopeID,
            alias: "Conversation Workspace",
            absoluteRoot: executionRootURL.path,
            fingerprint: NativePluginManifestLoader.sha256(
                workspaceScopeID + "\n" + executionRootURL.path
            )
        )
    }
}

struct NativeLocalAgentTaskToolAuthorization: Sendable {
    let requiresExecution: Bool
    let enabledBuiltinKinds: Set<String>
    let pluginSelectionIDs: Set<String>
    let pluginReleaseSnapshots: [String: NativeLocalAgentTaskPluginReleaseSnapshot]
    let ownedPaths: [String]
    let externalMCPConfigIDs: Set<String>

    init(
        requiresExecution: Bool,
        enabledBuiltinKinds: Set<String>,
        pluginSelectionIDs: Set<String>,
        pluginReleaseSnapshots: [String: NativeLocalAgentTaskPluginReleaseSnapshot] = [:],
        ownedPaths: [String] = [],
        externalMCPConfigIDs: Set<String> = []
    ) {
        self.requiresExecution = requiresExecution
        self.enabledBuiltinKinds = enabledBuiltinKinds
        self.pluginSelectionIDs = pluginSelectionIDs
        self.pluginReleaseSnapshots = pluginReleaseSnapshots
        self.ownedPaths = ownedPaths
        self.externalMCPConfigIDs = externalMCPConfigIDs
    }

    var capabilityBrokerEnabled: Bool {
        !pluginSelectionIDs.isEmpty || !brokerBuiltinCapabilities.isEmpty || !externalMCPConfigIDs.isEmpty
    }

    var allowsProjectWrite: Bool {
        requiresExecution && enabledBuiltinKinds.contains("CodeMaintainerWrite")
    }

    var brokerBuiltinCapabilities: Set<LocalAgentTodoBuiltinCapability> {
        var capabilities: Set<LocalAgentTodoBuiltinCapability> = []
        if enabledBuiltinKinds.contains("CodeMaintainerRead") {
            capabilities.insert(.projectRead)
        }
        if requiresExecution, enabledBuiltinKinds.contains("CodeMaintainerWrite") {
            capabilities.insert(.projectWrite)
        }
        if requiresExecution, enabledBuiltinKinds.contains("TerminalController") {
            capabilities.insert(.terminal)
        }
        if enabledBuiltinKinds.contains("RequirementSurveyRead") {
            capabilities.insert(.requirementSurveyRead)
        }
        if requiresExecution, enabledBuiltinKinds.contains("RequirementSurveyWrite") {
            capabilities.insert(.requirementSurveyWrite)
        }
        return capabilities
    }

    static func resolve(_ input: [String: LocalAgentJSONValue]) throws -> Self {
        let ownedPaths: [String]
        if let raw = input["owned_paths"] {
            guard case let .array(values) = raw else {
                throw NativeLocalAgentPlatformToolError.invalidRunContext
            }
            let paths = try values.map { value -> String in
                guard case let .string(path) = value else {
                    throw NativeLocalAgentPlatformToolError.invalidRunContext
                }
                return path
            }
            guard let validated = try? NativeMCPCodeWriteOwnership.validate(paths) else {
                throw NativeLocalAgentPlatformToolError.invalidRunContext
            }
            ownedPaths = validated
        } else {
            ownedPaths = []
        }
        guard case let .object(options)? = input["tool_options"] else {
            throw NativeLocalAgentPlatformToolError.invalidRunContext
        }
        guard case let .bool(requiresExecution)? = options["requires_execution"],
              case let .array(rawKinds)? = options["enabled_builtin_kinds"] else {
            throw NativeLocalAgentPlatformToolError.invalidRunContext
        }
        let kinds = try rawKinds.map { value -> String in
            guard case let .string(kind) = value else {
                throw NativeLocalAgentPlatformToolError.invalidRunContext
            }
            return kind
        }
        guard case let .array(hints)? = options["plugin_hints"] else {
            throw NativeLocalAgentPlatformToolError.invalidRunContext
        }
        let selectionIDs = try hints.map { hint -> String in
            guard case let .object(values) = hint,
                  case let .string(rawKey)? = values["plugin_key"],
                  case let .string(rawComponentKey)? = values["component_key"] else {
                throw NativeLocalAgentPlatformToolError.invalidRunContext
            }
            let key = rawKey.trimmingCharacters(in: .whitespacesAndNewlines)
            let componentKey = rawComponentKey.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !key.isEmpty, !componentKey.isEmpty else {
                throw NativeLocalAgentPlatformToolError.invalidRunContext
            }
            return Self.pluginSelectionID(pluginKey: key, componentKey: componentKey)
        }
        let pluginSelectionIDs = Set(selectionIDs)
        guard pluginSelectionIDs.count == selectionIDs.count else {
            throw NativeLocalAgentPlatformToolError.invalidRunContext
        }
        let rawSnapshots: [LocalAgentJSONValue]
        switch options["plugin_release_snapshots"] {
        case let .array(values):
            rawSnapshots = values
        case nil where pluginSelectionIDs.isEmpty:
            rawSnapshots = []
        default:
            throw NativeLocalAgentPlatformToolError.invalidRunContext
        }
        let snapshots = try rawSnapshots.map(NativeLocalAgentTaskPluginReleaseSnapshot.init(jsonValue:))
        let snapshotPairs = snapshots.map { Self.pluginSelectionID(pluginKey: $0.pluginKey, componentKey: $0.componentKey) }
        guard Set(snapshotPairs).count == snapshots.count,
              Set(snapshotPairs) == pluginSelectionIDs else {
            throw NativeLocalAgentPlatformToolError.invalidRunContext
        }
        let pluginReleaseSnapshots = Dictionary(uniqueKeysWithValues: zip(snapshotPairs, snapshots))
        let externalIDs: Set<String>
        if let raw = options["external_mcp_config_ids"] {
            guard case let .array(values) = raw else { throw NativeLocalAgentPlatformToolError.invalidRunContext }
            let ids = try values.map { value -> String in
                guard case let .string(id) = value, !id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    throw NativeLocalAgentPlatformToolError.invalidRunContext
                }
                return id
            }
            externalIDs = Set(ids)
            guard externalIDs.count == ids.count else { throw NativeLocalAgentPlatformToolError.invalidRunContext }
        } else { externalIDs = [] }
        return .init(
            requiresExecution: requiresExecution,
            enabledBuiltinKinds: Set(kinds),
            pluginSelectionIDs: pluginSelectionIDs,
            pluginReleaseSnapshots: pluginReleaseSnapshots,
            ownedPaths: ownedPaths,
            externalMCPConfigIDs: externalIDs
        )
    }

    static func pluginSelectionID(pluginKey: String, componentKey: String) -> String {
        "\(pluginKey)\u{0}\(componentKey)"
    }

    func allows(_ toolName: String) -> Bool {
        if NativeLocalAgentPlatformToolCatalog.projectReadOnlyToolNames.contains(toolName) {
            return enabledBuiltinKinds.contains("CodeMaintainerRead")
        }
        if NativeMCPCodeWriteStore.toolNames.contains(toolName) {
            return requiresExecution && enabledBuiltinKinds.contains("CodeMaintainerWrite")
        }
        if NativeLocalAgentPlatformToolCatalog.taskExecutionTerminalToolNames.contains(toolName) {
            return requiresExecution && enabledBuiltinKinds.contains("TerminalController")
        }
        if NativeAgentCapabilityBrokerToolCatalog.toolNames.contains(toolName) {
            return capabilityBrokerEnabled
        }
        if NativeLocalAgentPlatformToolCatalog.taskExecutionRemoteToolNames.contains(toolName) {
            guard enabledBuiltinKinds.contains("RemoteConnectionController") else { return false }
            if toolName == NativeLocalAgentPlatformToolCatalog.remoteConnectionToolPrefix + "import_staged_file" {
                return allowsProjectWrite && enabledBuiltinKinds.contains("TerminalController") && ownedPaths.isEmpty
            }
            return requiresExecution || NativeLocalAgentPlatformToolCatalog.taskExecutionRemoteReadOnlyToolNames.contains(toolName)
        }
        return false
    }
}

struct NativeLocalAgentProjectContextResolver: Sendable {
    private let runtime: NativeLocalAgentRuntimeClient
    private let conversations: NativeLocalAgentConversationClient
    private let projects: NativeLocalProjectsService
    private let connector: NativeLocalConnectorService
    private let groupChat: NativeAgentGroupChatService?

    init(
        host: any LocalAgentHostClientServicing,
        projects: NativeLocalProjectsService,
        connector: NativeLocalConnectorService,
        groupChat: NativeAgentGroupChatService? = nil
    ) {
        self.groupChat = groupChat
        runtime = .init(host: host)
        conversations = .init(host: host)
        self.projects = projects
        self.connector = connector
    }

    func resolve(
        ownerUserID: String,
        runID: String
    ) async throws -> NativeLocalAgentTaskExecutionContext {
        let run = try await runtime.run(ownerUserID: ownerUserID, runID: runID)
        guard run.ownerUserID == ownerUserID,
              case let .object(input) = run.input,
              let conversationID = Self.conversationID(input) else {
            throw NativeLocalAgentPlatformToolError.invalidRunContext
        }
        let detail = try await conversations.context(
            ownerUserID: ownerUserID,
            conversationID: conversationID,
            headerOnly: true
        )
        guard detail.conversation.ownerUserID == ownerUserID else {
            throw NativeLocalAgentPlatformToolError.invalidRunContext
        }
        let authorization: NativeLocalAgentTaskToolAuthorization
        do {
            authorization = try NativeLocalAgentTaskToolAuthorization.resolve(input)
        } catch NativeLocalAgentPlatformToolError.invalidRunContext {
            throw NativeLocalAgentPlatformToolError.invalidTaskToolOptions
        }
        var toolScope: AgentTaskToolScope?
        if input["agent_direct_room_id"] != nil || input["team_executor_context"] != nil {
            guard let groupChat else { throw NativeLocalAgentPlatformToolError.capabilityNotSelected }
            toolScope = try await groupChat.store().taskToolScope(run: run)
        }
        var directFileScope: DirectTaskFileScope?
        if let binding = detail.conversation.resource, binding.isDirectRoom {
            guard let groupChat, await connector.state.user?.id == ownerUserID,
                  authorization.enabledBuiltinKinds == (toolScope?.remoteTarget == nil
                    ? ["TerminalController"] : ["TerminalController", "RemoteConnectionController"]),
                  authorization.requiresExecution,
                  let scope = try await groupChat.store().directTaskFileScope(run, binding: binding) else {
                throw NativeLocalAgentPlatformToolError.capabilityNotSelected
            }
            directFileScope = scope
        } else if input["agent_direct_room_id"] != nil {
            directFileScope = toolScope?.computerFiles == true ? .computer : .workspace
            guard await connector.state.user?.id == ownerUserID,
                  let binding = detail.conversation.resource, binding.kind == .project,
                  input["project_id"] == .string(binding.resourceID) else {
                throw NativeLocalAgentPlatformToolError.invalidRunContext
            }
        }
        let requirementPlan = try Self.requirementPlan(input)
        if detail.conversation.resource?.kind == .contact {
            let root: URL
            do {
                root = try await connector.taskExecutionConversationRoot(
                    ownerUserID: ownerUserID, conversationID: conversationID
                )
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                throw NativeLocalAgentPlatformToolError.projectToolRejected(
                    "无法打开会话工作目录，请检查数据盘是否已连接、目录是否可用。"
                )
            }
            return .init(
                conversationID: conversationID,
                projectID: nil,
                applicationContext: .device,
                resolvedPath: nil,
                executionRootURL: root,
                workspaceScopeID: "contact:" + NativePluginManifestLoader.sha256(
                    ownerUserID + "\n" + conversationID
                ),
                toolAuthorization: authorization,
                remoteConnectionID: Self.string("remote_connection_id", in: input),
                requirementPlan: requirementPlan,
                toolScope: toolScope, directFileScope: directFileScope
            )
        }
        let projectID: String
        if let resource = detail.conversation.resource {
            projectID = resource.resourceID
        } else if let executorProjectID = Self.teamExecutorProjectID(
            input,
            conversationID: conversationID
        ) {
            projectID = executorProjectID
        } else {
            throw NativeLocalAgentPlatformToolError.invalidRunContext
        }
        let context = try await projects.pluginContext(
            ownerUserID: ownerUserID,
            projectID: projectID
        )
        guard let projectRoot = context.projectRoot else {
            throw NativeLocalAgentPlatformToolError.projectUnavailable
        }
        let resolvedPath = try await connector.resolveProjectPath(projectRoot)
        var readRoots: [String] = []
        for peer in toolScope?.composeReadProjects ?? [] where peer.id != projectID {
            if let peerContext = try? await projects.pluginContext(ownerUserID: ownerUserID, projectID: peer.id),
               let root = peerContext.projectRoot, peerContext.projectID == peer.id,
               let resolved = try? await connector.resolveProjectPath(root) {
                readRoots.append(resolved.absoluteURL.path)
            }
        }
        return .init(
            conversationID: conversationID,
            projectID: projectID,
            applicationContext: context,
            resolvedPath: resolvedPath,
            executionRootURL: resolvedPath.absoluteURL,
            workspaceScopeID: resolvedPath.workspace.id,
            toolAuthorization: authorization,
            remoteConnectionID: Self.string("remote_connection_id", in: input),
            requirementPlan: requirementPlan,
            sourceRunID: Self.string("source_run_id", in: input), composeReadRoots: readRoots,
            toolScope: toolScope, directFileScope: directFileScope
        )
    }

    private static func requirementPlan(
        _ input: [String: LocalAgentJSONValue]
    ) throws -> NativeMCPCodeWriteAuthoritativePlan? {
        guard case let .object(binding)? = input["requirement_plan"] else { return nil }
        guard case let .object(snapshot)? = binding["snapshot"],
              case let .string(planID)? = snapshot["plan_id"],
              case let .number(revisionNumber)? = snapshot["revision"],
              case let .string(markdown)? = snapshot["markdown"],
              case let .string(sha256)? = binding["markdown_sha256"],
              revisionNumber.rounded() == revisionNumber,
              revisionNumber >= 1,
              revisionNumber <= Double(Int.max),
              NativePluginManifestLoader.sha256(markdown) == sha256 else {
            throw NativeLocalAgentPlatformToolError.invalidRunContext
        }
        return .init(
            planID: planID,
            revision: Int(revisionNumber),
            markdown: markdown,
            sha256: sha256
        )
    }

    private static func conversationID(
        _ input: [String: LocalAgentJSONValue]
    ) -> String? {
        for key in ["source_conversation_id", "conversation_id"] {
            if case let .string(value)? = input[key], !value.isEmpty { return value }
        }
        return nil
    }

    private static func string(
        _ key: String,
        in input: [String: LocalAgentJSONValue]
    ) -> String? {
        guard case let .string(value)? = input[key] else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private static func teamExecutorProjectID(
        _ input: [String: LocalAgentJSONValue],
        conversationID: String
    ) -> String? {
        guard case let .object(executor)? = input["team_executor_context"],
              case let .object(identity)? = input["agent_execution_context"],
              executor["schema_version"] == .number(1),
              identity["schema_version"] == .number(2),
              let deliveryID = string(executor["delivery_id"]),
              let teamID = string(executor["team_id"]),
              let agentID = string(executor["agent_id"]),
              let projectID = string(executor["project_id"]),
              string(input["project_id"]) == projectID,
              string(identity["room_id"]) == teamID,
              string(identity["agent_id"]) == agentID,
              string(identity["project_id"]) == projectID,
              conversationID == "agent-team-executor-\(deliveryID)" else {
            return nil
        }
        return projectID
    }

    private static func string(_ value: LocalAgentJSONValue?) -> String? {
        guard case let .string(value)? = value else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}

struct NativeLocalAgentProjectToolExecutor: NativeLocalAgentProjectToolExecuting, Sendable {
    private let contextResolver: NativeLocalAgentProjectContextResolver
    private let writeStore: NativeMCPCodeWriteStore
    private let terminalStore: NativeLocalAgentTerminalStore
    private let codeReadWorker: any CodeReadWorkerExecuting
    private let fileReads = NativeTaskFileReadCache()
    private let pluginTools: NativeLocalAgentPluginToolExecutor
    private let remoteJobs = NativeRemoteJobs()
    private let remoteConnections: NativeMCPRemoteConnectionController?
    private let remoteClient: NativeLocalAgentRemoteConnectionClient
    private let gitService: NativeProjectGitService

    init(
        host: any LocalAgentHostClientServicing,
        projects: NativeLocalProjectsService,
        connector: NativeLocalConnectorService,
        groupChat: NativeAgentGroupChatService? = nil,
        remoteConnectionProvider: (any NativeRemoteConnectionRuntimeProviding)? = nil,
        writeStore: NativeMCPCodeWriteStore = .init(),
        terminalStore: NativeLocalAgentTerminalStore = .init(),
        codeReadWorker: any CodeReadWorkerExecuting = CodeReadWorkerProcessClient.shared
    ) {
        contextResolver = .init(host: host, projects: projects, connector: connector, groupChat: groupChat)
        self.writeStore = writeStore
        self.terminalStore = terminalStore
        self.codeReadWorker = codeReadWorker
        gitService = .init(connector: connector)
        remoteClient = .init(host: host)
        pluginTools = .init(connector: connector, host: host)
        remoteConnections = remoteConnectionProvider.map {
            NativeMCPRemoteConnectionController(provider: $0)
        }
    }

    func execute(
        ownerUserID: String,
        invocation: LocalAgentToolInvocationRecord
    ) async throws -> LocalAgentJSONValue {
        guard NativeLocalAgentPlatformToolCatalog.taskExecutionToolNames.contains(
            invocation.toolName
        ), case let .object(arguments) = invocation.arguments else {
            throw NativeLocalAgentPlatformToolError.invalidArguments
        }
        let context: NativeLocalAgentTaskExecutionContext
        do {
            context = try await contextResolver.resolve(
                ownerUserID: ownerUserID,
                runID: invocation.runID
            )
            guard context.toolAuthorization.allows(invocation.toolName)
                    || (context.toolScope != nil && context.toolAuthorization.requiresExecution
                        && NativeAgentCapabilityBrokerToolCatalog.toolNames.contains(invocation.toolName)) else {
                throw NativeLocalAgentPlatformToolError.capabilityNotSelected
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as NativeLocalAgentPlatformToolError {
            throw error
        } catch {
            throw NativeLocalAgentPlatformToolError.projectUnavailable
        }
        do {
            let nativeArguments = arguments.mapValues(NativeJSONValue.init(local:))
            if NativeAgentCapabilityBrokerToolCatalog.toolNames.contains(invocation.toolName) {
                let result = try await pluginTools.execute(
                    ownerUserID: ownerUserID,
                    invocation: invocation,
                    context: context,
                    arguments: nativeArguments
                )
                return .init(native: result)
            }
            let result: NativeJSONValue
            if NativeMCPCodeWriteStore.toolNames.contains(invocation.toolName) {
                if invocation.toolName == "commit_edit_session" {
                    guard invocation.requiresApproval,
                          invocation.approvalStatus == "approved" else {
                        throw NativeLocalAgentPlatformToolError.approvalRequired
                    }
                }
                result = try await writeStore.call(
                    name: invocation.toolName,
                    arguments: nativeArguments,
                    scope: .init(
                        workspaceID: context.workspaceScopeID,
                        sessionID: context.conversationID,
                        runID: invocation.runID
                    ),
                    projectRoot: context.executionRootURL,
                    ownedPaths: context.toolAuthorization.ownedPaths,
                    authoritativePlan: context.requirementPlan
                )
            } else if NativeLocalAgentPlatformToolCatalog.taskExecutionTerminalToolNames.contains(
                invocation.toolName
            ) {
                result = try await executeTerminal(
                    ownerUserID: ownerUserID,
                    invocation: invocation,
                    arguments: nativeArguments,
                    context: context
                )
            } else if NativeLocalAgentPlatformToolCatalog.taskExecutionRemoteToolNames.contains(
                invocation.toolName
            ) {
                guard let remoteConnections else { throw NativeLocalAgentPlatformToolError.unsupportedTool }
                guard let remoteConnectionID = context.remoteConnectionID else {
                    throw NativeLocalAgentPlatformToolError.capabilityNotSelected
                }
                if let scope = context.toolScope {
                    guard let target = scope.remoteTarget, target.id == remoteConnectionID else {
                        throw NativeLocalAgentPlatformToolError.capabilityNotSelected
                    }
                    do {
                        let record = try await remoteClient.get(ownerUserID: ownerUserID, connectionID: target.id)
                        try target.validate(record, owner: ownerUserID)
                    } catch let error as NativeLocalAgentPlatformToolError {
                        throw error
                    } catch {
                        throw NativeLocalAgentPlatformToolError.projectToolRejected("远程连接校验失败，操作未执行。")
                    }
                }
                let upstreamName = String(invocation.toolName.dropFirst(
                    NativeLocalAgentPlatformToolCatalog.remoteConnectionToolPrefix.count
                ))
                if !NativeMCPRemoteConnectionController.readOnlyNames.contains(upstreamName) {
                    guard invocation.requiresApproval,
                          invocation.approvalStatus == "approved" else {
                        throw NativeLocalAgentPlatformToolError.approvalRequired
                    }
                }
                var boundArguments = nativeArguments
                boundArguments["connection_id"] = .string(remoteConnectionID)
                if upstreamName == "import_staged_file" { _ = try context.requireProject() }
                do {
                    result = try await remoteConnections.callScoped(
                        name: upstreamName, arguments: boundArguments,
                        scope: .init(owner: ownerUserID, workspace: context.workspaceScopeID,
                                     run: invocation.runID, connection: remoteConnectionID,
                                     version: context.toolScope?.remoteTarget?.version),
                        project: context.executionRootURL, jobs: remoteJobs
                    )
                } catch is CancellationError {
                    throw CancellationError()
                } catch let error as NativeMCPRemoteConnectionError {
                    throw error
                } catch {
                    throw NativeRemoteFailure.classify(error)
                }
            } else if NativeMCPProjectGitReadTools.toolNames.contains(invocation.toolName) {
                result = try await NativeMCPProjectGitReadTools.call(
                    service: gitService,
                    name: invocation.toolName,
                    arguments: nativeArguments,
                    projectRoot: context.executionRootURL
                )
            } else {
                guard NativeMCPCodeReadTools.workerToolNames.contains(invocation.toolName) else {
                    throw NativeLocalAgentPlatformToolError.projectToolFailed
                }
                if ["read_file_raw", "read_file_range", "read_file"].contains(invocation.toolName) {
                    result = try await fileReads.read(
                        ownerUserID: ownerUserID, invocation: invocation,
                        arguments: nativeArguments, context: context, worker: codeReadWorker
                    )
                } else {
                    result = try await NativeCodeReadWorkerBridge.execute(
                        name: invocation.toolName,
                        arguments: nativeArguments,
                        projectRoot: context.executionRootURL,
                        requestCWD: nil,
                        defaultToolRoot: nil,
                        client: codeReadWorker
                    )
                }
            }
            return .init(native: result)
        } catch let error as NativeLocalAgentPlatformToolError {
            throw error
        } catch let error as NativeRemoteFailure {
            throw error
        } catch let error as NativeMCPCodeWriteError {
            // Staging and pre-commit validation failures have no filesystem side effect.
            // Return the actionable diagnostic to the model so it can re-read and retry
            // instead of escalating an ordinary patch mismatch to Human review.
            if case .commitFailed = error {
                throw NativeLocalAgentPlatformToolError.projectToolFailed
            }
            throw NativeLocalAgentPlatformToolError.projectToolRejected(
                error.errorDescription ?? "The project edit was rejected before commit."
            )
        } catch let error as NativeMCPRemoteConnectionError
            where error.isKnownPreEffectFailure {
            // Argument validation and policy rejection happen before SSH is
            // allowed to mutate the remote host. Preserve an actionable,
            // bounded diagnostic so the model can correct its call instead of
            // incorrectly pausing the whole Run for Human side-effect review.
            throw NativeLocalAgentPlatformToolError.projectToolRejected(
                error.errorDescription ?? "The remote operation was rejected before execution."
            )
        } catch {
            // Tool and filesystem errors may contain real local paths or staged content.
            // Collapse them before the result crosses IPC and becomes model-visible.
            throw NativeLocalAgentPlatformToolError.projectToolFailed
        }
    }

    func reset() async {
        await remoteJobs.release()
        await fileReads.reset()
        await terminalStore.cancelAll()
        await pluginTools.reset()
    }

    func release(runID: String) async {
        await remoteJobs.release(runID: runID)
        await fileReads.release(runID: runID)
        _ = await terminalStore.cancel(ownerRunID: runID)
        _ = await writeStore.discard(runID: runID)
        await pluginTools.release(runID: runID)
    }

    private func executeTerminal(
        ownerUserID: String,
        invocation: LocalAgentToolInvocationRecord,
        arguments: [String: NativeJSONValue],
        context: NativeLocalAgentTaskExecutionContext
    ) async throws -> NativeJSONValue {
        let name = invocation.toolName
        if ["execute_command", "process_write", "process_kill"].contains(name) {
            guard invocation.requiresApproval,
                  invocation.approvalStatus == "approved" else {
                throw NativeLocalAgentPlatformToolError.approvalRequired
            }
        }
        let root = context.executionRootURL
        guard name == "execute_command" else {
            return try await terminalStore.call(
                name: name,
                arguments: arguments,
                projectRoot: root,
                ownerRunID: invocation.runID,
                restrictToWorkspace: context.directFileScope == .workspace,
                agentScope: context.toolScope?.terminalScope
            )
        }
        let command = NativeLocalAgentTerminalCommandResolver.resolve(arguments) ?? ""
        guard !command.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw NativeLocalAgentPlatformToolError.invalidField("command")
        }
        let purpose = NativeLocalAgentTerminalCommandResolver.purpose(arguments)
        let service = Self.string(arguments["service_name"])
        if arguments["service_name"] != nil {
            guard service != nil, context.toolScope?.terminalScope != nil else {
                throw NativeLocalAgentPlatformToolError.invalidField("service_name")
            }
        }
        let cwd = try NativeLocalAgentExecutionDirectoryResolver.resolve(
            Self.string(arguments["path"]) ?? context.toolScope?.terminalDirectory ?? ".",
            projectRoot: root, allowComputerFiles: context.directFileScope == .computer && arguments["path"] != nil
        )
        let duration = Self.number(arguments["timeout_ms"]) ?? Self.number(arguments["timeout"]).map { $0 * 1_000 }
        let timeout = duration.flatMap { Int(exactly: $0.rounded(.towardZero)) }
        if duration != nil && timeout == nil { throw NativeLocalAgentPlatformToolError.invalidField("timeout_ms") }
        var transport: ProjectCommandTransport?
        if case let .object(args) = invocation.arguments,
           let scope = try await ProjectTransportScope.resolve(args, context: context) {
            var ssh: ProjectCommandTransport.SSH?
            if let target = scope.target {
                guard let remoteConnections else { throw NativeLocalAgentPlatformToolError.capabilityNotSelected }
                do {
                    let draft = try await remoteConnections.provider.resolvedDraft(id: target.id)
                    let current = try await remoteClient.get(ownerUserID: ownerUserID, connectionID: target.id)
                    try target.validate(current, owner: ownerUserID)
                    guard let current, current.host == draft.host, current.port == draft.port,
                          current.username == draft.username else {
                        throw NativeLocalAgentPlatformToolError.capabilityNotSelected
                    }
                    ssh = ProjectCommandTransport.remote(draft)
                } catch is CancellationError { throw CancellationError() }
                catch { throw NativeLocalAgentPlatformToolError.projectToolRejected("绑定服务器已变更或凭据不可用，命令未执行。") }
            }
            transport = .init(git: scope.git, ssh: ssh)
        }
        try Task.checkCancellation()
        return try await terminalStore.execute(
            command: command,
            cwd: cwd,
            projectRoot: root,
            background: Self.bool(arguments["background"]) ?? false,
            timeoutMilliseconds: timeout,
            ownerRunID: invocation.runID,
            readOnlyProject: context.projectID != nil && !context.toolAuthorization.allowsProjectWrite,
            restrictToWorkspace: context.directFileScope == .workspace,
            projectDocker: context.projectID != nil, composeReadRoots: context.composeReadRoots,
            purpose: purpose, agentScope: context.toolScope?.terminalScope, serviceName: service, transport: transport
        )
    }

    private static func string(_ value: NativeJSONValue?) -> String? {
        guard case let .string(value)? = value else { return nil }
        return value
    }

    private static func number(_ value: NativeJSONValue?) -> Double? {
        guard case let .number(value)? = value else { return nil }
        return value
    }

    private static func bool(_ value: NativeJSONValue?) -> Bool? {
        guard case let .bool(value)? = value else { return nil }
        return value
    }
}

extension LocalAgentJSONValue {
    init(native value: NativeJSONValue) {
        switch value {
        case .null: self = .null
        case let .bool(value): self = .bool(value)
        case let .number(value): self = .number(value)
        case let .string(value): self = .string(value)
        case let .array(values): self = .array(values.map(Self.init(native:)))
        case let .object(values): self = .object(values.mapValues(Self.init(native:)))
        }
    }
}

extension NativeJSONValue {
    init(local value: LocalAgentJSONValue) {
        switch value {
        case .null: self = .null
        case let .bool(value): self = .bool(value)
        case let .number(value): self = .number(value)
        case let .string(value): self = .string(value)
        case let .array(values): self = .array(values.map(Self.init(local:)))
        case let .object(values): self = .object(values.mapValues(Self.init(local:)))
        }
    }
}
