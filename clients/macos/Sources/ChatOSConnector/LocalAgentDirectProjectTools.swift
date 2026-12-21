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
    let startTask: (@Sendable (LocalAgentChatRunContext, ProjectAgentMessageProject, AgentToolCall) async throws -> AgentToolOutcome)?

    public init(
        context: LocalAgentChatRunContext,
        projectsService: NativeLocalProjectsService,
        connector: NativeLocalConnectorService,
        productSkills: ProductToolSkillSession,
        startTask: (@Sendable (LocalAgentChatRunContext, ProjectAgentMessageProject, AgentToolCall) async throws -> AgentToolOutcome)? = nil
    ) {
        self.context = context
        self.projectsService = projectsService
        self.connector = connector
        self.productSkills = productSkills
        self.startTask = startTask
    }

    static let taskCapabilities = [
        "project_read": "CodeMaintainerRead",
        "project_write": "CodeMaintainerWrite",
        "terminal": "TerminalController",
    ]

    public func definitions() async throws -> [AgentToolDefinition] {
        guard context.selectedProjects?.isEmpty == false else { return [] }
        try await productSkills.register(providerID: ProductToolProviderID.projectRead,
                                         skillBindingID: ProductToolSkillBindingID.projectRead)
        var tools = try NativeMCPCodeReadTools.toolDefinitions.compactMap { definition -> AgentToolDefinition? in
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
        if startTask != nil {
            try await productSkills.register(providerID: ProductToolProviderID.localAgentChat,
                                             skillBindingID: ProductToolSkillBindingID.directProjectTask)
            let options = try JSONEncoder().encode(Self.taskCapabilities.keys.sorted())
            tools.append(.init(
                name: Self.startTaskName,
                description: "按用户本轮委托发起当前私聊所选项目的一个后台任务。多选时按项目编号选择唯一目标；工具自行关联来源消息。仅要求解释或查看时先用只读工具。",
                schema: Data(#"{"type":"object","properties":{"title":{"type":"string","minLength":1,"maxLength":160},"objective":{"type":"string","minLength":1,"maxLength":8000},"project_slot":{"type":"integer","minimum":1,"maximum":32},"capabilities":{"type":"array","minItems":1,"maxItems":\#(Self.taskCapabilities.count),"uniqueItems":true,"items":{"type":"string","enum":\#(String(decoding: options, as: UTF8.self))}}},"required":["title","objective","capabilities"],"additionalProperties":false}"#.utf8),
                effect: .write,
                providerID: ProductToolProviderID.localAgentChat,
                skillBindingID: ProductToolSkillBindingID.directProjectTask
            ))
        }
        return tools
    }

    public func execute(_ call: AgentToolCall) async throws -> AgentToolOutcome {
        let args = try LocalAgentChatToolProvider.arguments(call)
        let selection = context.selectedProjects ?? []
        guard !selection.isEmpty else { return .failure("请先在本轮消息选择项目。") }
        let slot = try LocalAgentChatToolProvider.optionalInteger(args, key: "project_slot")
        let resolved: [(offset: Int, element: ProjectAgentMessageProject)]
        if let slot {
            guard (1...Int64(selection.count)).contains(slot) else {
                return .failure("项目编号不在本轮选择范围内。")
            }
            let index = Int(slot - 1)
            resolved = [(index, selection[index])]
        } else {
            resolved = Array(selection.enumerated())
        }
        if call.name == Self.startTaskName, let startTask {
            guard resolved.count == 1, let target = resolved.first?.element else {
                return .failure("多项目消息必须明确后台任务的目标项目编号。")
            }
            return try await startTask(context, target, call)
        }
        guard Self.readToolNames.contains(call.name) else { return .failure("项目工具不可用。") }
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
