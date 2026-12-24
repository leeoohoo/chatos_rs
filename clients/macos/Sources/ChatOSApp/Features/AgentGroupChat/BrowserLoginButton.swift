import ChatOSConnector
import ChatOSCore
import SwiftUI

struct BrowserLoginButton: View {
    @Environment(\.chatLanguage) private var language
    @EnvironmentObject private var model: AppModel
    @ObservedObject var chat: AgentDirectChatViewModel
    let agentID: String
    @State private var presented = false
    @State private var current: String?

    private var title: String { language.localized("网站登录", english: "Website sign-in") }

    var body: some View {
        Button { presented = true } label: {
            Label(title, systemImage: current == nil ? "key" : "key.fill").labelStyle(.iconOnly)
        }
        .help(title)
        .accessibilityIdentifier("agent.direct.browserLogin")
        .task {
            current = await model.localConnectorService.browserLoginSite(
                owner: chat.ownerUserID, room: chat.conversationID, agent: agentID
            )
        }
        .sheet(isPresented: $presented) {
            BrowserLoginEditor(service: model.localConnectorService, owner: chat.ownerUserID,
                               room: chat.conversationID, agent: agentID, name: chat.title, current: $current)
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
    @Binding var current: String?
    @State private var site = ""
    @State private var username = ""
    @State private var password = ""
    @State private var busy = false
    @State private var failed = false

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(language.localized("网站登录", english: "Website sign-in")).font(.headline)
            Text(language.localized("允许 \(name) 在此私聊及其后台任务中向指定网站提交登录表单。仅限可信站点，重启 ChatOS 后清除。",
                                    english: "Allow \(name) and this chat’s tasks to sign in to one trusted site. Cleared when ChatOS restarts."))
                .fixedSize(horizontal: false, vertical: true)
            if let current {
                HStack {
                    Text(current).lineLimit(1).truncationMode(.middle)
                    Spacer()
                    Button(language.localized("移除", english: "Remove"), role: .destructive) {
                        busy = true
                        Task {
                            await service.removeBrowserLogin(owner: owner, room: room, agent: agent)
                            self.current = nil
                            dismiss()
                        }
                    }
                }
            }
            Form {
                TextField(language.localized("站点", english: "Site"), text: $site, prompt: Text("https://example.com"))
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
                Button(language.localized("取消", english: "Cancel")) { dismiss() }.keyboardShortcut(.cancelAction)
                Button(language.localized("启用", english: "Enable")) {
                    busy = true
                    Task {
                        let ok = await service.setBrowserLogin(owner: owner, room: room, agent: agent,
                                                               site: site, username: username, password: password)
                        busy = false
                        failed = !ok
                        if ok {
                            current = await service.browserLoginSite(owner: owner, room: room, agent: agent)
                            dismiss()
                        }
                    }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(site.isEmpty || username.isEmpty || password.isEmpty)
            }
        }
        .padding(24).frame(width: 440)
        .disabled(busy).interactiveDismissDisabled(busy)
        .onAppear { site = current ?? "" }
        .onDisappear { username = ""; password = ""; site = "" }
    }
}
