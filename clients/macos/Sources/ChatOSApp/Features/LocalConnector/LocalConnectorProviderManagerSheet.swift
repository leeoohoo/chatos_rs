import ChatOSCore
import SwiftUI

struct LocalConnectorProviderManagerSheet: View {
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var appModel: AppModel
    @ObservedObject var viewModel: LocalConnectorControlCenterViewModel
    @State private var editingProvider: LocalConnectorModelProvider?
    @AppStorage("ChatOSDeviceMemory") private var nextDeviceMode = DeviceMemoryMode.next
    @State private var isCreating = false
    @State private var pendingDeletion: LocalConnectorModelProvider?

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            if isCreating || editingProvider != nil {
                LocalConnectorProviderEditor(
                    provider: editingProvider,
                    disabled: viewModel.isPerformingAction,
                    onCancel: closeEditor,
                    onSave: save
                )
            } else {
                if ProcessInfo.processInfo.environment["CHATOS_MEMORY_LOCAL"] != "1" {
                    Toggle(appModel.localized(
                        "下次启动使用本机记忆和本机密钥（独立会话库）",
                        english: "Use device memory and local keys on next launch (separate history)"
                    ), isOn: $nextDeviceMode).padding(.top, 12)
                    if nextDeviceMode != DeviceMemoryMode.enabled {
                        Text(appModel.localized(
                            "请完全退出并重启后再配置模型。当前模式尚未改变。",
                            english: "Quit and reopen before configuring models. The current mode is unchanged."
                        )).foregroundStyle(.orange).padding(.top, 6)
                    }
                }
                providerList
            }
        }
        .frame(minWidth: 720, minHeight: 560)
        .confirmationDialog(
            appModel.localized("删除供应商？", english: "Delete provider?"),
            isPresented: Binding(
                get: { pendingDeletion != nil },
                set: { if !$0 { pendingDeletion = nil } }
            ),
            presenting: pendingDeletion
        ) { provider in
            Button(appModel.localized(
                "删除 \(provider.name)",
                english: "Delete \(provider.name)"
            ), role: .destructive) {
                viewModel.deleteModelProvider(id: provider.id)
                pendingDeletion = nil
            }
        } message: { provider in
            Text(appModel.localized(
                "这会同时删除由 \(provider.name) 导入的模型配置。",
                english: "This also deletes model configurations imported from \(provider.name)."
            ))
        }
    }

    private var modeChangePending: Bool {
        ProcessInfo.processInfo.environment["CHATOS_MEMORY_LOCAL"] != "1" && nextDeviceMode != DeviceMemoryMode.enabled
    }

    private var header: some View {
        HStack(spacing: 12) {
            if isCreating || editingProvider != nil {
                Button(appModel.localized("返回", english: "Back"), systemImage: "chevron.left", action: closeEditor)
                    .labelStyle(.iconOnly)
            }
            VStack(alignment: .leading, spacing: 3) {
                Text(isCreating
                     ? appModel.localized("添加供应商", english: "Add Provider")
                     : editingProvider == nil
                        ? appModel.localized("模型供应商", english: "Model Providers")
                        : appModel.localized("修改供应商", english: "Edit Provider"))
                    .appFont(.title2.weight(.semibold))
                Text(DeviceMemoryMode.enabled ? appModel.localized(
                    "本机模式 · 只需地址和密钥。首次连接后自动总结，可能产生模型费用。", english: "Device mode. Enter the URL and key. Automatic summaries may incur model charges."
                ) : isCreating || editingProvider != nil
                     ? appModel.localized(
                        "旧模式会将 API Key 保存到服务器。仅在本机使用请先切换到本机模式。",
                        english: "Legacy mode saves API keys on the server. Switch to device mode for local storage."
                     )
                     : appModel.localized(
                        "供应商负责凭据、Base URL 和模型目录同步。",
                        english: "Providers manage credentials, Base URLs, and model catalog sync."
                     ))
                    .appFont(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            if viewModel.isPerformingAction { ProgressView().controlSize(.small) }
            if !isCreating && editingProvider == nil {
                Button(appModel.localized("添加供应商", english: "Add Provider"), systemImage: "plus") {
                    isCreating = true
                }
                    .disabled(modeChangePending)
                    .buttonStyle(.borderedProminent)
            }
            Button(appModel.localized("关闭", english: "Close"), systemImage: "xmark", action: dismiss.callAsFunction)
                .labelStyle(.iconOnly)
        }
        .padding(20)
    }

    private var providerList: some View {
        Group {
            if viewModel.modelProviders.isEmpty {
                ContentUnavailableView(
                    appModel.localized("还没有模型供应商", english: "No model providers yet"),
                    systemImage: "server.rack",
                    description: Text(DeviceMemoryMode.enabled ? appModel.localized(
                        "添加连接后会自动读取可用模型，密钥保存在本机钥匙串。",
                        english: "Add a connection to discover models. Keys stay in Keychain."
                    ) : appModel.localized(
                        "添加供应商后，刷新目录即可导入可用模型。",
                        english: "Add a provider, then refresh its catalog to import available models."
                    ))
                )
            } else {
                ScrollView {
                    LazyVStack(spacing: 10) {
                        ForEach(viewModel.modelProviders) { provider in
                            providerRow(provider)
                        }
                    }
                    .padding(20)
                }
            }
        }
    }

    private func providerRow(_ provider: LocalConnectorModelProvider) -> some View {
        VStack(alignment: .leading, spacing: 11) {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: "server.rack")
                    .foregroundStyle(provider.enabled ? Color.accentColor : .secondary)
                    .frame(width: 38, height: 38)
                    .background(.tint.opacity(0.09), in: RoundedRectangle(cornerRadius: 10))
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 8) {
                        Text(provider.name).appFont(.headline)
                        statusBadge(
                            provider.enabled
                                ? appModel.localized("已启用", english: "Enabled")
                                : appModel.localized("已停用", english: "Disabled"),
                            color: provider.enabled ? .green : .secondary
                        )
                        statusBadge(
                            provider.hasAPIKey
                                ? appModel.localized("凭据已保存", english: "Credentials saved")
                                : appModel.localized("缺少凭据", english: "Missing credentials"),
                            color: provider.hasAPIKey ? .green : .orange
                        )
                    }
                    Text(appModel.localized(
                        "\(provider.provider) · Prompt 模板：\(provider.promptVendor)",
                        english: "\(provider.provider) · Prompt: \(provider.promptVendor)"
                    ))
                        .appFont(.caption)
                        .foregroundStyle(.secondary)
                    Text(provider.baseURL)
                        .appFont(.caption.monospaced())
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                }
                Spacer()
                Text(appModel.localized(
                    "\(provider.importedModelCount) 个模型",
                    english: "\(provider.importedModelCount) models"
                ))
                    .appFont(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            if let error = provider.lastSyncError, !error.isEmpty {
                Label(error, systemImage: "exclamationmark.triangle.fill")
                    .appFont(.caption)
                    .foregroundStyle(.orange)
                    .textSelection(.enabled)
            }
            HStack {
                capabilityBadge(appModel.localized("图片", english: "Images"), enabled: provider.supportsImages)
                capabilityBadge(appModel.localized("推理", english: "Reasoning"), enabled: provider.supportsReasoning)
                Spacer()
                Button(appModel.localized("刷新模型", english: "Refresh Models"), systemImage: "arrow.triangle.2.circlepath") {
                    viewModel.refreshModelProvider(id: provider.id)
                }
                Button(appModel.localized("修改", english: "Edit"), systemImage: "pencil") { editingProvider = provider }
                Button(appModel.localized("删除", english: "Delete"), systemImage: "trash", role: .destructive) {
                    pendingDeletion = provider
                }
            }
            .disabled(viewModel.isPerformingAction || modeChangePending)
        }
        .padding(15)
        .background(.background, in: RoundedRectangle(cornerRadius: 13))
        .overlay { RoundedRectangle(cornerRadius: 13).stroke(.separator.opacity(0.65)) }
    }

    private func save(_ draft: LocalConnectorModelProviderDraft) {
        if let editingProvider {
            viewModel.updateModelProvider(id: editingProvider.id, draft: draft)
        } else {
            viewModel.createModelProvider(draft)
        }
        closeEditor()
    }

    private func closeEditor() {
        editingProvider = nil
        isCreating = false
    }

    private func statusBadge(_ title: String, color: Color) -> some View {
        Text(title)
            .appFont(.caption2.weight(.medium))
            .foregroundStyle(color)
            .padding(.horizontal, 7)
            .padding(.vertical, 3)
            .background(color.opacity(0.1), in: Capsule())
    }

    private func capabilityBadge(_ title: String, enabled: Bool) -> some View {
        Label(title, systemImage: enabled ? "checkmark.circle.fill" : "circle")
            .appFont(.caption2)
            .foregroundStyle(enabled ? .secondary : .tertiary)
    }
}

private struct LocalConnectorProviderEditor: View {
    @EnvironmentObject private var appModel: AppModel
    var provider: LocalConnectorModelProvider?
    var disabled: Bool
    var onCancel: () -> Void
    var onSave: (LocalConnectorModelProviderDraft) -> Void

    @State private var name: String
    @State private var connection: String
    @State private var promptVendor: String
    @State private var baseURL: String
    @State private var apiKey = ""
    @State private var clearAPIKey = false
    @State private var enabled: Bool
    @State private var supportsImages: Bool
    @State private var supportsReasoning: Bool
    @State private var validationMessage: String?

    private let promptVendorOptions = ["gpt", "deepseek", "kimi", "glm"]

    init(
        provider: LocalConnectorModelProvider?,
        disabled: Bool,
        onCancel: @escaping () -> Void,
        onSave: @escaping (LocalConnectorModelProviderDraft) -> Void
    ) {
        self.provider = provider
        self.disabled = disabled
        self.onCancel = onCancel
        self.onSave = onSave
        _name = State(initialValue: provider?.name ?? "")
        _connection = State(initialValue: provider?.provider ?? (DeviceMemoryMode.enabled ? "auto" : "responses_compatible"))
        _promptVendor = State(initialValue: provider?.promptVendor ?? "gpt")
        _baseURL = State(initialValue: provider?.baseURL ?? "")
        _enabled = State(initialValue: provider?.enabled ?? true)
        _supportsImages = State(initialValue: provider?.supportsImages ?? false)
        _supportsReasoning = State(initialValue: provider?.supportsReasoning ?? false)
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                if let validationMessage {
                    Label(validationMessage, systemImage: "exclamationmark.triangle.fill")
                        .appFont(.callout)
                        .foregroundStyle(.orange)
                }
                GroupBox(appModel.localized("连接信息", english: "Connection")) {
                    Grid(alignment: .leading, horizontalSpacing: 14, verticalSpacing: 14) {
                        editorRow("Base URL") {
                            TextField("https://api.example.com/v1", text: $baseURL)
                        }
                        editorRow("API Key") {
                            SecureField(
                                provider == nil
                                    ? appModel.localized("必填", english: "Required")
                                    : appModel.localized("留空则保留现有密钥", english: "Leave blank to keep the existing key"),
                                text: $apiKey
                            )
                                .disabled(clearAPIKey)
                        }
                    }
                    .textFieldStyle(.roundedBorder)
                    .padding(.top, 8)
                    if provider?.hasAPIKey == true {
                        Toggle(DeviceMemoryMode.enabled
                            ? appModel.localized("删除本机钥匙串中的 API Key", english: "Delete the key from Keychain")
                            : appModel.localized(
                            "删除服务器中已保存的 API Key",
                            english: "Delete the API key saved on the server"
                        ), isOn: $clearAPIKey)
                            .foregroundStyle(clearAPIKey ? .red : .secondary)
                            .padding(.top, 10)
                    }
                }

                if DeviceMemoryMode.enabled {
                    DisclosureGroup(appModel.localized("高级设置", english: "Advanced settings")) {
                        providerOptions
                    }
                } else {
                    providerOptions
                }

                HStack {
                    Spacer()
                    Button(appModel.localized("取消", english: "Cancel"), action: onCancel)
                    Button(
                        provider == nil
                            ? appModel.localized("添加供应商", english: "Add Provider")
                            : appModel.localized("保存修改", english: "Save Changes"),
                        action: submit
                    )
                        .buttonStyle(.borderedProminent)
                        .disabled(disabled)
                }
            }
            .padding(20)
        }
    }

    @ViewBuilder private var providerOptions: some View {
        Grid(alignment: .leading, horizontalSpacing: 14, verticalSpacing: 14) {
            editorRow(DeviceMemoryMode.enabled ? appModel.localized("名称（选填）", english: "Name (optional)") : appModel.localized("名称", english: "Name")) {
                TextField(appModel.localized("例如：OpenAI Production", english: "For example: OpenAI Production"), text: $name)
            }
            editorRow(appModel.localized("协议与压缩", english: "Connection")) {
                let local = appModel.localized("ChatOS 压缩", english: "ChatOS compaction")
                let remote = appModel.localized("上游压缩", english: "Upstream compaction")
                Picker("Protocol", selection: $connection) {
                    if DeviceMemoryMode.enabled {
                        Text(appModel.localized("自动", english: "Automatic")).tag("auto")
                    }
                    Text("Responses · \(local)").tag("responses_compatible")
                    Text("Chat Completions · \(local)").tag("chat_compatible")
                    Text("Claude Messages · \(local)").tag("anthropic_messages")
                    Text("Gemini GenerateContent · \(local)").tag("gemini_generate_content")
                    Text("DeepSeek Responses · \(local)").tag("deepseek_responses")
                    Text("DeepSeek Chat · \(local)").tag("deepseek_chat")
                    Text("Kimi Chat · \(local)").tag("kimi_chat")
                    Text("GLM Chat · \(local)").tag("glm_chat")
                    Text("OpenAI Responses · \(remote)").tag("openai_responses")
                    Text("New API · \(remote)").tag("gpt")
                    if let key = provider?.provider, ["deepseek", "kimi", "glm", "openai_compatible"].contains(key) {
                        Text(key).tag(key)
                    }
                }
                .labelsHidden()
            }
            editorRow(appModel.localized("Prompt 模板", english: "Prompt template")) {
                Picker(appModel.localized("Prompt 模板", english: "Prompt template"), selection: $promptVendor) {
                    ForEach(promptVendorOptions, id: \.self, content: Text.init)
                }
                .labelsHidden()
            }
        }
        .textFieldStyle(.roundedBorder)
        .padding(.top, 8)
        Text(appModel.localized(
            "仅在端点支持 context_management 时选上游压缩。ChatOS 压缩会调用当前模型总结较早的消息，可能产生额外费用。",
            english: "Only use upstream compaction if the endpoint supports context_management. ChatOS compaction calls the selected model to summarize older messages and may cost extra."
        ))
        .appFont(.caption)
        .foregroundStyle(.secondary)
        .fixedSize(horizontal: false, vertical: true)
        .padding(.top, 8)
        GroupBox(appModel.localized("能力与状态", english: "Capabilities & Status")) {
            VStack(alignment: .leading, spacing: 12) {
                Toggle(appModel.localized("启用这个供应商", english: "Enable this provider"), isOn: $enabled)
                Toggle(appModel.localized("支持图片输入", english: "Supports image input"), isOn: $supportsImages)
                Toggle(appModel.localized("支持推理模型", english: "Supports reasoning models"), isOn: $supportsReasoning)
            }
            .padding(.top, 8)
        }
    }

    private func editorRow<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        GridRow {
            Text(title)
                .appFont(.callout)
                .foregroundStyle(.secondary)
                .frame(width: 110, alignment: .trailing)
            content()
                .frame(maxWidth: .infinity)
        }
    }

    private func submit() {
        let cleanName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanBaseURL = baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanAPIKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard DeviceMemoryMode.enabled || !cleanName.isEmpty, URL(string: cleanBaseURL)?.scheme != nil else {
            validationMessage = DeviceMemoryMode.enabled ? appModel.localized("请填写有效的 Base URL。", english: "Enter a valid Base URL.") : appModel.localized(
                "请填写供应商名称和有效的 Base URL。",
                english: "Enter a provider name and a valid Base URL."
            )
            return
        }
        if provider == nil && cleanAPIKey.isEmpty {
            validationMessage = appModel.localized(
                "新增供应商时必须填写 API Key。",
                english: "An API key is required when adding a provider."
            )
            return
        }
        validationMessage = nil
        onSave(.init(
            name: cleanName.isEmpty ? (URL(string: cleanBaseURL)?.host ?? cleanBaseURL) : cleanName,
            promptVendor: promptVendor,
            baseURL: cleanBaseURL,
            apiKey: cleanAPIKey,
            provider: connection,
            clearAPIKey: clearAPIKey,
            enabled: enabled,
            supportsImages: supportsImages,
            supportsReasoning: supportsReasoning
        ))
    }
}
