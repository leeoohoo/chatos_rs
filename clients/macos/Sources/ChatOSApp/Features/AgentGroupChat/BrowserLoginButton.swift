import ChatOSConnector
import ChatOSCore
import SwiftUI

struct BrowserLoginButton: View {
    @Environment(\.chatLanguage) private var language
    @EnvironmentObject private var model: AppModel
    @ObservedObject var chat: AgentDirectChatViewModel
    let agentID: String
    @State private var presented = false
    @State private var sites: [String] = []

    private var title: String { language.localized("网站登录", english: "Website sign-in") }

    var body: some View {
        Button { presented = true } label: {
            Label(title, systemImage: sites.isEmpty ? "key" : "key.fill").labelStyle(.iconOnly)
        }
        .help(title)
        .accessibilityIdentifier("agent.direct.browserLogin")
        .task {
            sites = await model.localConnectorService.browserLoginSites(
                owner: chat.ownerUserID, room: chat.conversationID, agent: agentID
            )
        }
        .sheet(isPresented: $presented) {
            BrowserLoginEditor(service: model.localConnectorService, owner: chat.ownerUserID,
                               room: chat.conversationID, agent: agentID, name: chat.title, sites: $sites)
        }
    }
}

private struct BrowserLoginEditor: View {
    @Environment(\.chatLanguage) private var language
    @Environment(\.dismiss) private var dismiss
    let service: NativeLocalConnectorService
    let owner: String
    let room: String
    let agent: String
    let name: String
    @Binding var sites: [String]
    @State private var site = ""
    @State private var username = ""
    @State private var password = ""
    @State private var busy = false
    @State private var failed = false

    private var existing: String? {
        guard let origin = NativeLocalConnectorService.browserLoginOrigin(for: site), sites.contains(origin)
        else { return nil }
        return origin
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(language.localized("网站登录", english: "Website sign-in")).font(.headline)
            Text(language.localized("\(name) 和此私聊的后台任务会按登录页地址匹配账号。只添加可信站点，重启后清除。",
                                    english: "\(name) and this chat’s tasks use the login matching the sign-in page. Add trusted sites only. Cleared on restart."))
                .fixedSize(horizontal: false, vertical: true)
            if !sites.isEmpty {
                ScrollView {
                    VStack(spacing: 0) {
                        ForEach(sites, id: \.self) { origin in
                            row(origin).frame(height: 36)
                        }
                    }
                    .padding(.horizontal, 10)
                }
                .frame(height: CGFloat(min(5, sites.count)) * 36)
                .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 8))
            }
            Form {
                TextField(language.localized("站点", english: "Site"), text: $site, prompt: Text("https://example.com"))
                    .accessibilityIdentifier("agent.direct.browserLogin.site")
                TextField(language.localized("账号", english: "Username"), text: $username)
                SecureField(language.localized("密码", english: "Password"), text: $password)
            }
            .autocorrectionDisabled()
            if failed {
                Text(language.localized("请检查私聊和站点地址。只填 HTTPS 站点或本机地址，可带端口，无需路径。",
                                        english: "Check the chat and address. Use HTTPS or localhost, with an optional port and no path."))
                    .foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Spacer()
                Button(language.localized("完成", english: "Done")) { dismiss() }.keyboardShortcut(.cancelAction)
                Button(existing == nil ? language.localized("添加网站", english: "Add site")
                                       : language.localized("更新登录", english: "Update login")) {
                    busy = true
                    Task {
                        let ok = await service.setBrowserLogin(owner: owner, room: room, agent: agent,
                                                               site: site, username: username, password: password)
                        if ok {
                            reset()
                            await refresh()
                        } else { failed = true }
                        busy = false
                    }
                }
                .accessibilityIdentifier("agent.direct.browserLogin.save")
                .keyboardShortcut(.defaultAction)
                .disabled(site.isEmpty || username.isEmpty || password.isEmpty)
            }
        }
        .padding(24).frame(width: 480)
        .disabled(busy).interactiveDismissDisabled(busy)
        .task { await refresh() }
        .onDisappear { reset() }
    }

    private func row(_ origin: String) -> some View {
        HStack(spacing: 12) {
            Text(origin).lineLimit(1).truncationMode(.middle).help(origin)
            Spacer()
            Button(language.localized("编辑", english: "Edit")) {
                reset()
                site = origin
            }
            Button(language.localized("移除", english: "Remove"), role: .destructive) {
                busy = true
                Task {
                    if existing == origin { reset() }
                    await service.removeBrowserLogin(owner: owner, room: room, agent: agent, site: origin)
                    await refresh()
                    busy = false
                }
            }
        }
        .buttonStyle(.borderless)
    }

    private func refresh() async {
        sites = await service.browserLoginSites(owner: owner, room: room, agent: agent)
    }

    private func reset() {
        site = ""
        username = ""
        password = ""
        failed = false
    }
}
