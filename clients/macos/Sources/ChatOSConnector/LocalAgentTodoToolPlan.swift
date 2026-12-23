import ChatOSAgentRuntime
import ChatOSCore
import Foundation

extension LocalAgentChatToolProvider {
    enum PlanResolution {
        case resolved(LocalAgentTodoExecutionPlan)
        case rejected(AgentToolOutcome)
    }

    func resolveTodoPlan(
        _ arguments: [String: Any], previous: LocalAgentTodoExecutionPlan?,
        assigneeProfile: LocalAgentProfile, assigneeMember: ProjectAgentRoomMember
    ) async throws -> PlanResolution {
        let requestedKinds = try Self.optionalStringArray(
            arguments,
            key: "builtin_capabilities"
        )
        var builtinCapabilities: [LocalAgentTodoBuiltinCapability] =
            arguments["builtin_capabilities"] == nil ? previous?.builtinCapabilities ?? [] : []
        for rawValue in requestedKinds {
            guard let capability = LocalAgentTodoBuiltinCapability(rawValue: rawValue) else {
                return .rejected(Self.structuredFailure(
                    code: "unsupported_builtin_capability",
                    field: "builtin_capabilities",
                    message: "请求了客户端未提供的基础能力。请重新读取执行选项。",
                    retryable: true,
                    nextTool: Self.todoExecutionOptionsToolName
                ))
            }
            builtinCapabilities.append(capability)
        }
        guard Set(builtinCapabilities).count == builtinCapabilities.count else {
            return .rejected(Self.structuredFailure(
                code: "duplicate_builtin_capability",
                field: "builtin_capabilities",
                message: "同一种基础能力不能重复选择。",
                retryable: true
            ))
        }
        builtinCapabilities = LocalAgentTodoExecutionPlan.completingDependencies(
            in: builtinCapabilities
        )
        let requiresExecution = try Self.optionalBoolean(
            arguments,
            key: "requires_execution"
        ) ?? previous?.requiresExecution ?? true
        if !requiresExecution,
           builtinCapabilities.contains(where: {
               $0 != .projectRead
           }) {
            return .rejected(Self.structuredFailure(
                code: "execution_required",
                field: "requires_execution",
                message: "写入类能力或终端能力需要执行环境，请将 requires_execution 设为 true。",
                retryable: true
            ))
        }
        let pluginHints = try Self.optionalObjectArray(arguments, key: "plugin_hints")
        var pluginSelections: [LocalAgentTodoPluginSelection] =
            arguments["plugin_hints"] == nil ? previous?.plugins ?? [] : []
        var selectedPluginComponents = Set<String>()
        for (index, hint) in pluginHints.enumerated() {
            guard let reference = hint["plugin_ref"] as? String,
                  let option = await references.plugin(reference: reference) else {
                return .rejected(Self.structuredFailure(
                    code: "plugin_not_selectable",
                    field: "plugin_hints[\(index)].plugin_ref",
                    message: "Plugin 选项无效、已停用或已经过期。请重新读取本机执行选项。",
                    retryable: true,
                    nextTool: Self.todoExecutionOptionsToolName
                ))
            }
            guard selectedPluginComponents.insert("\(option.pluginID):\(option.componentKey)").inserted else {
                return .rejected(Self.structuredFailure(
                    code: "duplicate_plugin",
                    field: "plugin_hints[\(index)].plugin_ref",
                    message: "同一个 Plugin 不能被重复选择。",
                    retryable: true
                ))
            }
            guard (assigneeProfile.draft.defaultPluginIDs.isEmpty
                    || assigneeProfile.draft.defaultPluginIDs.contains(option.pluginID)),
                  (assigneeMember.draft.pluginAllowlist.isEmpty
                    || assigneeMember.draft.pluginAllowlist.contains(option.pluginID)) else {
                return .rejected(Self.structuredFailure(
                    code: "plugin_not_authorized_for_assignee",
                    field: "plugin_hints[\(index)].plugin_ref",
                    message: "该 Plugin 不在负责人个人默认范围与当前团队允许范围的交集中，请重新读取执行选项。",
                    retryable: true,
                    nextTool: Self.todoExecutionOptionsToolName
                ))
            }
            let reason = (hint["reason"] as? String) ?? ""
            pluginSelections.append(.init(
                pluginID: option.pluginID,
                componentKey: option.componentKey,
                displayName: option.displayName,
                reason: reason,
                pluginKey: option.pluginKey,
                releaseID: option.releaseID,
                version: option.version,
                artifactSHA256: option.artifactSHA256
            ))
        }
        let plan = LocalAgentTodoExecutionPlan(
            requiresExecution: requiresExecution, builtinCapabilities: builtinCapabilities,
            plugins: pluginSelections, selectionRevision: "local-capability-catalog-v1", selectedAtUnixMs: now()
        )
        try plan.validate()
        return .resolved(plan)
    }
}
