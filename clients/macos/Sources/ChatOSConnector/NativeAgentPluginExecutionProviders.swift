import ChatOSAgentRuntime
import ChatOSCore
import Foundation

struct NativeAgentBuiltinToolProvider: AgentToolProvider, Sendable {
    private let service: NativeLocalConnectorService
    private let runContext: LocalAgentChatRunContext
    private let resolvedProject: NativeResolvedProjectPath
    private let allowedCapabilities: Set<LocalAgentTodoBuiltinCapability>
    private let lease: NativeAgentBuiltinRunLease

    init(
        service: NativeLocalConnectorService,
        runContext: LocalAgentChatRunContext,
        resolvedProject: NativeResolvedProjectPath,
        allowedCapabilities: Set<LocalAgentTodoBuiltinCapability>
    ) {
        self.service = service
        self.runContext = runContext
        self.resolvedProject = resolvedProject
        self.allowedCapabilities = allowedCapabilities
        self.lease = .init(service: service, runID: runContext.runID)
    }

    func definitions() async throws -> [AgentToolDefinition] {
        _ = lease
        return try Self.nativeDefinitions.filter { value in
            guard let name = value.jsonObject?["name"]?.jsonString else { return false }
            return allowedCapabilities.contains(Self.capability(for: name))
        }.map { value in
            guard let object = value.jsonObject,
                  let name = object["name"]?.jsonString,
                  let description = object["description"]?.jsonString,
                  let schema = object["inputSchema"] else {
                throw NativePluginRuntimeError.invalidMCPResponse("内置 MCP 工具定义无效")
            }
            let effect: AgentToolDefinition.Effect
            if NativeMCPCodeWriteStore.toolNames.contains(name) {
                effect = .write
            } else if NativeMCPTerminalStore.toolNames.contains(name) {
                effect = .terminal
            } else {
                effect = .readOnly
            }
            return .init(
                name: name,
                description: description,
                schema: try JSONEncoder().encode(schema),
                effect: effect,
                providerID: Self.providerID(for: name),
                skillBindingID: Self.skillBindingID(for: name)
            )
        }
    }

    func execute(_ call: AgentToolCall) async throws -> AgentToolOutcome {
        do {
            try Task.checkCancellation()
            guard allowedCapabilities.contains(Self.capability(for: call.name)) else {
                return .failure("这个 Todo 的可信执行计划没有授权该基础能力。")
            }
            let value = try JSONDecoder().decode(
                NativeJSONValue.self,
                from: Data(call.arguments.utf8)
            )
            guard case let .object(arguments) = value else {
                return .failure("内置 MCP 工具参数必须是 JSON 对象。")
            }
            let result = try await service.executeAgentBuiltinTool(
                callID: call.id,
                name: call.name,
                arguments: arguments,
                runContext: runContext,
                resolvedProject: resolvedProject
            )
            try Task.checkCancellation()
            let content = result.canonicalJSONString
            if call.name == "execute_command",
               let values = result.jsonObject,
               values["timed_out"]?.jsonBool == true
                || values["success"]?.jsonBool == false {
                return .failure(content)
            }
            return .init(content)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            return .failure(error.localizedDescription)
        }
    }

    private static let nativeDefinitions = NativeMCPCodeReadTools.toolDefinitions
        + NativeMCPProjectGitReadTools.toolDefinitions
        + NativeMCPCodeWriteStore.toolDefinitions
        + NativeMCPTerminalStore.toolDefinitions

    /// Enumerates every native model-visible builtin through the same metadata path used by the
    /// live provider. Migration remains audit-only until the report is complete for all families.
    static func skillCoverageReport() throws -> ToolSkillCoverageReport {
        let tools = try nativeDefinitions.map { value -> ToolSkillCoverageInput in
            guard let name = value.jsonObject?["name"]?.jsonString else {
                throw NativePluginRuntimeError.invalidMCPResponse("内置 MCP 工具定义缺少名称")
            }
            return .init(
                providerID: providerID(for: name),
                toolName: name,
                skillBindingID: skillBindingID(for: name)
            )
        }
        return ToolSkillCoverageCatalog.product.audit(tools)
    }

    private static func providerID(for toolName: String) -> String {
        if NativeMCPCodeWriteStore.toolNames.contains(toolName) {
            return ProductToolProviderID.projectWrite
        }
        if NativeMCPTerminalStore.toolNames.contains(toolName) {
            return ProductToolProviderID.terminal
        }
        return ProductToolProviderID.projectRead
    }

    private static func skillBindingID(for toolName: String) -> String? {
        switch toolName {
        case "read_file_raw", "read_file_range", "list_dir", "search_text", "read_file",
             "search_files", "open_file_in_pet", "project_git_snapshot", "project_git_diff":
            ProductToolSkillBindingID.projectRead
        case "open_edit_session", "stage_edit_batch", "commit_edit_session",
             "abort_edit_session":
            ProductToolSkillBindingID.projectWrite
        case "execute_command":
            ProductToolSkillBindingID.terminalCommandExecution
        case "get_recent_logs", "process_list", "process_poll", "process_log", "process_wait":
            ProductToolSkillBindingID.terminalProcessObservation
        case "process_write", "process_kill", "process":
            ProductToolSkillBindingID.terminalProcessControl
        default:
            nil
        }
    }

    private static func capability(for toolName: String) -> LocalAgentTodoBuiltinCapability {
        if NativeMCPCodeWriteStore.toolNames.contains(toolName) { return .projectWrite }
        if NativeMCPTerminalStore.toolNames.contains(toolName) { return .terminal }
        return .projectRead
    }
}

extension NativeLocalConnectorService {
    func executeAgentBuiltinTool(
        callID: String,
        name: String,
        arguments: [String: NativeJSONValue],
        runContext: LocalAgentChatRunContext,
        resolvedProject: NativeResolvedProjectPath
    ) async throws -> NativeJSONValue {
        guard runContext.ownerUserID == state.user?.id,
              !runContext.projectID.hasPrefix("direct:") else {
            throw NativePluginRuntimeError.invalidRequest("当前 Agent 会话没有绑定项目")
        }
        let projectRoot = resolvedProject.absoluteURL
        if NativeMCPProjectGitReadTools.toolNames.contains(name) {
            let result = try await NativeMCPProjectGitReadTools.call(
                service: NativeProjectGitService(connector: self),
                name: name,
                arguments: arguments,
                projectRoot: projectRoot
            )
            try await appendAgentBuiltinAudit(
                name: name,
                arguments: arguments,
                result: result,
                runContext: runContext
            )
            return result
        }
        if NativeMCPCodeReadTools.toolDefinitions.contains(where: {
            $0.jsonObject?["name"]?.jsonString == name
        }) {
            guard NativeMCPCodeReadTools.workerToolNames.contains(name) else {
                throw NativePluginRuntimeError.invalidRequest("Unsupported project read tool")
            }
            let result = try await NativeCodeReadWorkerBridge.execute(
                name: name,
                arguments: arguments,
                projectRoot: projectRoot,
                requestCWD: nil,
                defaultToolRoot: nil
            )
            try await appendAgentBuiltinAudit(
                name: name,
                arguments: arguments,
                result: result,
                runContext: runContext
            )
            return result
        }
        if NativeMCPCodeWriteStore.toolNames.contains(name) {
            // Reaching this branch already proves that this is a Todo executor whose immutable
            // execution plan selected `project_write`: the capability broker is only assembled
            // for executor runs and NativeAgentBuiltinToolProvider checks the selected capability
            // again before dispatch. Asking the global command-approval system here would be a
            // second, unrelated authorization that can strand an otherwise approved Todo at the
            // final commit step.
            try Task.checkCancellation()
            let result = try await mcpCodeWriteStore.call(
                name: name,
                arguments: arguments,
                scope: .init(
                    workspaceID: resolvedProject.workspace.id,
                    sessionID: runContext.roomID,
                    runID: runContext.runID
                ),
                projectRoot: projectRoot
            )
            try await appendAgentBuiltinAudit(
                name: name,
                arguments: arguments,
                result: result,
                runContext: runContext
            )
            return result
        }
        guard NativeMCPTerminalStore.toolNames.contains(name) else {
            throw NativePluginRuntimeError.invalidRequest("当前项目没有这个内置 MCP 工具")
        }
        if name != "execute_command" {
            return try await mcpTerminalStore.call(
                name: name,
                arguments: arguments,
                projectRoot: projectRoot
            )
        }
        let command = NativeLocalAgentTerminalCommandResolver.resolve(arguments) ?? ""
        guard !command.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw NativePluginRuntimeError.invalidRequest("终端命令不能为空")
        }
        guard let purpose = NativeLocalAgentTerminalCommandResolver.purpose(arguments) else {
            throw NativePluginRuntimeError.invalidRequest("终端命令必须提供 1 至 500 字的运行目的")
        }
        let cwd = try resolveDirectory(
            arguments["path"]?.jsonString ?? ".",
            relativeTo: projectRoot,
            workspace: resolvedProject.workspace
        )
        let shellArguments = ["-lc", command]
        let risk = NativeApprovalRiskEvaluator.evaluate(
            command: "/bin/zsh",
            arguments: shellArguments
        )
        let decision = await approvalDecision(
            requestID: callID,
            command: "/bin/zsh",
            arguments: shellArguments,
            cwd: cwd,
            projectRoot: projectRoot,
            source: "local-agent-builtin-mcp",
            risk: risk,
            purpose: purpose,
            requestedPermissionsDescription: purpose,
            approvalScopeKey: "agent-project-terminal:\(resolvedProject.workspace.id)",
            workspaceID: resolvedProject.workspace.id,
            projectID: runContext.projectID
        )
        guard case .approve = decision else {
            throw NativePluginRuntimeError.invalidRequest("用户未批准 Agent 执行终端命令")
        }
        try Task.checkCancellation()
        return try await mcpTerminalStore.execute(
            command: command,
            cwd: cwd,
            projectRoot: projectRoot,
            background: arguments["background"]?.jsonBool ?? false,
            timeoutMilliseconds: arguments["timeout_ms"]?.jsonNumber.map { Int($0) }
                ?? arguments["timeout"]?.jsonNumber.map { Int($0 * 1_000) },
            ownerRunID: runContext.runID
        )
    }

    private func appendAgentBuiltinAudit(
        name: String,
        arguments: [String: NativeJSONValue],
        result: NativeJSONValue,
        runContext: LocalAgentChatRunContext
    ) async throws {
        guard runContext.lane == .executor, let agentGroupChatService else { return }
        let store = try await agentGroupChatService.store()
        guard let todo = try await store.todoForDelivery(
            ownerUserID: runContext.ownerUserID,
            deliveryID: runContext.deliveryID
        ), todo.agentID == runContext.agentID else { return }

        let audit: (stage: String, detail: String)?
        let object = result.jsonObject ?? [:]
        let resultObject = object["result"]?.jsonObject ?? [:]
        switch name {
        case "read_file_raw", "read_file_range", "read_file":
            let path = object["path"]?.jsonString ?? arguments["path"]?.jsonString ?? "(unknown)"
            let hash = object["sha256"]?.jsonString.map { "，sha256=\($0)" } ?? ""
            audit = ("builtin.file_read", "已通过 \(name) 读取项目文件：\(path)\(hash)")
        case "list_dir":
            let path = arguments["path"]?.jsonString ?? "."
            audit = ("builtin.directory_list", "已通过 list_dir 列出项目目录：\(path)")
        case "search_text", "search_files":
            let path = arguments["path"]?.jsonString ?? "."
            audit = ("builtin.project_search", "已通过 \(name) 搜索项目范围：\(path)")
        case "open_edit_session":
            let sessionID = resultObject["session_id"]?.jsonString ?? "(unknown)"
            audit = ("builtin.edit_opened", "已打开事务编辑会话：\(sessionID)")
        case "stage_edit_batch":
            let paths = resultObject["batch_changed_paths"]?.jsonArray?
                .compactMap(\.jsonString) ?? []
            audit = (
                "builtin.edit_staged",
                "已暂存项目文件修改：\(paths.isEmpty ? "无实际变化" : paths.joined(separator: ", "))"
            )
        case "commit_edit_session":
            let paths = resultObject["committed_paths"]?.jsonArray?
                .compactMap(\.jsonString) ?? []
            audit = (
                "builtin.edit_committed",
                "已提交事务编辑：\(paths.isEmpty ? "无实际变化" : paths.joined(separator: ", "))"
            )
        case "abort_edit_session":
            audit = ("builtin.edit_aborted", "已放弃当前事务编辑会话。")
        default:
            audit = nil
        }
        guard let audit else { return }
        _ = try await store.appendAgentTodoProgress(
            ownerUserID: runContext.ownerUserID,
            agentID: runContext.agentID,
            todoID: todo.id,
            kind: .progress,
            runID: runContext.runID,
            stage: audit.stage,
            detail: Self.agentBuiltinAuditDetailPreview(audit.detail),
            assetUpdateSuggestions: [],
            nowUnixMs: Int64(Date().timeIntervalSince1970 * 1_000)
        )
    }

    static func agentBuiltinAuditDetailPreview(_ detail: String) -> String {
        let maximumCharacters = 16_000
        guard detail.count > maximumCharacters else { return detail }
        let marker = "\n[…进度详情为预览；完整工具结果请通过对应分页读取工具或交付文件查看。]"
        return String(detail.prefix(maximumCharacters - marker.count)) + marker
    }

    func cancelAgentBuiltinTools(runID: String) async {
        _ = await mcpTerminalStore.cancel(ownerRunID: runID)
    }

    func discardAgentBuiltinEdits(runID: String) async {
        _ = await mcpCodeWriteStore.discard(runID: runID)
    }
}

private final class NativeAgentBuiltinRunLease: @unchecked Sendable {
    private let service: NativeLocalConnectorService
    private let runID: String

    init(service: NativeLocalConnectorService, runID: String) {
        self.service = service
        self.runID = runID
    }

    deinit {
        let service = service
        let runID = runID
        // A provider lease ends after every scheduler attempt, including a resumable model
        // timeout. Stop live terminal processes, but keep the run-scoped transactional edit
        // session so the same run can resume, inspect, commit, or explicitly abort it.
        Task { await service.cancelAgentBuiltinTools(runID: runID) }
    }
}

struct NativeAgentPluginToolProvider: AgentToolProvider, Sendable {
    private let service: NativeLocalConnectorService
    private let runtimeStore: NativePluginRuntimeStore
    private let identity: NativePluginRuntimeStore.Identity
    private let displayName: String
    private let isSkillsOnly: Bool
    private let ownerUserID: String
    private let projectRootURL: URL
    private let workspaceID: String
    private let permissionSnapshot: Set<String>
    private let executionPresentation: NativeAgentPluginExecutionPresentation
    private let lease: NativeAgentPluginSessionLease
    let pluginSkillSnapshot: PluginSkillSnapshot
    let pluginSkillSession: PluginToolSkillSession

    init(
        service: NativeLocalConnectorService,
        runtimeStore: NativePluginRuntimeStore,
        identity: NativePluginRuntimeStore.Identity,
        tools: [NativeJSONValue],
        displayName: String,
        ownerUserID: String,
        projectRootURL: URL,
        workspaceID: String,
        permissionSnapshot: Set<String>,
        executionPresentation: NativeAgentPluginExecutionPresentation = .agentGroupChat,
        pluginSkillSnapshot: PluginSkillSnapshot,
        pluginSkillSession: PluginToolSkillSession
    ) throws {
        self.service = service
        self.runtimeStore = runtimeStore
        self.identity = identity
        self.ownerUserID = ownerUserID
        self.projectRootURL = projectRootURL
        self.workspaceID = workspaceID
        self.permissionSnapshot = permissionSnapshot
        self.executionPresentation = executionPresentation
        self.displayName = displayName
        self.isSkillsOnly = tools.isEmpty
        self.pluginSkillSnapshot = pluginSkillSnapshot
        self.pluginSkillSession = pluginSkillSession
        self.lease = .init(runtimeStore: runtimeStore, adapterSessionID: identity.adapterSessionID)

        for tool in tools {
            _ = try metadata(for: tool)
        }
    }

    func definitions() async throws -> [AgentToolDefinition] {
        _ = lease
        if isSkillsOnly { return [] }
        guard let catalog = try await runtimeStore.toolCatalog(
            adapterSessionID: identity.adapterSessionID
        ) else {
            throw NativePluginRuntimeError.sessionNotFound
        }
        return try catalog.tools.map { try metadata(for: $0).definition }
    }

    func catalogRevision() async throws -> UInt64 {
        if isSkillsOnly { return 0 }
        return try await runtimeStore.toolCatalog(
            adapterSessionID: identity.adapterSessionID
        )?.revision ?? 0
    }

    func execute(_ call: AgentToolCall) async throws -> AgentToolOutcome {
        do {
            try Task.checkCancellation()
            guard let definition = await runtimeStore.toolDefinition(
                name: call.name,
                adapterSessionID: identity.adapterSessionID
            ),
                  let data = call.arguments.data(using: .utf8) else {
                return .failure("Plugin 工具不可用：\(call.name)")
            }
            var arguments = try JSONDecoder().decode(NativeJSONValue.self, from: data)
            guard arguments.jsonObject != nil else {
                return .failure("Plugin 工具参数必须是 JSON 对象。")
            }
            if let gate = try metadata(for: definition).skillGate {
                let missing = try await pluginSkillSession.missingSkills(
                    for: gate,
                    arguments: data
                )
                guard missing.isEmpty else {
                    return .failure(
                        "调用此 Plugin 工具前必须先激活 Skill："
                            + missing.joined(separator: ", ")
                    )
                }
            }
            let policy = NativeLocalConnectorService.toolPolicy(
                definition,
                componentKey: identity.componentKey,
                toolName: call.name
            )
            if call.name == "browser_session_open" {
                let paired = (try? await service.isBrowserExtensionPaired(
                    pluginID: identity.pluginID
                )) == true
                arguments = NativeLocalConnectorService.browserSessionArguments(
                    arguments: arguments,
                    contextBody: [:],
                    browserExtensionPaired: paired
                )
            }
            let requiredPermissions = policy.requiredPermissions(for: arguments)
            guard requiredPermissions.isSubset(of: permissionSnapshot) else {
                return .failure("Plugin 工具请求了尚未授权的本机权限。")
            }
            guard await service.approveAgentPluginTool(
                callID: call.id,
                componentKey: identity.componentKey,
                toolName: call.name,
                arguments: arguments,
                policy: policy,
                projectRootURL: projectRootURL,
                workspaceID: workspaceID,
                projectID: identity.projectID,
                executionPresentation: executionPresentation
            ) else {
                return .failure("用户未批准这次 Plugin 操作。")
            }
            try Task.checkCancellation()
            let timeout: Duration = .milliseconds(policy.timeoutMilliseconds)
            let rawResult: NativeJSONValue
            if identity.pluginID.caseInsensitiveCompare(NativeDesignScoutIdentity.pluginID) == .orderedSame,
               identity.componentKey == NativeDesignScoutIdentity.componentKey,
               let project = identity.projectID {
                rawResult = try await callDesignScout(
                    call, arguments: arguments, project: project, timeout: timeout
                )
            } else {
                rawResult = try await runtimeStore.call(
                    adapterSessionID: identity.adapterSessionID,
                    invocationID: call.id,
                    toolName: call.name,
                    arguments: arguments,
                    timeout: timeout
                )
            }
            try Task.checkCancellation()
            let deviceID = try await service.localProjectDeviceID(ownerUserID: ownerUserID)
            guard let deviceID else { return .failure("Plugin 本机设备身份无效。") }
            let registered = try await runtimeStore.registerArtifacts(
                adapterSessionID: identity.adapterSessionID,
                result: rawResult,
                ownerUserID: ownerUserID,
                deviceID: deviceID,
                workspaceID: workspaceID,
                toolName: call.name
            )
            let imageNormalized = try await NativePluginModelImageNormalizer.normalizeForModel(
                registered,
                ownerUserID: ownerUserID
            )
            let normalized = NativePluginModelResultCanonicalizer.canonicalize(imageNormalized)
            let isError = normalized.jsonObject?["isError"]?.jsonBool == true
            return .init(
                normalized.canonicalJSONString,
                madeProgress: !isError,
                isError: isError
            )
        } catch is CancellationError {
            throw CancellationError()
        } catch NativePluginRuntimeError.cancelled {
            throw CancellationError()
        } catch let error as DesignScoutHostRequest.Failure {
            return .failure(error.localizedDescription)
        } catch let error as NativePluginRuntimeError {
            return .failure(NativeAgentPluginFailurePresenter.message(
                for: error,
                projectRootURLs: [projectRootURL]
            ))
        } catch {
            return .failure("Plugin 工具运行失败，请检查参数后重试。")
        }
    }

    private func callDesignScout(
        _ call: AgentToolCall,
        arguments: NativeJSONValue,
        project: String,
        timeout: Duration
    ) async throws -> NativeJSONValue {
        let key = NativeDesignScoutBindings.Key(owner: ownerUserID, project: project, run: identity.runID)
        let bindings = NativeDesignScoutBindings.shared
        guard await bindings.begin(key) else {
            throw NativePluginRuntimeError.invalidRequest("当前任务有一个设计操作正在执行，请完成后再调用。")
        }
        do {
            let result = try await performDesignScoutCall(call, arguments: arguments, key: key, timeout: timeout)
            await bindings.end(key)
            return result
        } catch {
            await bindings.end(key)
            throw error
        }
    }

    private func performDesignScoutCall(
        _ call: AgentToolCall,
        arguments: NativeJSONValue,
        key: NativeDesignScoutBindings.Key,
        timeout: Duration
    ) async throws -> NativeJSONValue {
        let bindings = NativeDesignScoutBindings.shared
        let previous = await bindings.selection(for: key)
        var context: [String: NativeJSONValue] = ["protocol": .number(1)]
        if let previous { context["selection"] = previous.scoutJSON }
        if call.name == "design_scout_save_site_files" {
            let names = Set((arguments.jsonObject?["changes"]?.jsonArray ?? []).compactMap {
                $0.jsonObject?["attachment"]?.jsonString?.trimmingCharacters(in: .whitespacesAndNewlines)
            })
            if !names.isEmpty {
                guard let assets = await bindings.assetMount(for: key) else {
                    throw NativePluginRuntimeError.invalidRequest("请在使用 Web Design Scout 的当前消息中添加附件，或从设计库导入。")
                }
                let values = try await assets.read(names: names)
                guard call.arguments.utf8.count + NativeJSONValue.array(values).canonicalJSONString.utf8.count < 7_500_000 else {
                    throw NativePluginRuntimeError.invalidRequest("这批站点文件超出传输上限，请分批保存。")
                }
                context["assets"] = .array(values)
            }
        }
        let result = try await runtimeStore.call(
            adapterSessionID: identity.adapterSessionID,
            invocationID: call.id,
            toolName: call.name,
            arguments: arguments,
            timeout: timeout,
            hostMetadata: [NativeDesignScoutIdentity.metadataKey: .object(context)]
        )
        guard case var .object(output) = result else { return result }
        // The side channel remains inside the Host on success and failure.
        let instruction = output.removeValue(forKey: "_meta")?.jsonObject?[NativeDesignScoutIdentity.metadataKey]?.jsonObject
        guard output["isError"]?.jsonBool != true, let instruction else { return .object(output) }
        try Task.checkCancellation()
        let selection = instruction["selection"].flatMap(PluginDesignSelection.init(scoutJSON:))
        if let reported = instruction["selection"] {
            guard reported == .null || selection != nil else {
                throw NativePluginRuntimeError.invalidMCPResponse("插件返回的设计选择无效。")
            }
            if selection != previous { await bindings.setPreview(nil, for: key) }
            await bindings.set(selection, for: key)
        }
        if call.name == "design_scout_open_design_preview",
           let directive = instruction["render"]?.jsonObject,
           let selection, let viewport = directive["viewport"]?.jsonString {
            await bindings.setPreview(nil, for: key)
            let preview = try await NativeDesignScoutPreview.open(
                service: service,
                owner: key.owner,
                project: key.project,
                projectRoot: projectRootURL,
                selection: selection,
                viewport: viewport,
                installationSHA256: identity.artifactSHA256
            )
            do {
                let captured = try await preview.capture(firstRender: true)
                await bindings.setPreview(preview, for: key)
                return captured
            } catch {
                await preview.close()
                throw error
            }
        }
        if call.name == "design_scout_inspect_design_preview",
           let inspect = instruction["inspect"]?.jsonObject {
            guard let preview = await bindings.preview(for: key) else {
                throw NativePluginRuntimeError.invalidRequest("请先打开当前设计的预览。")
            }
            return try await preview.capture(click: inspect["click"]?.jsonString, scroll: inspect["scroll"]?.jsonNumber)
        }
        return .object(output)
    }

    private static func effect(for tool: NativeJSONValue) -> AgentToolDefinition.Effect {
        let object = tool.jsonObject ?? [:]
        let meta = object["_meta"]?.jsonObject ?? [:]
        switch meta["chatos/effect"]?.jsonString {
        case "read_only", "readOnly": return .readOnly
        case "billable": return .billable
        case "write": return .write
        default:
            if meta["chatos/billable"]?.jsonBool == true { return .billable }
            if object["annotations"]?.jsonObject?["readOnlyHint"]?.jsonBool == true {
                return .readOnly
            }
            return .write
        }
    }

    private func metadata(
        for tool: NativeJSONValue
    ) throws -> (definition: AgentToolDefinition, skillGate: PluginToolSkillGate?) {
        guard let object = tool.jsonObject,
              let name = object["name"]?.jsonString,
              let schemaValue = object["inputSchema"] else {
            throw NativePluginRuntimeError.invalidMCPResponse("Plugin MCP 工具定义无效")
        }
        let schema = try JSONEncoder().encode(schemaValue)
        guard schema.count <= 512 * 1_024 else {
            throw NativePluginRuntimeError.invalidMCPResponse("Plugin MCP 工具 Schema 过大")
        }
        let description = object["description"]?.jsonString?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let gateData: Data?
        let gate: PluginToolSkillGate?
        if let rawGate = object["_meta"]?.jsonObject?["chatos/skillGate"] {
            let data = try JSONEncoder().encode(rawGate)
            let decoded = try PluginToolSkillGate.decode(data)
            let unknown = Set(decoded.catalogSkillNames)
                .subtracting(pluginSkillSnapshot.skillNames)
            guard unknown.isEmpty else {
                throw NativePluginRuntimeError.invalidMCPResponse(
                    "Plugin MCP 工具引用了不在固定快照中的 Skill："
                        + unknown.sorted().joined(separator: ", ")
                )
            }
            gateData = data
            gate = decoded
        } else if pluginSkillSnapshot.skillNames.count == 1,
                  let skillName = pluginSkillSnapshot.skillNames.first {
            let data = try JSONEncoder().encode(NativeJSONValue.object([
                "allOf": .array([.string(skillName)]),
            ]))
            gateData = data
            gate = try PluginToolSkillGate.decode(data)
        } else {
            gateData = nil
            gate = nil
        }
        return (
            .init(
                name: name,
                description: "[\(displayName)] " + (description?.isEmpty == false
                    ? description!
                    : "本地已安装 Plugin 提供的工具"),
                schema: schema,
                effect: Self.effect(for: tool),
                pluginSkillGate: gateData
            ),
            gate
        )
    }
}

private final class NativeAgentPluginSessionLease: @unchecked Sendable {
    private let runtimeStore: NativePluginRuntimeStore
    private let adapterSessionID: String

    init(runtimeStore: NativePluginRuntimeStore, adapterSessionID: String) {
        self.runtimeStore = runtimeStore
        self.adapterSessionID = adapterSessionID
    }

    deinit {
        let runtimeStore = runtimeStore
        let adapterSessionID = adapterSessionID
        Task {
            _ = await runtimeStore.cancel(
                adapterSessionID: adapterSessionID,
                invocationID: nil
            )
        }
    }
}

enum NativeAgentPluginFailurePresenter {
    static func message(
        for error: NativePluginRuntimeError,
        projectRootURLs: [URL]
    ) -> String {
        switch error {
        case let .mcpError(message):
            return "Plugin 工具拒绝了这次调用：\(sanitize(message, projectRootURLs: projectRootURLs))"
        case .invalidRequest:
            return "Plugin 工具参数或当前状态无效，请重新查看工具定义后重试。"
        case .invalidManifest:
            return "Plugin 安装或声明已失效，请重新安装后重试。"
        case let .permissionDenied(message):
            return "Plugin 权限检查未通过：\(sanitize(message, projectRootURLs: projectRootURLs))"
        case let .invalidMCPResponse(message):
            return "Plugin 返回了无效响应：\(sanitize(message, projectRootURLs: projectRootURLs))"
        case .sessionNotFound, .processUnavailable:
            return "Plugin 本机会话已结束，请重新查看该能力后重试。"
        case let .processExited(code, detail):
            guard let detail else {
                return "Plugin 本机进程已退出（\(code)），请重试。"
            }
            return "Plugin 本机进程已退出（\(code)）：\(sanitize(detail, projectRootURLs: projectRootURLs))"
        case .timeout:
            return "Plugin 工具调用超时，请缩小本次操作范围后重试。"
        case .cancelled:
            return "Plugin 工具调用已取消。"
        }
    }

    private static func sanitize(_ message: String, projectRootURLs: [URL]) -> String {
        var value = String(message.prefix(2_000))
        for path in projectRootURLs.map(\.path) + [NSHomeDirectory()]
        where !path.isEmpty {
            value = value.replacingOccurrences(of: path, with: "[local-path]")
        }
        let patterns = [
            #"(?i)(password|passwd|access[_-]?token|api[_-]?key|authorization)\s*[:=]\s*[^\s,;]+"#,
            #"(?<![A-Za-z0-9_])(?:file://)?/[A-Za-z0-9_./~%+@-]+"#,
            #"(?i)(?<![A-Za-z0-9_])[A-Z]:\\[^\s\"'<>]+"#,
        ]
        for pattern in patterns {
            guard let expression = try? NSRegularExpression(pattern: pattern) else { continue }
            let range = NSRange(value.startIndex..., in: value)
            value = expression.stringByReplacingMatches(
                in: value,
                range: range,
                withTemplate: pattern.contains("password") ? "$1=[redacted]" : "[local-path]"
            )
        }
        let compact = value
            .split(whereSeparator: \.isNewline)
            .prefix(8)
            .joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return compact.isEmpty ? "Plugin MCP 调用失败" : compact
    }
}
