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
        builtinCapabilities = LocalAgentTodoExecutionPlan.completingDependencies(
            in: builtinCapabilities
        )
        let requestedExecution = try Self.optionalBoolean(
            arguments,
            key: "requires_execution"
        ) ?? previous?.requiresExecution ?? true
        // A prior read-only Todo can gain an execution tool in a later update.
        // Derive the environment from the requested tools instead of rejecting
        // a stale flag. This never adds project writes or extra plugins.
        let requiresExecution = requestedExecution || builtinCapabilities.contains { $0 != .projectRead }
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
            guard selectedPluginComponents.insert("\(option.pluginID):\(option.componentKey)").inserted else { continue }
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
