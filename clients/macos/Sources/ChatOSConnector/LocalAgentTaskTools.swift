import ChatOSAgentRuntime
import ChatOSCore
import Foundation

/// The Agent owns these tools. Its current delivery supplies authority and project
/// selection. Tool arguments can only narrow that selection.
struct LocalAgentTaskTools: AgentToolProvider, Sendable {
    static let startTaskName = "agent_project_start_task"
    static let getTaskName = "agent_project_get_task"
    static let cancelTaskName = "agent_project_cancel_task"
    static let guideTaskName = "agent_project_append_task_context"
    static let retryTaskName = "agent_project_retry_task"
    let context: LocalAgentChatRunContext
    let connector: NativeLocalConnectorService
    let productSkills: ProductToolSkillSession
    let taskService: NativeLocalAgentDirectProjectTasks
    // Discovery can precede the first checkpoint. Dispatch rechecks the live grant.
    var computerFileGrant = false

    static let taskCapabilities = [
        "project_read": "CodeMaintainerRead",
        "project_write": "CodeMaintainerWrite",
        "terminal": "TerminalController",
    ]

    private func text(_ key: LocalAgentPromptTemplate) -> String {
        LocalAgentPromptCatalog.render(key, language: productSkills.promptLanguage)
    }

    func definitions() async throws -> [AgentToolDefinition] {
        guard context.messageTools.contains(.tasks), let selection = context.selectedProjects else { return [] }
        var tools: [AgentToolDefinition] = []
        let binding = ProductToolSkillBindingID.agentTasks
        try await productSkills.register(providerID: ProductToolProviderID.agentTasks, skillBindingID: binding)
        let target: [String: Any] = [
            "type": "object", "required": ["task_ref", "version"], "additionalProperties": false,
            "properties": ["task_ref": ["type": "string", "minLength": 1, "maxLength": 128],
                           "version": ["type": "integer", "minimum": 1]]
        ]
        if context.messageTools.contains(.taskExecution) {
            tools.append(try startDefinition(selection, target: target))
        }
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
        guard context.messageTools.contains(.taskExecution) else { return tools }
        var retry = AgentToolDefinition(
            name: Self.retryTaskName,
            description: text(.projectTaskRetry),
            schema: Data(#"{"type":"object","properties":{"task_ref":{"type":"string","minLength":1,"maxLength":128},"version":{"type":"integer","minimum":1},"instruction":{"type":"string","minLength":1,"maxLength":4000}},"required":["task_ref","version","instruction"],"additionalProperties":false}"#.utf8),
            effect: .write, providerID: ProductToolProviderID.agentTasks, skillBindingID: binding
        )
        retry.discoveryKeywords = ["任务", "重试", "继续", "恢复", "task", "retry", "resume"]
        tools.append(retry)
        let guideSchema: [String: Any] = [
            "type": "object", "additionalProperties": false, "required": ["task_ref","version","instruction"],
            "properties": [
                "task_ref": ["type": "string", "minLength": 1, "maxLength": 128],
                "version": ["type": "integer", "minimum": 1],
                "instruction": ["type": "string", "minLength": 1, "maxLength": 4000],
                "also": ["type": "array", "items": target, "uniqueItems": true,
                         "description": productSkills.promptLanguage == .english
                             ? "Other affected steps of the same work_ref. All versions are checked together."
                             : "同一 work_ref 下也受影响的其他步骤，一次校验和更新。"]
            ] as [String: Any]
        ]
        var guide = AgentToolDefinition(
            name: Self.guideTaskName,
            description: productSkills.promptLanguage == .english
                ? "Apply new facts or corrections to selected queued or running steps. Preserve existing grants. Use current versions and omit secrets."
                : "给排队或执行中的步骤追加资料或纠正要求。保留现有授权，使用最新版本，不传凭据。",
            schema: try JSONSerialization.data(withJSONObject: guideSchema, options: .sortedKeys),
            effect: .write, providerID: ProductToolProviderID.agentTasks, skillBindingID: binding
        )
        guide.discoveryKeywords = ["补充", "材料", "追加", "纠正", "任务", "context", "update", "guide"]
        tools.append(guide)
        return tools
    }

    private func startDefinition(
        _ selection: [ProjectAgentMessageProject], target: [String: Any]
    ) throws -> AgentToolDefinition {
        let binding = ProductToolSkillBindingID.agentTasks
        let options = Self.capabilities(for: context).keys.sorted()
        let terminal = context.messageTools.contains(.terminal)
        var properties: [String: Any] = [
            "continue_task_ref": ["type": "string", "minLength": 1, "maxLength": 128,
                "description": productSkills.promptLanguage == .english
                    ? "Earlier task_ref for another step of the same request. Does not reuse tools or permissions."
                    : "接续同一委托的新步骤可填之前的 task_ref，仅关联工作记录，不继承权限。"],
            "independent": ["type": "boolean",
                "description": productSkills.promptLanguage == .english
                    ? "Separate an unrelated objective in the same message." : "同一消息里另一件独立的事。"],
            "acceptance_criteria": ["type": "array", "minItems": 1, "maxItems": 12, "uniqueItems": true,
                "items": ["type": "string", "minLength": 1, "maxLength": 500],
                "description": productSkills.promptLanguage == .english
                    ? "Observable outcomes for this part of the user's request. Preserve explicit constraints."
                    : "本任务要验证的实际成果，按用户要求拆分。保留明确的验收条件。"],
            "environment": ["type": "string", "minLength": 1, "maxLength": 240,
                "description": productSkills.promptLanguage == .english
                    ? "User-confirmed test environment or entry point. No secrets. Does not bind a server."
                    : "用户确认的验收环境或入口，不含凭据。此字段不能绑定服务器。"],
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
            "capabilities": ["type": "array", "description": text(terminal
                                ? .projectCapabilities : .projectReadTask),
                             "items": ["type": "string", "enum": options]]
        ]
        if !terminal { properties.removeValue(forKey: "remote_target") }
        else {
            properties["reuse_remote_target"] = [
                "type": "boolean", "description": productSkills.promptLanguage == .english
                    ? "Only to continue the same remote operation when no new target is named. Resolve the last unique user choice in this scope. Omit remote_target."
                    : "仅在明确继续同一远程操作且未改选时传 true，自动核实本范围最近一次用户点名的唯一目标。与 remote_target 二选一。"
            ]
        }
        var required = ["title", "objective"]
        if !selection.isEmpty {
            if terminal {
                properties["terminal_directory"] = [
                    "type": "string", "minLength": 1, "maxLength": 1024,
                    "description": productSkills.promptLanguage == .english
                        ? "Existing project-relative default working directory for shell commands. Same-project continuations reuse it. Use . for the project root."
                        : "终端默认工作目录，填写项目内已有目录的相对路径。同项目续办沿用，传 . 回到项目根目录。"
                ]
            }
            if computerFileGrant && context.messageTools.contains(.personalTools) {
                properties["file_scope"] = [
                    "type": "string", "enum": ["project", "computer"], "default": "project",
                    "description": productSkills.promptLanguage == .english
                        ? "Use computer only for requested files outside the project. Include project_write for writes. Managed service control needs no extra file access."
                        : "默认仅限目标项目。处理用户指定的项目外文件时选 computer，写入还需选择 project_write。管理后台服务无需扩大文件范围。"
                ]
            }
            properties["project_slot"] = ["type": "integer", "minimum": 1, "maximum": selection.count]
            if selection.count > 1 {
                required.append("project_slot")
                if terminal {
                    properties["compose_read_slots"] = [
                        "type": "array", "minItems": 1, "maxItems": selection.count - 1, "uniqueItems": true,
                        "items": ["type": "integer", "minimum": 1, "maximum": selection.count],
                        "description": productSkills.promptLanguage == .english
                            ? "Optional other selected project slots for read-only Compose file mounts."
                            : "仅当 Docker Compose 确需只读挂载其他已选项目的文件时，列出这些项目编号。"
                    ]
                }
            }
        }
        let schema = try JSONSerialization.data(withJSONObject: [
            "type": "object", "properties": properties, "required": required,
            "additionalProperties": false
        ], options: .sortedKeys)
        var task = AgentToolDefinition(
            name: Self.startTaskName,
            description: LocalAgentPromptCatalog.render(
                .projectTaskStart, language: productSkills.promptLanguage, values: ["get_task": Self.getTaskName]
            ) + " " + text(!terminal ? .projectReadTask : (selection.isEmpty ? .projectLocalTask : .projectBoundTask)),
            schema: schema, effect: .write,
            providerID: ProductToolProviderID.agentTasks, skillBindingID: binding
        )
        task.discoveryKeywords = ["任务", "执行", "文件", "替换", "task", "files", "replace"]
        if terminal {
            task.discoveryKeywords?.append(contentsOf: ["终端", "命令", "远程", "服务器", "SSH", "remote", "server", "terminal", "command"])
        }
        return task
    }

    static func composeProjects(_ arguments: [String: Any], context: LocalAgentChatRunContext,
                                project: ProjectAgentMessageProject?) throws -> [ProjectAgentMessageProject]? {
        guard let value = arguments["compose_read_slots"] else { return nil }
        let error = AgentGroupChatError.invalidField("compose_read_slots")
        guard let project, let selection = context.selectedProjects, context.messageTools.contains(.terminal),
              let values = value as? [Any], !values.isEmpty, values.count < selection.count else { throw error }
        var ids = Set<String>()
        for value in values {
            guard let slot = try LocalAgentChatToolProvider.optionalInteger(["slot": value], key: "slot"),
                  slot > 0, slot <= selection.count else { throw error }
            let peer = selection[Int(slot - 1)]
            guard peer.id != project.id, ids.insert(peer.id).inserted else { throw error }
        }
        return selection.filter { ids.contains($0.id) }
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
        if [Self.getTaskName, Self.retryTaskName, Self.cancelTaskName, Self.guideTaskName].contains(call.name) {
            return try await taskService.manage(context: context, call: call)
        }
        guard context.messageTools.contains(.taskExecution), call.name == Self.startTaskName else { return .failure("任务工具不可用。") }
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
