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
        func render(_ template: LocalAgentPromptTemplate, values: [String: String] = [:]) -> String {
            LocalAgentPromptCatalog.render(template, language: language, values: values)
        }
        let inbox = LocalAgentChatToolProvider.inboxName(progressive: progressiveCommunication)
        let inboxValues = ["inbox_tool": inbox]
        if groupChat {
            let labels = try JSONEncoder().encode((directProjects ?? []).map(\.name))
            let system = [
                profile.draft.name, profile.draft.rolePrompt, render(.group, values: inboxValues),
                render(.visualReply), String(decoding: labels, as: UTF8.self),
            ].joined(separator: "\n")
            return [
                .init(role: .system, content: system),
                .init(role: .user, content: render(.groupWake), attachments: attachments),
            ]
        }
        var guidance = [render(.autonomy)]
        if delivery.lane == .manager {
            guidance.append(render(.delegation))
            guidance.append(render(.visualReply))
        }
        if delivery.triggerKind == .todoStatus { guidance.append(render(.recovery)) }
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
        let inboxGuidance = render(.inbox)
        if delivery.lane == .manager, let directProjects {
            let labels = try JSONEncoder().encode(directProjects.map(\.name))
            var sections = [
                render(.directIdentity, values: [
                    "agent_name": profile.draft.name, "role_prompt": profile.draft.rolePrompt,
                ]),
                work, inboxGuidance, render(.directConversationStyle), render(.direct, values: inboxValues),
                render(.directProjects, values: ["projects": String(decoding: labels, as: UTF8.self)]),
                staffingInstructions, projectInstructions,
            ]
            let isResult = delivery.triggerKind == .directTaskResult
            if isResult { sections.append(render(.directResult, values: inboxValues)) }
            return [
                .init(role: .system, content: sections.filter { !$0.isEmpty }.joined(separator: "\n\n")),
                .init(role: .user, content: render(isResult ? .directResultWake : .directWake), attachments: attachments),
            ]
        }
        let discovery = render(.discovery)
        if delivery.lane == .manager {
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
            let managerInstructions = render(.managerCycle, values: [
                "heartbeat_directive": heartbeatDirective, "inbox_tool": inbox,
            ])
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
                    "manager_instructions": managerInstructions,
                    "todo_status_instructions": delivery.triggerKind == .todoStatus ? render(.todoStatusCycle) : "",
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
                "executor_instructions": delivery.triggerKind == .todo ? render(.executorCycle) : "",
                "compact_communication_skill": communicationSkill.promptBlock,
            ]
        )
        let authorizedCapabilities = builtinCapabilities.map(\.rawValue).sorted()
        let grants = authorizedCapabilities.isEmpty ? render(.executorNone) : authorizedCapabilities.joined(separator: ", ")
        system += "\n\n" + work + "\n\n" + render(.executorGrants, values: ["capabilities": grants])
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
