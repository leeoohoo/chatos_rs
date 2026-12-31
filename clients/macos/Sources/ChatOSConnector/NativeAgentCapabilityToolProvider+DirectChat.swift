import ChatOSCore
import Foundation

extension NativeInstalledAgentPlugin {
    var isChatOSBrowser: Bool {
        pluginKey == NativeBrowserPluginIdentity.marketplaceKey && componentKey == NativeBrowserPluginIdentity.componentKey
    }
}

/// Match the requested action, including queries in another language than
/// the plugin manifest. Only rank options already granted to this run.
enum BrowserDiscovery {
    static func matches(_ terms: [String]) -> Bool {
        let actions = ["网页", "浏览器", "网站", "表单", "页面", "登录", "登陆", "退出账号", "回调",
                       "截图", "填表", "代填", "自动填充", "点击", "browser", "sign-in", "signin",
                       "login", "logout", "callback", "autofill", "screenshot", "webpage", "navigate"]
        return terms.contains { term in actions.contains(where: term.contains) }
    }

    static func summary(_ plugin: NativeInstalledAgentPlugin, privateChat: Bool) -> String {
        guard plugin.isChatOSBrowser else { return plugin.description }
        let signIn = privateChat ? "私密登录可查 browser_sign_in。 " : ""
        return "隔离浏览器、网页交互、表单、登录、回调和截图。Use browser_session_open with isolated=true. " + signIn + plugin.description
    }
}

extension NativeAgentCapabilityToolProvider {
    func messagePluginMatches(terms: [String], offset: Int, scope: AgentTaskToolScope?) throws -> SearchResponse {
        guard offset >= 0 else { throw CapabilityUnavailable(message: "请使用搜索返回的 next_offset。") }
        let webTerms = ["联网", "网页", "浏览器", "上网", "网站", "搜索", "新闻", "查最新", "web", "search"]
        let needsBrowser = BrowserDiscovery.matches(terms) || terms.contains { term in webTerms.contains(where: term.contains) }
        let ranked = options.compactMap { option -> (Int, CapabilityOption)? in
            guard case let .plugin(plugin) = option.kind, scope?.permits(plugin.pluginID) != false else { return nil }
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

    static func forMessage(
        service: NativeLocalConnectorService,
        context: LocalAgentChatRunContext,
        profile: LocalAgentProfile,
        member: ProjectAgentRoomMember,
        catalog: [LocalAgentTodoPluginOption], store: PostgresAgentGroupChatStore? = nil
    ) -> NativeAgentCapabilityToolProvider? {
        guard context.messageTools.contains(.plugins), !context.isGroupChat || store != nil,
              profile.ownerUserID == context.ownerUserID, profile.id == context.agentID,
              profile.status == .active, member.status == .active,
              member.ownerUserID == context.ownerUserID, member.agentID == context.agentID,
              member.roomID == context.roomID else { return nil }
        let scope = AgentTaskToolScope(defaults: profile.draft.defaultPluginIDs,
                                       allowlist: member.draft.pluginAllowlist, selectedProjects: context.selectedProjects ?? [])
        let plugins = catalog.compactMap { item -> NativeInstalledAgentPlugin? in
            guard scope.permits(item.pluginID),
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
            installedPlugins: plugins, messageStore: store,
            executionPresentation: context.messageTools.contains(.privateLogin) ? .init(
                approvalSource: "plugin_agent_direct",
                approvalReasonPrefix: "Agent 请求执行 Plugin 操作", taskTitlePrefix: "Agent 私聊",
                loginScope: .init(owner: context.ownerUserID, room: context.roomID, agent: context.agentID)
            ) : .agentGroupChat,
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
            throw NativePluginRuntimeError.permissionDenied("插件已停用或版本发生变化，请在新消息中重新搜索。")
        }
    }
}
