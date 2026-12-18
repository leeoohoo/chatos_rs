import AppKit
import ChatOSAPI
import ChatOSCore
import SwiftUI
import WebKit

struct PluginApplicationsView: View {
    @EnvironmentObject private var model: AppModel

    private let columns = [
        GridItem(.adaptive(minimum: 210, maximum: 280), spacing: 16),
    ]

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                HStack(alignment: .firstTextBaseline) {
                    VStack(alignment: .leading, spacing: 5) {
                        Text(model.localized("应用", english: "Applications"))
                            .font(.system(size: 28, weight: .semibold, design: .rounded))
                        Text(model.localized(
                            "打开已安装并启用的插件应用。",
                            english: "Open installed and enabled plugin applications."
                        ))
                        .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button(
                        model.localized("刷新", english: "Refresh"),
                        systemImage: "arrow.clockwise",
                        action: model.refreshPluginApplications
                    )
                    .disabled(model.resources.isPluginApplicationsLoading)
                }

                if model.resources.isPluginApplicationsLoading && model.resources.pluginApplications.isEmpty {
                    HStack(spacing: 10) {
                        ProgressView()
                        Text(model.localized("正在读取插件应用…", english: "Loading plugin apps…"))
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, minHeight: 220)
                } else if let error = model.resources.pluginApplicationsError,
                          model.resources.pluginApplications.isEmpty {
                    ContentUnavailableView(
                        model.localized("应用加载失败", english: "Applications Failed to Load"),
                        systemImage: "exclamationmark.triangle",
                        description: Text(error)
                    )
                } else if model.resources.pluginApplications.isEmpty {
                    ContentUnavailableView {
                        Label(
                            model.localized("还没有插件应用", english: "No Plugin Applications"),
                            systemImage: "square.grid.2x2"
                        )
                    } description: {
                        Text(model.localized(
                            "请先在插件市场安装一个带页面的插件，并保持它处于启用状态。",
                            english: "Install a plugin with a workbench page from the marketplace and keep it enabled."
                        ))
                    } actions: {
                        Button(model.localized("打开插件管理", english: "Open Plugin Management")) {
                            model.openGlobalSearchSettings(tab: .plugins)
                        }
                    }
                    .frame(maxWidth: .infinity, minHeight: 320)
                } else {
                    LazyVGrid(columns: columns, alignment: .leading, spacing: 16) {
                        ForEach(model.resources.pluginApplications) { application in
                            applicationCard(application)
                        }
                    }
                }
            }
            .padding(28)
        }
        .background(Color(nsColor: .windowBackgroundColor))
        .task {
            if model.resources.pluginApplications.isEmpty {
                model.refreshPluginApplications()
            }
        }
    }

    private func applicationCard(_ application: LocalConnectorPluginApplication) -> some View {
        Button {
            model.selection = .pluginApplication(application.pluginID, application.componentKey)
        } label: {
            VStack(alignment: .leading, spacing: 16) {
                HStack(alignment: .top) {
                    PluginApplicationIcon(application: application, size: 54)
                    Spacer()
                    Image(systemName: "arrow.up.right")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.tertiary)
                }

                VStack(alignment: .leading, spacing: 6) {
                    Text(application.displayName)
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    Text(application.description.isEmpty
                         ? model.localized("插件应用", english: "Plugin application")
                         : application.description)
                        .font(.system(size: 12.5))
                        .foregroundStyle(.secondary)
                        .lineLimit(3)
                        .frame(minHeight: 47, alignment: .topLeading)
                }

                Label(
                    application.requiresLocalRuntime
                        ? model.localized("本地服务", english: "Local service")
                        : model.localized("内嵌页面", english: "Embedded page"),
                    systemImage: application.requiresLocalRuntime ? "bolt.horizontal.circle" : "doc.richtext"
                )
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.secondary)
            }
            .padding(17)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .stroke(Color.primary.opacity(0.09), lineWidth: 1)
            }
            .contentShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
        }
        .buttonStyle(.plain)
    }
}

struct PluginApplicationHostView: View {
    @EnvironmentObject private var model: AppModel
    let application: LocalConnectorPluginApplication

    @StateObject private var viewModel: PluginApplicationHostViewModel
    @State private var reloadToken = 0

    init(
        application: LocalConnectorPluginApplication,
        viewModel: PluginApplicationHostViewModel
    ) {
        self.application = application
        _viewModel = StateObject(wrappedValue: viewModel)
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Button {
                    close()
                } label: {
                    Image(systemName: "chevron.left")
                }
                .buttonStyle(.borderless)
                .help(model.localized("返回应用列表", english: "Back to Applications"))

                PluginApplicationIcon(application: application, size: 30)
                Text(application.displayName)
                    .font(.system(size: 14, weight: .semibold))
                if viewModel.phase != .choosingContext,
                   viewModel.requiresContextSelection {
                    Text(selectedProjectName ?? model.localized("公共项目", english: "Shared Project"))
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(.quaternary, in: Capsule())
                    Button(model.localized("切换", english: "Switch")) {
                        viewModel.chooseAnotherContext()
                    }
                    .buttonStyle(.borderless)
                    .font(.system(size: 11))
                }
                Spacer()
                if viewModel.launch != nil {
                    Button {
                        reloadToken += 1
                    } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                    .buttonStyle(.borderless)
                    .help(model.localized("重新载入", english: "Reload"))
                }
            }
            .padding(.horizontal, 14)
            .frame(height: 48)
            .background(.bar)
            .overlay(alignment: .bottom) { Divider() }

            Group {
                if viewModel.phase == .choosingContext {
                    contextPicker
                } else if let launch = viewModel.launch {
                    RestrictedPluginWebView(
                        launch: launch,
                        projectContext: viewModel.bridgeContext,
                        reloadToken: reloadToken,
                        onDesignChat: openDesignChat
                    )
                } else if let errorMessage = viewModel.errorMessage {
                    ContentUnavailableView {
                        Label(
                            model.localized("应用无法打开", english: "Application Could Not Open"),
                            systemImage: "exclamationmark.triangle"
                        )
                    } description: {
                        Text(errorMessage)
                    } actions: {
                        Button(model.localized("重试", english: "Try Again")) {
                            viewModel.retry()
                        }
                        Button(model.localized("返回应用列表", english: "Back to Applications")) {
                            close()
                        }
                    }
                } else {
                    VStack(spacing: 14) {
                        ProgressView()
                            .controlSize(.large)
                        Text(model.localized("正在启动插件应用…", english: "Starting plugin application…"))
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .task(id: application.id) {
            viewModel.activate()
        }
        .onDisappear { viewModel.deactivate() }
    }

    private func openDesignChat(
        projectID: String,
        selection: PluginDesignSelection,
        label: String,
        implement: Bool
    ) async throws {
        let owner = model.authenticatedUserID
        let generation = model.workspaceAccountGeneration
        let sessionID = try await model.ensureProjectConversation(projectID: projectID)
        guard owner != nil, owner == model.authenticatedUserID,
              generation == model.workspaceAccountGeneration,
              viewModel.bridgeContext?.projectID == projectID,
              model.selection == .pluginApplication(application.pluginID, application.componentKey) else {
            throw CancellationError()
        }
        let conversation = model.conversation(for: sessionID)
        let shortLabel = String(label.prefix(125))
        conversation.selectedCapability = .plugin(
            key: NativeDesignScoutIdentity.marketplaceKey,
            componentKey: NativeDesignScoutIdentity.componentKey,
            displayName: application.displayName + " · " + shortLabel
        )
        conversation.pluginDesignSelection = selection
        if conversation.draft.isEmpty {
            conversation.draft = implement
                ? model.localized("请按已选中的设计「\(shortLabel)」实现。", english: "Implement the selected design “\(shortLabel)”.")
                : model.localized("请修改已选中的设计「\(shortLabel)」。", english: "Edit the selected design “\(shortLabel)”.")
        }
        model.projectConversation = conversation
        model.selection = .project(projectID)
        model.projectTab = .messages
    }

    private var selectedProjectName: String? {
        guard let selectedProjectID = viewModel.selectedProjectID else { return nil }
        return model.workspaceProjects.first(where: { $0.id == selectedProjectID })?.name
    }

    private var contextPicker: some View {
        VStack(alignment: .leading, spacing: 18) {
            VStack(alignment: .leading, spacing: 6) {
                Text(model.localized("选择应用项目", english: "Choose Application Project"))
                    .font(.system(size: 24, weight: .semibold, design: .rounded))
                Text(model.localized(
                    "插件会为每个 ChatOS 用户和项目使用独立的数据目录。",
                    english: "The plugin uses a separate data directory for every ChatOS user and project."
                ))
                .foregroundStyle(.secondary)
            }
            ScrollView {
                LazyVStack(spacing: 10) {
                    if viewModel.allowsDeviceContext {
                        contextButton(
                            title: model.localized("公共项目", english: "Shared Project"),
                            subtitle: model.localized(
                                "用于没有关联 ChatOS 项目的图形和数据",
                                english: "For diagrams and data not tied to a ChatOS project"
                            ),
                            systemImage: "person.crop.square"
                        ) {
                            viewModel.selectDeviceContext()
                        }
                    }
                    ForEach(model.workspaceProjects) { project in
                        contextButton(
                            title: project.name,
                            subtitle: project.displayRootPath ?? project.rootPath
                                ?? model.localized("ChatOS 项目", english: "ChatOS project"),
                            systemImage: "folder"
                        ) {
                            viewModel.selectProject(id: project.id)
                        }
                    }
                }
            }
        }
        .frame(maxWidth: 680, maxHeight: 640, alignment: .leading)
        .padding(32)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func contextButton(
        title: String,
        subtitle: String,
        systemImage: String,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 14) {
                Image(systemName: systemImage)
                    .font(.system(size: 20, weight: .medium))
                    .frame(width: 42, height: 42)
                    .background(Color.accentColor.opacity(0.12), in: RoundedRectangle(cornerRadius: 11))
                VStack(alignment: .leading, spacing: 3) {
                    Text(title).font(.system(size: 14, weight: .semibold))
                    Text(subtitle).font(.system(size: 11.5)).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer()
                Image(systemName: "chevron.right").foregroundStyle(.tertiary)
            }
            .padding(13)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14))
            .overlay { RoundedRectangle(cornerRadius: 14).stroke(Color.primary.opacity(0.08)) }
        }
        .buttonStyle(.plain)
    }

    private func close() {
        viewModel.deactivate()
        model.selection = .applications
    }
}

private struct PluginApplicationIcon: View {
    let application: LocalConnectorPluginApplication
    let size: CGFloat
    @State private var icon: NSImage?

    private static let maximumBytes = 5 * 1_024 * 1_024
    private static let maximumSourcePixelCount = 16_000_000
    private static let maximumDisplayPixelSize = 256

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: size * 0.24, style: .continuous)
                .fill(application.brandColor.flatMap(Color.init(pluginHex:)) ?? Color.accentColor)
                .shadow(color: .black.opacity(0.12), radius: 5, y: 2)
            if let icon {
                Image(nsImage: icon)
                    .resizable()
                    .scaledToFit()
                    .padding(size * 0.16)
            } else {
                Image(systemName: "square.stack.3d.up.fill")
                    .resizable()
                    .scaledToFit()
                    .foregroundStyle(.white)
                    .padding(size * 0.24)
            }
        }
        .frame(width: size, height: size)
        .task(id: application.iconURL) {
            icon = nil
            guard let iconURL = application.iconURL, iconURL.isFileURL else { return }
            let loaded = await AppLocalImageThumbnailCache.image(
                for: iconURL,
                maximumBytes: Self.maximumBytes,
                maximumSourcePixelCount: Self.maximumSourcePixelCount,
                maximumDisplayPixelSize: Self.maximumDisplayPixelSize
            )
            guard !Task.isCancelled else { return }
            icon = loaded
        }
    }
}

private struct RestrictedPluginWebView: NSViewRepresentable {
    typealias DesignChatAction = @MainActor (String, PluginDesignSelection, String, Bool) async throws -> Void
    var launch: LocalConnectorPluginApplicationLaunch
    var projectContext: PluginApplicationBridgeContext?
    var reloadToken: Int
    var onDesignChat: DesignChatAction

    func makeCoordinator() -> Coordinator {
        Coordinator(
            launch: launch,
            projectContext: projectContext,
            onDesignChat: onDesignChat
        )
    }

    func makeNSView(context: Context) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = launch.websiteDataStoreID.map(WKWebsiteDataStore.init(forIdentifier:))
            ?? .nonPersistent()
        configuration.preferences.isElementFullscreenEnabled = true
        configuration.userContentController.addUserScript(WKUserScript(
            source: Coordinator.bootstrapScript,
            injectionTime: .atDocumentStart,
            forMainFrameOnly: true
        ))
        configuration.userContentController.add(context.coordinator, name: Coordinator.handlerName)
        let webView = WKWebView(frame: .zero, configuration: configuration)
        webView.navigationDelegate = context.coordinator
        context.coordinator.load(launch.url, in: webView, reloadToken: reloadToken)
        return webView
    }

    func updateNSView(_ webView: WKWebView, context: Context) {
        context.coordinator.update(
            launch: launch,
            projectContext: projectContext,
            onDesignChat: onDesignChat
        )
        context.coordinator.load(launch.url, in: webView, reloadToken: reloadToken)
    }

    static func dismantleNSView(_ webView: WKWebView, coordinator: Coordinator) {
        coordinator.invalidate()
        webView.configuration.userContentController.removeScriptMessageHandler(forName: Coordinator.handlerName)
        webView.navigationDelegate = nil
    }

    @MainActor final class Coordinator: NSObject, WKNavigationDelegate, WKScriptMessageHandler {
        static let handlerName = "chatosPluginBridge"
        static let bootstrapScript = #"""
        (() => {
          const pending = new Map();
          let ready = null;
          window.__chatosReceiveHostMessage = message => {
            if (!message || typeof message !== 'object') return;
            if (message.type === 'chatos.plugin_ui.ready') {
              ready = message;
              window.dispatchEvent(new CustomEvent('chatos:host-ready', { detail: message }));
              return;
            }
            if (message.type !== 'chatos.plugin_ui.response') return;
            const callback = pending.get(message.request_id);
            if (!callback) return;
            pending.delete(message.request_id);
            message.ok ? callback.resolve(message.result) : callback.reject(Object.assign(new Error(message.error_message || 'Host request failed'), { code: message.error_code }));
          };
          window.chatosHost = Object.freeze({
            capabilities: () => ready ? [...ready.capabilities] : [],
            request: (method, payload = {}) => new Promise((resolve, reject) => {
              if (!ready) return reject(new Error('ChatOS host bridge is not ready'));
              if (!ready.capabilities.includes(method)) return reject(new Error(`Host capability is not granted: ${method}`));
              const request_id = crypto.randomUUID();
              pending.set(request_id, { resolve, reject });
              window.webkit.messageHandlers.chatosPluginBridge.postMessage({
                type: 'chatos.plugin_ui.request', protocol_version: 1,
                adapter_session_id: ready.adapter_session_id,
                host_session_nonce: ready.host_session_nonce,
                request_id, method, payload
              });
            })
          });
        })();
        """#

        private(set) var launch: LocalConnectorPluginApplicationLaunch
        private var projectContext: PluginApplicationBridgeContext?
        var allowedURL: URL
        private var loadedURL: URL?
        private var loadedReloadToken: Int?
        private let adapterSessionID = UUID().uuidString.lowercased()
        private let hostSessionNonce = UUID().uuidString.lowercased() + UUID().uuidString.lowercased()
        private var webView: WKWebView?
        private var onDesignChat: DesignChatAction
        private var previewGrants: Set<URL> = []

        private struct DesignCard: Decodable {
            let selection: PluginDesignSelection
            let mode: String
        }

        private struct ValidatedDesign: Decodable {
            let title: String
            let targetLabel: String?
        }

        init(
            launch: LocalConnectorPluginApplicationLaunch,
            projectContext: PluginApplicationBridgeContext?,
            onDesignChat: @escaping DesignChatAction
        ) {
            self.launch = launch
            self.projectContext = projectContext
            self.onDesignChat = onDesignChat
            self.allowedURL = launch.url
        }

        func update(
            launch: LocalConnectorPluginApplicationLaunch,
            projectContext: PluginApplicationBridgeContext?,
            onDesignChat: @escaping DesignChatAction
        ) {
            if self.launch != launch { revokePreviews() }
            self.launch = launch
            self.projectContext = projectContext
            self.onDesignChat = onDesignChat
            allowedURL = launch.url
        }

        func load(_ url: URL, in webView: WKWebView, reloadToken: Int) {
            guard loadedURL != url || loadedReloadToken != reloadToken else { return }
            revokePreviews()
            loadedURL = url
            loadedReloadToken = reloadToken
            self.webView = webView
            if url.isFileURL {
                webView.loadFileURL(url, allowingReadAccessTo: url.deletingLastPathComponent())
            } else {
                var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
                if let authenticationToken = launch.authenticationToken {
                    request.setValue(
                        authenticationToken,
                        forHTTPHeaderField: LocalConnectorPluginApplicationLaunch.authenticationHeaderName
                    )
                }
                webView.load(request)
            }
        }

        func invalidate() {
            webView = nil
            revokePreviews()
        }

        private func revokePreviews() {
            let grants = previewGrants
            let launch = launch
            previewGrants.removeAll()
            Task {
                for grant in grants {
                    if let data = try? JSONEncoder().encode(["url": grant.absoluteString]) {
                        _ = try? await DesignScoutHostRequest.post("revoke-preview", body: data, launch: launch)
                    }
                }
            }
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            sendReady(to: webView)
        }

        nonisolated func userContentController(
            _ userContentController: WKUserContentController,
            didReceive message: WKScriptMessage
        ) {
            Task { @MainActor [weak self] in self?.receive(message) }
        }

        private func receive(_ message: WKScriptMessage) {
            guard message.name == Self.handlerName,
                  message.frameInfo.isMainFrame,
                  message.webView === webView,
                  let currentURL = message.webView?.url,
                  allows(currentURL),
                  let value = message.body as? [String: Any],
                  let data = try? JSONSerialization.data(withJSONObject: value),
                  data.count <= 256 * 1_024,
                  value["type"] as? String == "chatos.plugin_ui.request",
                  (value["protocol_version"] as? NSNumber)?.intValue == 1,
                  value["adapter_session_id"] as? String == adapterSessionID,
                  value["host_session_nonce"] as? String == hostSessionNonce,
                  let requestID = validIdentifier(value["request_id"] as? String),
                  let method = value["method"] as? String,
                  launch.application.bridgeCapabilities.contains(method),
                  let payload = value["payload"] as? [String: Any] else {
                return
            }
            Task {
                do {
                    let result = try await handle(method: method, payload: payload)
                    respond(requestID: requestID, ok: true, result: result)
                } catch {
                    respond(
                        requestID: requestID,
                        ok: false,
                        result: [:],
                        errorCode: "host_request_failed",
                        errorMessage: error.localizedDescription
                    )
                }
            }
        }

        private func handle(method: String, payload: [String: Any]) async throws -> Any {
            switch method {
            case "host.context.read":
                return [
                    "projectId": projectContext?.projectID as Any,
                    "projectName": projectContext?.projectName as Any,
                    "capabilities": launch.application.bridgeCapabilities,
                ]
            case "host.design.allowPreview":
                guard let raw = payload["url"] as? String, let url = URL(string: raw),
                      DesignScoutHostRequest.isPreviewGrant(url),
                      !DesignScoutHostRequest.sameOrigin(url, launch.url), previewGrants.count < 20 else {
                    throw ChatOSAPIError.invalidRequest("设计预览地址无效。")
                }
                let currentLaunch = launch
                let currentReloadToken = loadedReloadToken
                _ = try await DesignScoutHostRequest.post(
                    "validate-preview", body: JSONEncoder().encode(["url": raw]), launch: currentLaunch
                )
                guard webView != nil, currentLaunch == launch, currentReloadToken == loadedReloadToken else {
                    throw CancellationError()
                }
                previewGrants.insert(url)
                return ["allowed": true]
            case "host.design.closePreview":
                if let raw = payload["origin"] as? String, let origin = URL(string: raw) {
                    previewGrants = previewGrants.filter { !DesignScoutHostRequest.sameOrigin($0, origin) }
                }
                return ["closed": true]
            case "host.design.chat":
                let card = try JSONDecoder().decode(DesignCard.self, from: JSONSerialization.data(withJSONObject: payload))
                guard let projectID = projectContext?.projectID, card.selection.isValid,
                      card.mode == "edit" || (card.mode == "implement" && card.selection.version == "delivered") else {
                    throw ChatOSAPIError.invalidRequest("请选中一个可用于该操作的项目设计。")
                }
                struct Request: Encodable { let selection: PluginDesignSelection }
                let currentLaunch = launch
                let currentReloadToken = loadedReloadToken
                let data = try await DesignScoutHostRequest.post(
                    "validate-selection", body: JSONEncoder().encode(Request(selection: card.selection)), launch: currentLaunch
                )
                guard webView != nil, currentLaunch == launch, currentReloadToken == loadedReloadToken,
                      projectContext?.projectID == projectID else { throw CancellationError() }
                let design = try JSONDecoder().decode(ValidatedDesign.self, from: data)
                let label = [design.title, design.targetLabel].compactMap { $0 }.joined(separator: " · ")
                try await onDesignChat(projectID, card.selection, label, card.mode == "implement")
                return ["opened": true]
            default:
                throw ChatOSAPIError.invalidRequest("宿主能力未实现")
            }
        }

        private func sendReady(to webView: WKWebView) {
            deliver([
                "type": "chatos.plugin_ui.ready",
                "protocol_version": 1,
                "adapter_session_id": adapterSessionID,
                "host_session_nonce": hostSessionNonce,
                "capabilities": launch.application.bridgeCapabilities,
            ], to: webView)
        }

        private func respond(
            requestID: String,
            ok: Bool,
            result: Any,
            errorCode: String? = nil,
            errorMessage: String? = nil
        ) {
            var response: [String: Any] = [
                "type": "chatos.plugin_ui.response", "protocol_version": 1,
                "adapter_session_id": adapterSessionID, "host_session_nonce": hostSessionNonce,
                "request_id": requestID, "ok": ok, "result": result,
            ]
            if let errorCode { response["error_code"] = errorCode }
            if let errorMessage { response["error_message"] = errorMessage }
            if let webView { deliver(response, to: webView) }
        }

        private func deliver(_ value: [String: Any], to webView: WKWebView) {
            guard let data = try? JSONSerialization.data(withJSONObject: value),
                  let json = String(data: data, encoding: .utf8) else { return }
            webView.evaluateJavaScript("window.__chatosReceiveHostMessage(\(json))")
        }

        private func validIdentifier(_ value: String?) -> String? {
            guard let value, !value.isEmpty, value.utf8.count <= 256,
                  value.unicodeScalars.allSatisfy({ !CharacterSet.controlCharacters.contains($0) }) else { return nil }
            return value
        }

        @MainActor func webView(
            _ webView: WKWebView,
            decidePolicyFor navigationAction: WKNavigationAction,
            decisionHandler: @escaping @MainActor @Sendable (WKNavigationActionPolicy) -> Void
        ) {
            guard let destination = navigationAction.request.url else {
                decisionHandler(.cancel)
                return
            }
            let allowed: Bool
            if navigationAction.targetFrame?.isMainFrame == true {
                allowed = allows(destination)
            } else if navigationAction.targetFrame != nil {
                allowed = destination.absoluteString == "about:blank"
                    || previewGrants.contains { DesignScoutHostRequest.sameOrigin(destination, $0) }
            } else {
                allowed = false
            }
            decisionHandler(allowed ? .allow : .cancel)
        }

        private func allows(_ destination: URL) -> Bool {
            if destination.absoluteString == "about:blank" { return true }
            if allowedURL.isFileURL {
                let root = allowedURL.deletingLastPathComponent().standardizedFileURL.path + "/"
                return destination.isFileURL
                    && destination.standardizedFileURL.path.hasPrefix(root)
            }
            return destination.scheme == allowedURL.scheme
                && destination.host == allowedURL.host
                && destination.port == allowedURL.port
        }
    }
}

private extension Color {
    init?(pluginHex value: String) {
        let raw = value.trimmingCharacters(in: CharacterSet(charactersIn: "#"))
        guard raw.count == 6, let number = UInt64(raw, radix: 16) else { return nil }
        self.init(
            red: Double((number >> 16) & 0xff) / 255,
            green: Double((number >> 8) & 0xff) / 255,
            blue: Double(number & 0xff) / 255
        )
    }
}
