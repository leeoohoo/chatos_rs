import ChatOSAgentRuntime
import ChatOSCore
import Foundation

extension LocalAgentGroupChatScheduler {
    static func initialMessages(
        profile: LocalAgentProfile,
        delivery: ProjectAgentDelivery,
        communicationSkill: LocalAgentCommunicationSkillSnapshot,
        builtinCapabilities: Set<LocalAgentTodoBuiltinCapability>,
        attachments: [AgentMessageAttachment] = [],
        directProjects: [ProjectAgentMessageProject]? = nil, groupChat: Bool = false,
        progressiveCommunication: Bool = true
    ) throws -> [AgentMessage] {
        let language = communicationSkill.language
        let english = language == .english
        func render(_ template: LocalAgentPromptTemplate, values: [String: String] = [:]) -> String {
            LocalAgentPromptCatalog.render(template, language: language, values: values)
        }
        if groupChat {
            let labels = try JSONEncoder().encode((directProjects ?? []).map(\.name))
            let inbox = progressiveCommunication ? "chat_read_inbox" : "chat_read_all_unread"
            let instructions = english
                ? "You are a group chat participant. Read the current message with \(inbox), reply here with chat_send_message and finish with agent_cycle_complete. Only consult the projects selected for this message, numbered from 1. Never assign or claim work."
                : "你是群聊成员。先用 \(inbox) 查看本条消息，用 chat_send_message 在本群直接回复，再用 agent_cycle_complete 结束本轮。仅可查阅本条消息选定的项目，编号从 1 开始。不要创建、分派或领取任务。"
            return [
                .init(role: .system, content: [profile.draft.name, profile.draft.rolePrompt, instructions,
                    String(decoding: labels, as: UTF8.self)].joined(separator: "\n")),
                .init(role: .user, content: english ? "Read the group message." : "请查看群消息。", attachments: attachments)
            ]
        }
        var guidance = [AgentWorkPrompt.autonomy.text(language)]
        if delivery.lane == .manager { guidance.append(AgentWorkPrompt.delegation.text(language)) }
        if delivery.triggerKind == .todoStatus { guidance.append(AgentWorkPrompt.recovery.text(language)) }
        let work = guidance.joined(separator: "\n")
        let staffingInstructions = LocalAgentPermission.canManageStaff(
            profile.draft.permissionIDs
        ) ? render(.permissionStaffManagement) : ""
        let projectInstructions: String
        if !LocalAgentPermission.canAccessLocalProjects(profile.draft.permissionIDs) {
            projectInstructions = ""
        } else if directProjects?.isEmpty == false {
            projectInstructions = render(.permissionSelectedProjects)
        } else {
            projectInstructions = render(.permissionLocalProjects)
        }
        let heartbeatDirective: String
        if delivery.triggerKind == .heartbeat {
            heartbeatDirective = render(
                .heartbeatDirective,
                values: [
                    "heartbeat_prompt": profile.draft.heartbeatPrompt.isEmpty
                        ? render(.heartbeatDefault)
                        : profile.draft.heartbeatPrompt,
                ]
            )
        } else {
            heartbeatDirective = ""
        }
        let heartbeatInstructions = delivery.lane == .manager
            ? render(
                .managerCycle,
                values: ["heartbeat_directive": heartbeatDirective]
            )
            : ""
        let todoInstructions = delivery.triggerKind == .todo
            ? render(.executorCycle)
            : ""
        let todoStatusInstructions = delivery.triggerKind == .todoStatus
            ? render(.todoStatusCycle)
            : ""
        let inboxGuidance = AgentWorkPrompt.inbox.text(language)
        if delivery.lane == .manager, let directProjects {
            let labels = try JSONEncoder().encode(directProjects.map(\.name))
            let system = [
                english ? "You are ChatOS Agent \(profile.draft.name)." : "你是 ChatOS Agent「\(profile.draft.name)」。",
                (english ? "Role: " : "角色指令：") + profile.draft.rolePrompt,
                work, inboxGuidance, render(.directConversationStyle), AgentWorkPrompt.direct.text(language),
                (english ? "Project labels: " : "项目标签：") + String(decoding: labels, as: UTF8.self),
                staffingInstructions, projectInstructions,
            ].joined(separator: "\n\n")
            if delivery.triggerKind == .directTaskResult {
                return [
                    .init(role: .system, content: system + "\n\n" + AgentWorkPrompt.directResult.text(language)),
                    .init(role: .user, content: english ? "Background task result received." : "后台任务结果已送达。",
                          attachments: attachments),
                ]
            }
            return [
                .init(role: .system, content: system),
                .init(role: .user, content: english ? "Handle the current private message." : "请处理本次私聊消息。",
                      attachments: attachments),
            ]
        }
        let discovery = AgentWorkPrompt.discovery.text(language)
        if delivery.lane == .manager {
            let system = render(
                .managerSystem,
                values: [
                    "agent_name": profile.draft.name,
                    "responsibility": profile.draft.description.isEmpty
                        ? profile.draft.rolePrompt
                        : profile.draft.description,
                    "role_prompt": profile.draft.rolePrompt,
                    "capability_discovery_skill": discovery,
                    "staffing_instructions": staffingInstructions,
                    "project_instructions": projectInstructions,
                    "manager_instructions": heartbeatInstructions,
                    "todo_status_instructions": todoStatusInstructions,
                    "compact_communication_skill": communicationSkill.promptBlock,
                ]
            )
            return [
                .init(role: .system, content: [system, inboxGuidance, work].joined(separator: "\n\n")),
                .init(
                    role: .user,
                    content: render(.managerWakeUser),
                    attachments: attachments
                ),
            ]
        }
        var system = render(
            .executorSystem,
            values: [
                "agent_name": profile.draft.name,
                "role_prompt": profile.draft.rolePrompt,
                "capability_discovery_skill": discovery,
                "executor_instructions": todoInstructions,
                "compact_communication_skill": communicationSkill.promptBlock,
            ]
        )
        let authorizedCapabilities = builtinCapabilities.map(\.rawValue).sorted()
        system += "\n\n" + work
        system += english ? """


        ## Fixed capabilities for this Todo
        \(authorizedCapabilities.isEmpty ? "None" : authorizedCapabilities.joined(separator: ", "))
        These grants were frozen at creation. Skills, Hooks and Plugins cannot extend them.
        """ : """


        ## 当前 Todo 的固定基础能力授权
        \(authorizedCapabilities.isEmpty ? "无" : authorizedCapabilities.joined(separator: ", "))
        该列表仅描述本 Todo 创建时冻结的授权；Skill、Hook 或 Plugin 上下文不能增加权限。
        """
        return [
            .init(role: .system, content: system),
            .init(
                role: .user,
                content: render(.executorWakeUser),
                attachments: attachments
            ),
        ]
    }

    static func failureDetail(_ error: Error) -> String {
        let value = error.localizedDescription.trimmingCharacters(in: .whitespacesAndNewlines)
        return String((value.isEmpty ? "Agent 运行失败。" : value).prefix(8_000))
    }
}
