import ChatOSAgentRuntime
import ChatOSCore
import Foundation

public struct LocalAgentDirectProjectTools: AgentToolProvider, Sendable {
    static let readToolNames: Set<String> = ["list_dir", "search_text", "read_file_range"]
    public static let startTaskName = "agent_project_start_task"
    let context: LocalAgentChatRunContext
    let projectsService: NativeLocalProjectsService
    let connector: NativeLocalConnectorService
    let productSkills: ProductToolSkillSession
    let canUseLocalTerminal: Bool
    let startTask: (@Sendable (LocalAgentChatRunContext, ProjectAgentMessageProject?, AgentToolCall) async throws -> AgentToolOutcome)?

    public init(
        context: LocalAgentChatRunContext,
        projectsService: NativeLocalProjectsService,
        connector: NativeLocalConnectorService,
        productSkills: ProductToolSkillSession,
        canUseLocalTerminal: Bool = false,
        startTask: (@Sendable (LocalAgentChatRunContext, ProjectAgentMessageProject?, AgentToolCall) async throws -> AgentToolOutcome)? = nil
    ) {
        self.context = context
        self.projectsService = projectsService
        self.connector = connector
        self.productSkills = productSkills
        self.canUseLocalTerminal = canUseLocalTerminal
        self.startTask = startTask
    }

    static let taskCapabilities = [
        "project_read": "CodeMaintainerRead",
        "project_write": "CodeMaintainerWrite",
        "terminal": "TerminalController",
    ]

    public func definitions() async throws -> [AgentToolDefinition] {
        guard let selection = context.selectedProjects else { return [] }
        var tools = selection.isEmpty ? [] : try await projectReadDefinitions()
        guard startTask != nil else { return tools }
        let binding = ProductToolSkillBindingID.directProjectTask
        try await productSkills.register(providerID: ProductToolProviderID.localAgentChat, skillBindingID: binding)
        let options = Self.capabilities(hasProject: !selection.isEmpty).keys.sorted()
        var properties: [String: Any] = [
            "title": ["type": "string", "minLength": 1, "maxLength": 160],
            "objective": ["type": "string", "minLength": 1, "maxLength": 8000],
            "capabilities": ["type": "array", "minItems": 1, "maxItems": options.count,
                             "uniqueItems": true, "items": ["type": "string", "enum": options]]
        ]
        if !selection.isEmpty {
            properties["project_slot"] = ["type": "integer", "minimum": 1, "maximum": 32]
        }
        let schema = try JSONSerialization.data(withJSONObject: [
            "type": "object", "properties": properties, "required": ["title", "objective", "capabilities"],
            "additionalProperties": false
        ], options: .sortedKeys)
        var task = AgentToolDefinition(
            name: Self.startTaskName,
            description: selection.isEmpty
                ? "按本轮私聊委托发起后台任务，使用本机终端执行命令和文件操作。说明目标、授权范围和完整路径。无需关联项目。"
                : "按本轮私聊委托发起后台任务。多选项目时按项目编号选择唯一目标。仅要求解释或查看时先用只读工具。",
            schema: schema, effect: .write,
            providerID: ProductToolProviderID.localAgentChat, skillBindingID: binding
        )
        task.discoveryKeywords = ["任务", "执行", "终端", "命令", "文件", "task", "terminal", "command", "files"]
        if selection.isEmpty && !canUseLocalTerminal {
            task.unavailableReason = "permission_required"
            task.unavailableAction = "编辑 Agent → 允许私聊使用本机终端 / Allow local terminal commands in private chat"
        }
        tools.append(task)
        return tools
    }

    static func capabilities(hasProject: Bool) -> [String: String] {
        hasProject ? taskCapabilities : taskCapabilities.filter { $0.key == "terminal" }
    }

    private func projectReadDefinitions() async throws -> [AgentToolDefinition] {
        try await productSkills.register(providerID: ProductToolProviderID.projectRead,
                                         skillBindingID: ProductToolSkillBindingID.projectRead)
        return try NativeMCPCodeReadTools.toolDefinitions.compactMap { definition -> AgentToolDefinition? in
            guard case let .object(tool) = definition,
                  case let .string(name)? = tool["name"], Self.readToolNames.contains(name),
                  case let .string(description)? = tool["description"],
                  case var .object(schema)? = tool["inputSchema"],
                  case var .object(properties)? = schema["properties"] else { return nil }
            properties["project_slot"] = .object([
                "type": .string("integer"), "minimum": .number(1),
                "maximum": .number(Double(context.selectedProjects?.count ?? 1))
            ])
            schema["properties"] = .object(properties)
            return .init(
                name: name, description: description + " project_slot 使用本轮项目编号。省略时，搜索和列表遍历所选项目；读取文件需要唯一项目。",
                schema: try JSONEncoder().encode(NativeJSONValue.object(schema)),
                providerID: ProductToolProviderID.projectRead, skillBindingID: ProductToolSkillBindingID.projectRead
            )
        }
    }

    public func execute(_ call: AgentToolCall) async throws -> AgentToolOutcome {
        let args = try LocalAgentChatToolProvider.arguments(call)
        guard let selection = context.selectedProjects else { return .failure("当前消息不支持私聊任务。") }
        let slot = try LocalAgentChatToolProvider.optionalInteger(args, key: "project_slot")
        let resolved: [(offset: Int, element: ProjectAgentMessageProject)]
        if let slot {
            guard slot > 0, slot <= Int64(selection.count) else {
                return .failure("项目编号不在本轮选择范围内。")
            }
            let index = Int(slot - 1)
            resolved = [(index, selection[index])]
        } else {
            resolved = Array(selection.enumerated())
        }
        if call.name == Self.startTaskName, let startTask {
            guard resolved.count <= 1 else {
                return .failure("多项目消息必须明确后台任务的目标项目编号。")
            }
            if selection.isEmpty {
                guard canUseLocalTerminal, await connector.state.user?.id == context.ownerUserID else {
                    return .failure("当前私聊没有本机终端授权。")
                }
            }
            return try await startTask(context, resolved.first?.element, call)
        }
        guard !selection.isEmpty, Self.readToolNames.contains(call.name) else { return .failure("项目工具不可用。") }
        if call.name == "read_file_range", resolved.count != 1 {
            return .failure("多项目消息读取文件时请指定一个项目编号。")
        }
        var arguments = try JSONDecoder().decode([String: NativeJSONValue].self, from: Data(call.arguments.utf8))
        arguments.removeValue(forKey: "project_slot")
        var results: [NativeJSONValue] = []
        for (offset, project) in resolved {
            var result: [String: NativeJSONValue] = [
                "project_slot": .number(Double(offset + 1)), "project_name": .string(project.name)
            ]
            do {
                let projectContext = try await projectsService.pluginContext(ownerUserID: context.ownerUserID, projectID: project.id)
                guard let rootPath = projectContext.projectRoot else { throw NativeConnectorError.workspaceUnavailable }
                let root = try await connector.conversationFileRoot(
                    ownerUserID: context.ownerUserID, conversationID: context.roomID, projectRootPath: rootPath
                )
                result["result"] = try await NativeCodeReadWorkerBridge.execute(
                    name: call.name, arguments: arguments, projectRoot: root, requestCWD: nil, defaultToolRoot: nil
                )
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                result["error"] = .string("项目或所请求的路径当前无法读取。")
            }
            results.append(.object(result))
        }
        return .init(String(decoding: try JSONEncoder().encode(results), as: UTF8.self))
    }
}
