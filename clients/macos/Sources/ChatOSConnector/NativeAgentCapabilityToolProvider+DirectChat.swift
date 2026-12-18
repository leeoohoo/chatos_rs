import ChatOSCore
import Foundation

extension NativeAgentCapabilityToolProvider {
    func directPluginMatches(terms: [String], offset: Int) throws -> SearchResponse {
        guard offset >= 0 else { throw CapabilityUnavailable(message: "请使用搜索返回的 next_offset。") }
        let webTerms = ["联网", "网页", "浏览器", "上网", "网站", "搜索", "新闻", "查最新", "web", "search"]
        let needsBrowser = terms.contains { term in webTerms.contains(where: term.contains) }
        let ranked = options.compactMap { option -> (Int, CapabilityOption)? in
            guard case let .plugin(plugin) = option.kind else { return nil }
            let names = "\(option.name) \(plugin.pluginKey) \(plugin.componentKey)".lowercased()
            let description = option.description.lowercased()
            let browser = plugin.componentKey == NativeBrowserPluginIdentity.componentKey
            let score = terms.reduce(needsBrowser && browser ? 4 : 0) { score, term in
                score + (names.contains(term) ? 3 : description.contains(term) ? 1 : 0)
            }
            return score > 0 ? (score, option) : nil
        }
        let matches = ranked.sorted { $0.0 > $1.0 }.dropFirst(offset).prefix(4).map { _, option in
            PluginSummary(
                pluginOption: option.token, name: String(option.name.unicodeScalars.prefix(64)),
                description: String(option.description.unicodeScalars.prefix(160))
            )
        }
        let next = offset + matches.count
        return SearchResponse(matches: matches, nextOffset: next < ranked.count ? next : nil)
    }

    static func directChat(
        service: NativeLocalConnectorService,
        context: LocalAgentChatRunContext,
        profile: LocalAgentProfile,
        member: ProjectAgentRoomMember,
        catalog: [LocalAgentTodoPluginOption]
    ) -> NativeAgentCapabilityToolProvider? {
        guard context.lane == .manager, context.selectedProjects != nil,
              context.projectID == "direct:\(context.roomID)",
              profile.ownerUserID == context.ownerUserID, profile.id == context.agentID,
              profile.status == .active, member.status == .active,
              member.ownerUserID == context.ownerUserID, member.agentID == context.agentID,
              member.roomID == context.roomID else { return nil }
        let plugins = catalog.compactMap { item -> NativeInstalledAgentPlugin? in
            guard (profile.draft.defaultPluginIDs.isEmpty || profile.draft.defaultPluginIDs.contains(item.pluginID)),
                  (member.draft.pluginAllowlist.isEmpty || member.draft.pluginAllowlist.contains(item.pluginID)),
                  item.componentKey != NativeInstalledAgentPlugin.skillsOnlyComponentKey,
                  !item.releaseID.isEmpty, !item.artifactSHA256.isEmpty else { return nil }
            return .init(
                pluginID: item.pluginID, pluginKey: item.pluginKey, componentKey: item.componentKey,
                displayName: item.displayName, description: item.description, releaseID: item.releaseID,
                version: item.version, artifactSHA256: item.artifactSHA256
            )
        }
        guard !plugins.isEmpty else { return nil }
        // Project tags authorize the separate read tools only. Plugins never inherit a project
        // root or terminal access. The conversation directory is created on first use.
        return .init(
            service: service, ownerUserID: context.ownerUserID, runContext: context,
            projectContext: .device, resolvedProject: nil, builtinCapabilities: [],
            installedPlugins: plugins, executionPresentation: .init(
                approvalSource: "plugin_agent_direct",
                approvalReasonPrefix: "私聊 Agent 请求执行 Plugin 操作", taskTitlePrefix: "Agent 私聊"
            ),
            skillToolNames: .agentGroupChat
        )
    }
}

extension NativeLocalConnectorService {
    func validateDirectPlugin(_ plugin: NativeInstalledAgentPlugin, ownerUserID: String) throws {
        guard state.user?.id == ownerUserID,
              state.pluginPreferences[plugin.pluginID] ?? true,
              let record = state.installedPluginRecords?[plugin.pluginID],
              record.releaseID == plugin.releaseID, record.version == plugin.version,
              record.artifactSHA256 == plugin.artifactSHA256,
              (record.pluginKey ?? record.pluginID) == plugin.pluginKey else {
            throw NativePluginRuntimeError.permissionDenied("私聊插件已停用或版本发生变化，请在新消息中重新搜索。")
        }
    }
}
