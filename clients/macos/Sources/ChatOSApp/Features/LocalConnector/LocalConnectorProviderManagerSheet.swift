import ChatOSCore
import SwiftUI

struct LocalConnectorProviderManagerSheet: View {
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var appModel: AppModel
    @ObservedObject var viewModel: LocalConnectorControlCenterViewModel
    @State private var editingProvider: LocalConnectorModelProvider?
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
                providerList
            }
        }
        .frame(width: 660, height: isCreating || editingProvider != nil ? 370 : 520)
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
                Text(appModel.localized(
                    "只需地址和密钥。首次连接后自动总结，可能产生模型费用。",
                    english: "Enter the URL and key. Automatic summaries may incur model charges."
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
                    description: Text(appModel.localized(
                        "添加连接后会自动读取可用模型，密钥保存在本机钥匙串。",
                        english: "Add a connection to discover models. Keys stay in Keychain."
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
                Spacer()
                Button(appModel.localized("刷新模型", english: "Refresh Models"), systemImage: "arrow.triangle.2.circlepath") {
                    viewModel.refreshModelProvider(id: provider.id)
                }
                Button(appModel.localized("修改", english: "Edit"), systemImage: "pencil") { editingProvider = provider }
                Button(appModel.localized("删除", english: "Delete"), systemImage: "trash", role: .destructive) {
                    pendingDeletion = provider
                }
            }
            .disabled(viewModel.isPerformingAction)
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

}

private struct LocalConnectorProviderEditor: View {
    @EnvironmentObject private var appModel: AppModel
    var provider: LocalConnectorModelProvider?
    var disabled: Bool
    var onCancel: () -> Void
    var onSave: (LocalConnectorModelProviderDraft) -> Void

    @State private var name: String
    @State private var baseURL: String
    @State private var apiKey = ""
    @State private var clearAPIKey = false
    @State private var validationMessage: String?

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
        _baseURL = State(initialValue: provider?.baseURL ?? "")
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
                        editorRow(appModel.localized("名称（选填）", english: "Name (optional)")) {
                            TextField(URL(string: baseURL)?.host ?? "", text: $name)
                        }
                    }
                    .textFieldStyle(.roundedBorder)
                    .padding(.top, 8)
                    if provider?.hasAPIKey == true {
                        Toggle(appModel.localized(
                            "删除本机钥匙串中的 API Key", english: "Delete the key from Keychain"
                        ), isOn: $clearAPIKey)
                            .foregroundStyle(clearAPIKey ? .red : .secondary)
                            .padding(.top, 10)
                    }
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
        guard let url = URL(string: cleanBaseURL), url.scheme != nil, let host = url.host, !host.isEmpty else {
            validationMessage = appModel.localized("请填写有效的 Base URL。", english: "Enter a valid Base URL.")
            return
        }
        if let provider, provider.baseURL != cleanBaseURL && cleanAPIKey.isEmpty {
            validationMessage = appModel.localized(
                "更换地址时请重新输入 API Key。", english: "Enter the API key again when changing the URL."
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
            name: cleanName.isEmpty ? host : cleanName,
            baseURL: cleanBaseURL,
            apiKey: cleanAPIKey,
            clearAPIKey: clearAPIKey
        ))
    }
}
