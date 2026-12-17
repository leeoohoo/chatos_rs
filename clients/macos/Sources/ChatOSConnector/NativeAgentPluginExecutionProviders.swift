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
