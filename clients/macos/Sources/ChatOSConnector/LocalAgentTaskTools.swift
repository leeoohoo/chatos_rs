import ChatOSAgentRuntime
import ChatOSCore
import Foundation

/// The Agent owns these tools. Its current delivery supplies authority and project
/// selection. Tool arguments can only narrow that selection.
struct LocalAgentTaskTools: AgentToolProvider, Sendable {
    static let startTaskName = "agent_project_start_task"
    static let getTaskName = "agent_project_get_task"
    static let cancelTaskName = "agent_project_cancel_task"
    static let retryTaskName = "agent_project_retry_task"
    let context: LocalAgentChatRunContext
    let connector: NativeLocalConnectorService
    let productSkills: ProductToolSkillSession
    let taskService: NativeLocalAgentDirectProjectTasks

    static let taskCapabilities = [
        "project_read": "CodeMaintainerRead",
        "project_write": "CodeMaintainerWrite",
        "terminal": "TerminalController",
    ]

    func definitions() async throws -> [AgentToolDefinition] {
        guard context.messageTools.contains(.tasks), let selection = context.selectedProjects else { return [] }
        func text(_ key: LocalAgentPromptTemplate) -> String {
            LocalAgentPromptCatalog.render(key, language: productSkills.promptLanguage)
        }
        var tools: [AgentToolDefinition] = []
        let binding = ProductToolSkillBindingID.agentTasks
        try await productSkills.register(providerID: ProductToolProviderID.agentTasks, skillBindingID: binding)
        let options = Self.capabilities(for: context).keys.sorted()
        let target: [String: Any] = [
            "type": "object", "required": ["task_ref", "version"], "additionalProperties": false,
            "properties": ["task_ref": ["type": "string", "minLength": 1, "maxLength": 128],
                           "version": ["type": "integer", "minimum": 1]]
        ]
        var properties: [String: Any] = [
            "replaces": ["type": "array", "items": target, "minItems": 1, "maxItems": 50],
            "keep_task_refs": ["type": "array", "items": ["type": "string", "minLength": 1, "maxLength": 128],
                               "minItems": 1, "uniqueItems": true],
            "remote_target": ["type": "string", "minLength": 1, "maxLength": 256,
                              "description": text(.projectRemoteTarget)],
            "title": ["type": "string", "minLength": 1, "maxLength": 160],
            "objective": ["type": "string", "minLength": 1, "maxLength": 8000,
                          "description": text(.projectObjective)],
            "suggested_method": ["type": "string", "maxLength": 2000,
                                 "description": text(.projectSuggestion)],
            "capabilities": ["type": "array", "description": text(context.messageTools.contains(.terminal)
                                ? .projectCapabilities : .projectReadTask),
                             "items": ["type": "string", "enum": options]]
        ]
        if !context.messageTools.contains(.terminal) { properties.removeValue(forKey: "remote_target") }
        if !selection.isEmpty {
            properties["project_slot"] = ["type": "integer", "minimum": 1, "maximum": 32]
        }
        let schema = try JSONSerialization.data(withJSONObject: [
            "type": "object", "properties": properties, "required": ["title", "objective"],
            "additionalProperties": false
        ], options: .sortedKeys)
        var task = AgentToolDefinition(
            name: Self.startTaskName,
            description: LocalAgentPromptCatalog.render(
                .projectTaskStart, language: productSkills.promptLanguage, values: ["get_task": Self.getTaskName]
            ) + " " + text(!context.messageTools.contains(.terminal) ? .projectReadTask : (selection.isEmpty ? .projectLocalTask : .projectBoundTask)),
            schema: schema, effect: .write,
            providerID: ProductToolProviderID.agentTasks, skillBindingID: binding
        )
        task.discoveryKeywords = ["任务", "执行", "文件", "替换", "task", "files", "replace"]
        if context.messageTools.contains(.terminal) {
            task.discoveryKeywords?.append(contentsOf: ["终端", "命令", "远程", "服务器", "SSH", "remote", "server", "terminal", "command"])
        }
        tools.append(task)
        var get = AgentToolDefinition(
            name: Self.getTaskName,
            description: text(.projectTaskGet),
            schema: Data(#"{"type":"object","properties":{"task_ref":{"type":"string","minLength":1,"maxLength":128},"before_task_ref":{"type":"string","minLength":1,"maxLength":128}},"additionalProperties":false}"#.utf8),
            providerID: ProductToolProviderID.agentTasks, skillBindingID: binding
        )
        get.discoveryKeywords = ["任务", "进度", "状态", "结果", "task", "status", "progress"]
        tools.append(get)
        var cancel = AgentToolDefinition(
            name: Self.cancelTaskName, description: text(.projectTaskCancel),
            schema: try JSONSerialization.data(withJSONObject: target, options: .sortedKeys),
            effect: .write, providerID: ProductToolProviderID.agentTasks, skillBindingID: binding
        )
        cancel.discoveryKeywords = ["取消", "停止", "终止", "撤销", "任务", "排队", "cancel", "stop", "agent_project_stop_task"]
        tools.append(cancel)
        var retry = AgentToolDefinition(
            name: Self.retryTaskName,
            description: text(.projectTaskRetry),
            schema: Data(#"{"type":"object","properties":{"task_ref":{"type":"string","minLength":1,"maxLength":128},"version":{"type":"integer","minimum":1},"instruction":{"type":"string","minLength":1,"maxLength":4000}},"required":["task_ref","version","instruction"],"additionalProperties":false}"#.utf8),
            effect: .write, providerID: ProductToolProviderID.agentTasks, skillBindingID: binding
        )
        retry.discoveryKeywords = ["任务", "重试", "继续", "恢复", "task", "retry", "resume"]
        tools.append(retry)
        return tools
    }

    static func capabilities(for context: LocalAgentChatRunContext) -> [String: String] {
        let grants = context.messageTools
        return taskCapabilities.filter { name, _ in
            switch name {
            case "project_read": grants.contains(.projectRead)
            case "project_write": grants.contains(.projectRead) && grants.contains(.terminal)
            case "terminal": grants.contains(.terminal)
            default: false
            }
        }
    }

    func execute(_ call: AgentToolCall) async throws -> AgentToolOutcome {
        guard context.messageTools.contains(.tasks), let selection = context.selectedProjects,
              await connector.state.user?.id == context.ownerUserID else {
            return .failure("当前消息未授权管理任务。")
        }
        if [Self.getTaskName, Self.retryTaskName, Self.cancelTaskName].contains(call.name) {
            return try await taskService.manage(context: context, call: call)
        }
        guard call.name == Self.startTaskName else { return .failure("任务工具不可用。") }
        let args = try LocalAgentChatToolProvider.arguments(call)
        let project: ProjectAgentMessageProject?
        if let slot = try LocalAgentChatToolProvider.optionalInteger(args, key: "project_slot") {
            guard slot > 0, slot <= Int64(selection.count) else {
                return .failure("项目编号不在本轮选择范围内。")
            }
            project = selection[Int(slot - 1)]
        } else {
            guard selection.count <= 1 else { return .failure("多项目消息必须明确后台任务的目标项目编号。") }
            project = selection.first
        }
        return try await taskService.start(context: context, project: project, call: call)
    }
}
