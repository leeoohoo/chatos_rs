import ChatOSAgentRuntime
import ChatOSCore
import Foundation

/// The native chat or its validated task supplies this binding. It is never
/// decoded from an Agent argument, plugin output or page content.
struct BrowserLoginScope: Hashable, Sendable {
    let owner: String
    let room: String
    let agent: String
}

/// In-memory authorization only. Never serialize a login into a checkpoint,
/// project file, plugin configuration, approval event or tool argument.
struct BrowserLoginGrant: Sendable {
    static let toolName = "browser_sign_in"
    static let permissions: Set<String> = ["browser.page.control", "browser.managed.launch", "browser.cdp.raw"]
    let id = UUID()
    let origin: String
    let username: String
    let password: String

    init?(site: String, username: String, password: String) {
        guard !username.isEmpty, !password.isEmpty, username.utf8.count <= 318, password.utf8.count <= 318,
              let origin = Self.origin(for: site) else { return nil }
        self.origin = origin
        self.username = username
        self.password = password
    }

    static func origin(for site: String) -> String? {
        let site = site.trimmingCharacters(in: .whitespacesAndNewlines)
        guard site.utf8.allSatisfy({ $0 > 32 && $0 < 127 }), !site.contains("\\"),
              !site.contains("%"), !site.contains("@"),
              let parts = URLComponents(string: site), let scheme = parts.scheme?.lowercased(),
              let host = parts.host?.lowercased(), !host.isEmpty,
              parts.user == nil, parts.password == nil, parts.query == nil, parts.fragment == nil,
              parts.path == "" || parts.path == "/",
              scheme == "https" || (scheme == "http" && ["127.0.0.1", "localhost", "[::1]"].contains(host)),
              parts.port.map({ (1...65535).contains($0) }) ?? true else { return nil }
        let port = parts.port.flatMap { $0 == (scheme == "https" ? 443 : 80) ? nil : ":\($0)" } ?? ""
        let origin = "\(scheme)://\(host)\(port)"
        let normalized = site.hasSuffix("/") ? String(site.dropLast()) : site
        guard normalized.lowercased() == origin ||
                normalized.lowercased() == origin + (scheme == "https" ? ":443" : ":80") else { return nil }
        return origin
    }

    static func definition(gate: Data?) -> AgentToolDefinition {
        .init(name: toolName, description: """
        私密登录 / Use the login matching the current top-level origin in this private chat. No parameters. \
        Use isolated=true. After redirects, verify the actual login page. Each site needs its own matching login. \
        Call with {} before raw CDP, network recording or scripting. Submits once. Verify via a fresh snapshot. \
        Never request, read or supply a password. If unavailable, continue independent work.
        """, schema: Data(#"{"type":"object","properties":{},"additionalProperties":false}"#.utf8),
              effect: .write, pluginSkillGate: gate)
    }
}

extension NativeLocalConnectorService {
    public nonisolated static func browserLoginOrigin(for site: String) -> String? {
        BrowserLoginGrant.origin(for: site)
    }

    public func setBrowserLogin(
        owner: String, room: String, agent: String, site: String, username: String, password: String
    ) async -> Bool {
        let scope = BrowserLoginScope(owner: owner, room: room, agent: agent)
        guard let login = BrowserLoginGrant(site: site, username: username, password: password),
              let store = try? await agentGroupChatService?.store(),
              (try? await store.activeDirectProfile(owner: owner, room: room, agent: agent)) != nil,
              state.user?.id == owner else { return false }
        browserLogins[scope, default: [:]][login.origin] = login
        return true
    }

    public func browserLoginSites(owner: String, room: String, agent: String) -> [String] {
        guard state.user?.id == owner else { return [] }
        return browserLogins[.init(owner: owner, room: room, agent: agent)]?.keys.sorted() ?? []
    }

    public func removeBrowserLogin(owner: String, room: String, agent: String, site: String) {
        guard state.user?.id == owner, let origin = BrowserLoginGrant.origin(for: site) else { return }
        let scope = BrowserLoginScope(owner: owner, room: room, agent: agent)
        browserLogins[scope]?.removeValue(forKey: origin)
        if browserLogins[scope]?.isEmpty == true { browserLogins.removeValue(forKey: scope) }
    }

    func submitBrowserLogin(scope: BrowserLoginScope, session: String) async -> AgentToolOutcome {
        guard let store = try? await agentGroupChatService?.store(),
              (try? await store.activeDirectProfile(owner: scope.owner, room: scope.room, agent: scope.agent)) != nil,
              state.user?.id == scope.owner, browserLogins[scope]?.isEmpty == false else {
            return .failure("此私聊未设置可用的网站登录。可在私聊顶部钥匙按钮添加。不要索取密码，先完成其他可执行步骤。")
        }
        return await pluginRuntimeStore.signIn(session: session) { [weak self] origin in
            await self?.currentLogin(scope: scope, origin: origin)
        }
    }

    private func currentLogin(scope: BrowserLoginScope, origin: String) -> BrowserLoginGrant? {
        guard state.user?.id == scope.owner else { return nil }
        return browserLogins[scope]?[origin]
    }
}
