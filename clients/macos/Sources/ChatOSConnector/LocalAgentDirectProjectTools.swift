import ChatOSAgentRuntime
import ChatOSCore
import Foundation

public struct LocalAgentDirectProjectTools: AgentToolProvider, Sendable {
    static let readToolNames: Set<String> = ["list_dir", "search_text", "read_file_range"]
    public static let startTaskName = "agent_project_start_task"
    static let getTaskName = "agent_project_get_task"
    static let retryTaskName = "agent_project_retry_task"
    let context: LocalAgentChatRunContext
    let projectsService: NativeLocalProjectsService
    let connector: NativeLocalConnectorService
    let productSkills: ProductToolSkillSession
    let groupStore: PostgresAgentGroupChatStore?
    let taskService: NativeLocalAgentDirectProjectTasks?
    var documentReferences: LocalAgentRunReferenceVault?

    public init(
        context: LocalAgentChatRunContext,
        projectsService: NativeLocalProjectsService,
        connector: NativeLocalConnectorService,
        productSkills: ProductToolSkillSession,
        taskService: NativeLocalAgentDirectProjectTasks? = nil,
        groupStore: PostgresAgentGroupChatStore? = nil
    ) {
        self.context = context
        self.projectsService = projectsService
        self.connector = connector
        self.productSkills = productSkills
        self.groupStore = groupStore
        self.taskService = context.isGroupChat ? nil : taskService
    }

    static let taskCapabilities = [
        "project_read": "CodeMaintainerRead",
        "project_write": "CodeMaintainerWrite",
        "terminal": "TerminalController",
    ]

    public func definitions() async throws -> [AgentToolDefinition] {
        guard let selection = context.selectedProjects else { return [] }
        var tools = selection.isEmpty ? [] : try await projectReadDefinitions()
        guard taskService != nil else { return tools }
        let binding = ProductToolSkillBindingID.directProjectTask
        try await productSkills.register(providerID: ProductToolProviderID.localAgentChat, skillBindingID: binding)
        let options = Self.capabilities(hasProject: !selection.isEmpty).keys.sorted()
        var properties: [String: Any] = [
            "remote_target": ["type": "string", "minLength": 1, "maxLength": 256,
                              "description": "远程操作时填用户指定的已保存连接名或主机地址。明确接续同一操作时，可沿用本私聊、同一项目范围内用户最近点名的唯一目标。用户改选时以新目标为准。本地任务省略。"],
            "title": ["type": "string", "minLength": 1, "maxLength": 160],
            "objective": ["type": "string", "minLength": 1, "maxLength": 8000,
                          "description": "用户要的成果、明确限制、已有证据和未完成部分。仅当用户或项目明确要求时指定实现方式。"],
            "suggested_method": ["type": "string", "maxLength": 2000,
                                 "description": "可选的实现建议和尝试记录。执行者可根据实际可用工具更换方法。"],
            "capabilities": ["type": "array", "description": "终端和已选项目的读取能力自动可用。需要修改项目时明确选择 project_write。",
                             "items": ["type": "string", "enum": options]]
        ]
        if !selection.isEmpty {
            properties["project_slot"] = ["type": "integer", "minimum": 1, "maximum": 32]
        }
        let schema = try JSONSerialization.data(withJSONObject: [
            "type": "object", "properties": properties, "required": ["title", "objective"],
            "additionalProperties": false
        ], options: .sortedKeys)
        var task = AgentToolDefinition(
            name: Self.startTaskName,
            description: "每次调用都会新建独立任务。按用户要的成果委托，确认交付方式和范围。后台独立执行并自动回报，剩余工作依赖结果时用 agent_cycle_complete 结束本轮。已有任务的进度和结果用 \(Self.getTaskName) 查看。" + (selection.isEmpty
                ? "执行命令和文件操作时使用 terminal，说明目标、操作范围和完整路径。无需关联项目。"
                : "多选项目时按项目编号选择唯一目标。读取项目文件用 project_read，执行命令用 terminal。用户委托修改文件、部署或启停容器时同时选 project_write。"),
            schema: schema, effect: .write,
            providerID: ProductToolProviderID.localAgentChat, skillBindingID: binding
        )
        task.discoveryKeywords = ["任务", "执行", "终端", "命令", "文件", "远程", "服务器", "SSH", "remote", "server", "task", "terminal", "command", "files"]
        tools.append(task)
        var get = AgentToolDefinition(
            name: Self.getTaskName,
            description: "只读查询当前私聊范围内的任务进度和结果。用回执中的 task_ref 查看实时状态、版本和阻塞原因。省略时按委托顺序从新到旧列出任务，包括尚未发进度的任务。继续翻页只传上页 next_before_task_ref 作为 before_task_ref。",
            schema: Data(#"{"type":"object","properties":{"task_ref":{"type":"string","minLength":1,"maxLength":128},"before_task_ref":{"type":"string","minLength":1,"maxLength":128}},"additionalProperties":false}"#.utf8),
            providerID: ProductToolProviderID.localAgentChat, skillBindingID: binding
        )
        get.discoveryKeywords = ["任务", "进度", "状态", "结果", "task", "status", "progress"]
        tools.append(get)
        var retry = AgentToolDefinition(
            name: Self.retryTaskName,
            description: "收到原任务结果或用户要求继续、补充信息时，可在原授权范围内重试受阻或失败的原任务。使用查询返回的任务编号和版本，说明新方法或补充信息。先核对副作用。",
            schema: Data(#"{"type":"object","properties":{"task_ref":{"type":"string","minLength":1,"maxLength":128},"version":{"type":"integer","minimum":1},"instruction":{"type":"string","minLength":1,"maxLength":4000}},"required":["task_ref","version","instruction"],"additionalProperties":false}"#.utf8),
            effect: .write, providerID: ProductToolProviderID.localAgentChat, skillBindingID: binding
        )
        retry.discoveryKeywords = ["任务", "重试", "继续", "恢复", "task", "retry", "resume"]
        tools.append(retry)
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
            let attachment = name == "read_file_range" && documentReferences != nil
                ? "读取 Markdown 会附带整份原文件的 project_file_ref，可交给 chat_document_create 做成附件。" : ""
            return .init(
                name: name, description: description + attachment + " project_slot 使用本轮项目编号。省略时，搜索和列表遍历所选项目；读取文件需要唯一项目。",
                schema: try JSONEncoder().encode(NativeJSONValue.object(schema)),
                providerID: ProductToolProviderID.projectRead, skillBindingID: ProductToolSkillBindingID.projectRead
            )
        }
    }

    func readProject(
        _ project: ProjectAgentMessageProject, operation: String, arguments: [String: NativeJSONValue]
    ) async throws -> NativeJSONValue {
        guard context.selectedProjects?.contains(project) == true else { throw AgentGroupChatError.permissionDenied }
        let projectContext = try await projectsService.pluginContext(ownerUserID: context.ownerUserID, projectID: project.id)
        guard let rootPath = projectContext.projectRoot else { throw NativeConnectorError.workspaceUnavailable }
        let root = try await connector.conversationFileRoot(
            ownerUserID: context.ownerUserID, conversationID: context.roomID, projectRootPath: rootPath
        )
        return try await NativeCodeReadWorkerBridge.execute(
            name: operation, arguments: arguments, projectRoot: root, requestCWD: nil, defaultToolRoot: nil
        )
    }

    public func execute(_ call: AgentToolCall) async throws -> AgentToolOutcome {
        if context.isGroupChat {
            let owner = context.ownerUserID
            guard let groupStore, await connector.state.user?.id == owner,
                  try await groupStore.canReadAgentHistory(context: context, roomID: context.roomID),
                  let delivery = try await groupStore.delivery(ownerUserID: owner, deliveryID: context.deliveryID),
                  delivery.status == .running, delivery.targetAgentID == context.agentID, delivery.roomID == context.roomID,
                  delivery.messageID == context.triggerMessageID,
                  try await groupStore.message(ownerUserID: owner, roomID: context.roomID,
                                               messageID: delivery.messageID)?.selectedProjects == context.selectedProjects
            else { throw AgentGroupChatError.permissionDenied }
        }
        let args = try LocalAgentChatToolProvider.arguments(call)
        guard let selection = context.selectedProjects else { return .failure("当前消息不支持私聊任务。") }
        if [Self.getTaskName, Self.retryTaskName].contains(call.name), let taskService {
            guard await connector.state.user?.id == context.ownerUserID else {
                return .failure("当前账户与私聊消息不匹配。")
            }
            return try await taskService.manage(context: context, call: call)
        }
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
        if call.name == Self.startTaskName, let taskService {
            guard resolved.count <= 1 else {
                return .failure("多项目消息必须明确后台任务的目标项目编号。")
            }
            guard await connector.state.user?.id == context.ownerUserID else {
                return .failure("当前账户与私聊消息不匹配。")
            }
            return try await taskService.start(context: context, project: resolved.first?.element, call: call)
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
                let output = try await readProject(project, operation: call.name, arguments: arguments)
                result["result"] = output
                if call.name == "read_file_range", let documentReferences,
                   case let .object(fields) = output, case let .string(path)? = fields["path"],
                   ["md", "markdown"].contains((path as NSString).pathExtension.lowercased()),
                   case let .string(hash)? = fields["sha256"] {
                    result["project_file_ref"] = .string(await documentReferences.projectFileReference(
                        .init(projectID: project.id, path: path, sha256: hash)
                    ))
                }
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
