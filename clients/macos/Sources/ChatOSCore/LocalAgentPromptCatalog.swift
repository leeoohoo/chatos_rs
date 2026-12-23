import Foundation

/// Product-owned prompt templates used by the Agent runtime.
///
/// Prompt prose lives in bundled Markdown resources so it can be reviewed, versioned and
/// replaced without mixing policy text into the scheduler implementation. Code supplies only
/// program-owned facts through the declared placeholders.
public enum LocalAgentPromptTemplate: String, CaseIterable, Sendable {
    case directConversationStyle = "AgentPrompt.Direct.ConversationStyle"
    case conversationRoleProjectTeam = "AgentPrompt.ConversationRole.ProjectTeam"
    case conversationRoleHumanAgentDirect = "AgentPrompt.ConversationRole.HumanAgentDirect"
    case conversationRoleAgentAgentDirect = "AgentPrompt.ConversationRole.AgentAgentDirect"
    case conversationProjectTeam = "AgentPrompt.Conversation.ProjectTeam"
    case conversationHumanAgentDirect = "AgentPrompt.Conversation.HumanAgentDirect"
    case conversationAgentAgentDirect = "AgentPrompt.Conversation.AgentAgentDirect"
    case roomGoalUnset = "AgentPrompt.Conversation.RoomGoalUnset"
    case permissionStaffManagement = "AgentPrompt.Permission.StaffManagement"
    case permissionLocalProjects = "AgentPrompt.Permission.LocalProjects"
    case permissionSelectedProjects = "AgentPrompt.Permission.SelectedProjects"
    case managerCycle = "AgentPrompt.Cycle.Manager"
    case heartbeatDefault = "AgentPrompt.Cycle.HeartbeatDefault"
    case heartbeatDirective = "AgentPrompt.Cycle.HeartbeatDirective"
    case executorCycle = "AgentPrompt.Cycle.Executor"
    case todoStatusCycle = "AgentPrompt.Cycle.TodoStatus"
    case groupChatSystem = "AgentPrompt.GroupChat.System"
    case managerSystem = "AgentPrompt.Manager.System"
    case managerWakeUser = "AgentPrompt.Manager.WakeUser"
    case executorSystem = "AgentPrompt.Executor.System"
    case executorWakeUser = "AgentPrompt.Executor.WakeUser"
    case actionHeartbeat = "AgentPrompt.Action.Heartbeat"
    case actionTodo = "AgentPrompt.Action.Todo"
    case actionTodoStatus = "AgentPrompt.Action.TodoStatus"
    case actionDefault = "AgentPrompt.Action.Default"
    case deliveryUser = "AgentPrompt.GroupChat.DeliveryUser"
    case builderSystem = "AgentPrompt.Builder.System"
    case builderUser = "AgentPrompt.Builder.User"
    case agentDefaultRole = "AgentPrompt.Agent.DefaultRole"
    case approvalSystem = "AgentPrompt.Approval.System"
    case approvalUser = "AgentPrompt.Approval.User"

    fileprivate var requiredPlaceholders: Set<String> {
        switch self {
        case .conversationProjectTeam:
            ["room_goal"]
        case .managerCycle:
            ["heartbeat_directive"]
        case .heartbeatDirective:
            ["heartbeat_prompt"]
        case .groupChatSystem:
            [
                "conversation_role", "agent_name", "member_role", "responsibility",
                "role_prompt", "conversation_context", "capability_discovery_skill",
                "staffing_instructions", "project_instructions", "manager_instructions",
                "executor_instructions", "todo_status_instructions",
                "compact_communication_skill",
            ]
        case .managerSystem:
            [
                "agent_name", "responsibility", "role_prompt",
                "capability_discovery_skill", "staffing_instructions",
                "project_instructions",
                "manager_instructions", "compact_communication_skill",
                "todo_status_instructions",
            ]
        case .executorSystem:
            [
                "agent_name", "role_prompt", "capability_discovery_skill",
                "executor_instructions",
                "compact_communication_skill",
            ]
        case .deliveryUser:
            ["trigger_kind", "attachment_count", "trigger_payload", "requested_action"]
        case .builderUser:
            ["brief"]
        case .approvalUser:
            [
                "source", "cwd", "operation", "purpose", "requested_permissions", "risk_level",
                "risk_reason",
            ]
        case .directConversationStyle, .conversationRoleProjectTeam, .conversationRoleHumanAgentDirect,
             .conversationRoleAgentAgentDirect, .conversationHumanAgentDirect,
             .conversationAgentAgentDirect, .roomGoalUnset,
             .permissionStaffManagement, .permissionLocalProjects, .permissionSelectedProjects,
             .heartbeatDefault,
             .executorCycle, .todoStatusCycle,
             .actionHeartbeat, .actionTodo,
             .actionTodoStatus, .actionDefault, .builderSystem, .agentDefaultRole,
             .approvalSystem, .managerWakeUser, .executorWakeUser:
            []
        }
    }
}

public enum LocalAgentPromptCatalog {
    private static let templates: [ChatOSLanguage: [LocalAgentPromptTemplate: String]] = {
        var result: [ChatOSLanguage: [LocalAgentPromptTemplate: String]] = [:]
        for language in ChatOSLanguage.allCases {
            for template in LocalAgentPromptTemplate.allCases {
                let name = template.rawValue + (language == .english ? ".en-US" : "")
                guard let url = ChatOSCoreResourceBundle.bundle.url(forResource: name, withExtension: "md"),
                      let text = try? String(contentsOf: url, encoding: .utf8),
                      placeholders(in: text) == template.requiredPlaceholders else {
                    fatalError("Missing or invalid Agent prompt: \(name)")
                }
                result[language, default: [:]][template] = text.trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        return result
    }()

    public static func render(
        _ template: LocalAgentPromptTemplate,
        language: ChatOSLanguage = .english,
        values: [String: String] = [:]
    ) -> String {
        guard values.keys.allSatisfy(template.requiredPlaceholders.contains),
              Set(values.keys) == template.requiredPlaceholders,
              let source = templates[language]?[template] else {
            fatalError("Agent prompt values do not match template: \(template.rawValue)")
        }
        // Substitute only original placeholders. User-provided text can contain literal braces.
        var output = source
        let matches = placeholder.matches(in: source, range: NSRange(source.startIndex..., in: source))
        for match in matches.reversed() {
            guard let key = Range(match.range(at: 1), in: source),
                  let range = Range(match.range, in: output), let value = values[String(source[key])] else { continue }
            output.replaceSubrange(range, with: value)
        }
        return output
    }

    private static let placeholder = try! NSRegularExpression(pattern: #"\{\{([a-z0-9_]+)\}\}"#)

    private static func placeholders(in template: String) -> Set<String> {
        let range = NSRange(template.startIndex..., in: template)
        return Set(placeholder.matches(in: template, range: range).compactMap { match in
            guard let swiftRange = Range(match.range(at: 1), in: template) else { return nil }
            return String(template[swiftRange])
        })
    }
}
