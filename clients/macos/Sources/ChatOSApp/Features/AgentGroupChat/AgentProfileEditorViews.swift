import ChatOSAgentRuntime
import ChatOSConnector
import ChatOSCore
import Foundation
import SwiftUI

struct AgentProfileEditorSheet: View {
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var model: AppModel
    @ObservedObject var viewModel: AgentGroupChatWorkspaceViewModel
    let target: AgentProfileEditorTarget
    let onSaved: (LocalAgentProfile) -> Void

    @State private var name: String
    @State private var avatarData: Data?
    @State private var description: String
    @State private var rolePrompt: String
    @State private var modelConfigID: String
    @State private var thinkingLevel: String
    @State private var canManageStaff: Bool
    @State private var canAccessLocalProjects: Bool
    @State private var canReadWriteComputerFiles: Bool
    @State private var canReadNotes: Bool
    @State private var canWriteNotes: Bool
    @State private var heartbeatEnabled: Bool
    @State private var heartbeatIntervalSeconds: Int
    @State private var heartbeatPrompt: String

    init(
        viewModel: AgentGroupChatWorkspaceViewModel,
        target: AgentProfileEditorTarget,
        onSaved: @escaping (LocalAgentProfile) -> Void = { _ in }
    ) {
        self.viewModel = viewModel
        self.target = target
        self.onSaved = onSaved
        let profile: LocalAgentProfile?
        switch target {
        case .create:
            profile = nil
        case let .edit(value):
            profile = value
        }
        _name = State(initialValue: profile?.draft.name ?? "")
        _avatarData = State(initialValue: profile?.draft.avatarData)
        _description = State(initialValue: profile?.draft.description ?? "")
        _rolePrompt = State(initialValue: profile?.draft.rolePrompt
            ?? LocalAgentPromptCatalog.render(.agentDefaultRole, language: viewModel.promptLanguage))
        _modelConfigID = State(initialValue: profile?.draft.modelConfigID ?? "")
        _thinkingLevel = State(initialValue: profile?.draft.thinkingLevel ?? "")
        _canManageStaff = State(initialValue: profile.map {
            LocalAgentPermission.canManageStaff($0.draft.permissionIDs)
        } ?? false)
        _canAccessLocalProjects = State(initialValue: profile.map {
            LocalAgentPermission.canAccessLocalProjects($0.draft.permissionIDs)
        } ?? false)
        let grants = profile?.draft.permissionIDs ?? []
        _canReadWriteComputerFiles = State(initialValue: grants.contains(LocalAgentPermission.computerFileReadWrite))
        _canReadNotes = State(initialValue: grants.contains(LocalAgentPermission.privateNoteRead))
        _canWriteNotes = State(initialValue: grants.contains(LocalAgentPermission.privateNoteWrite))
        _heartbeatEnabled = State(initialValue: profile?.draft.heartbeatEnabled ?? false)
        _heartbeatIntervalSeconds = State(
            initialValue: profile?.draft.heartbeatIntervalSeconds ?? 900
        )
        _heartbeatPrompt = State(initialValue: profile?.draft.heartbeatPrompt ?? "")
    }

    private var existing: LocalAgentProfile? {
        guard case let .edit(profile) = target else { return nil }
        return profile
    }

    private var selectedModel: LocalAgentBuilderModelOption? {
        viewModel.availableModels.first(where: { $0.id == modelConfigID })
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Text(existing == nil ? "创建 Agent" : "编辑 Agent")
                    .font(.title2.weight(.semibold))
                Spacer()
            }

            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    editorField("头像") {
                        AgentAvatarEditor(
                            avatarData: $avatarData,
                            agentName: name,
                            generatedImages: model.mediaStudio.history.flatMap(\.images)
                        )
                    }
                    editorField("名称") {
                        TextField("Agent 名称", text: $name)
                            .textFieldStyle(.roundedBorder)
                    }
                    editorField("说明") {
                        TextField("Agent 负责什么", text: $description, axis: .vertical)
                            .lineLimit(2...4)
                            .textFieldStyle(.roundedBorder)
                    }
                    editorField("模型") {
                        AgentModelPicker(selection: $modelConfigID, models: viewModel.availableModels)
                        .labelsHidden()
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    editorField("思考等级") {
                        VStack(alignment: .leading, spacing: 5) {
                            Picker("", selection: $thinkingLevel) {
                                Text(defaultThinkingLabel).tag("")
                                ForEach(selectedModel?.thinkingLevels ?? [], id: \.self) { level in
                                    Text(level).tag(level)
                                }
                                if selectedModel == nil, !thinkingLevel.isEmpty {
                                    Text("\(thinkingLevel)（原配置）").tag(thinkingLevel)
                                }
                            }
                            .labelsHidden()
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .disabled(selectedModel?.supportsReasoning != true)
                            if selectedModel == nil {
                                Text("请先选择可用模型")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            } else if selectedModel?.supportsReasoning != true {
                                Text("当前模型未启用思考能力")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                    editorField("角色 Prompt") {
                        TextField("角色 Prompt", text: $rolePrompt, axis: .vertical)
                            .lineLimit(5...10)
                            .textFieldStyle(.roundedBorder)
                    }
                    Toggle("允许招募和解雇成员", isOn: $canManageStaff)
                    Toggle("允许查看项目并创建群聊", isOn: $canAccessLocalProjects)
                    Toggle("允许读写整台电脑的文件", isOn: $canReadWriteComputerFiles)
                    Toggle("允许私聊读取记事本", isOn: $canReadNotes)
                        .onChange(of: canReadNotes) { _, enabled in
                            if !enabled { canWriteNotes = false }
                        }
                    Toggle("允许私聊新建和修改笔记", isOn: $canWriteNotes)
                        .disabled(!canReadNotes)
                    Divider()
                    Toggle("主动巡检", isOn: $heartbeatEnabled)
                    if heartbeatEnabled {
                        editorField("巡检周期") {
                            Picker("", selection: $heartbeatIntervalSeconds) {
                                Text("每分钟").tag(60)
                                Text("每 5 分钟").tag(300)
                                Text("每 15 分钟").tag(900)
                                Text("每 30 分钟").tag(1_800)
                                Text("每小时").tag(3_600)
                            }
                            .labelsHidden()
                            .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        editorField("巡检要求") {
                            TextField(
                                "例如：检查阻塞、无人响应的任务和需要主动推进的工作",
                                text: $heartbeatPrompt,
                                axis: .vertical
                            )
                            .lineLimit(3...6)
                            .textFieldStyle(.roundedBorder)
                        }
                    }
                }
            }

            HStack {
                Spacer()
                Button("取消") { dismiss() }
                Button(existing == nil ? "创建" : "保存") {
                    Task {
                        if let profile = await viewModel.saveAgent(
                            existing: existing,
                            name: name,
                            avatarData: avatarData,
                            description: description,
                            rolePrompt: rolePrompt,
                            modelConfigID: modelConfigID,
                            thinkingLevel: thinkingLevel,
                            canManageStaff: canManageStaff,
                            canAccessLocalProjects: canAccessLocalProjects,
                            canReadWriteComputerFiles: canReadWriteComputerFiles,
                            canReadNotes: canReadNotes,
                            canWriteNotes: canWriteNotes,
                            heartbeatEnabled: heartbeatEnabled,
                            heartbeatIntervalSeconds: heartbeatIntervalSeconds,
                            heartbeatPrompt: heartbeatPrompt
                        ) {
                            onSaved(profile)
                            dismiss()
                        }
                    }
                }
                .buttonStyle(.borderedProminent)
                .disabled(
                    viewModel.isSavingAgent
                        || viewModel.modelCatalogStatus != .ready
                        || name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                        || rolePrompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                        || selectedModel == nil
                )
            }
        }
        .padding(24)
        .frame(width: 640)
        .frame(minHeight: 560)
        .onAppear {
            if modelConfigID.isEmpty {
                modelConfigID = viewModel.availableModels.first?.id ?? ""
            }
            normalizeThinkingLevel()
        }
        .onChange(of: modelConfigID) {
            normalizeThinkingLevel()
        }
    }

    private var defaultThinkingLabel: String {
        guard let configured = selectedModel?.defaultThinkingLevel,
              !configured.isEmpty else { return "跟随模型默认" }
        return "跟随模型默认（\(configured)）"
    }

    private func normalizeThinkingLevel() {
        guard let selectedModel else { return }
        thinkingLevel = LocalAgentThinkingLevelCatalog.normalized(
            thinkingLevel,
            allowedValues: selectedModel.thinkingLevels
        ) ?? ""
    }

    private func editorField<Content: View>(
        _ title: String,
        @ViewBuilder content: () -> Content
    ) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            Text(title).font(.subheadline.weight(.medium))
            content()
        }
    }
}

struct CreateGroupChatSheet: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var viewModel: AgentGroupChatWorkspaceViewModel
    let create: (String, [String]) async -> Bool
    @State private var selected: Set<String> = []
    @State private var name = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("创建群聊").font(.title2.weight(.semibold))
            TextField("群聊名称", text: $name)
            Text("选择成员，也可以建群后再邀请").foregroundStyle(.secondary)
            List(viewModel.agents.filter { $0.status == .active }) { agent in
                Toggle(agent.draft.name, isOn: Binding(
                    get: { selected.contains(agent.id) },
                    set: { if $0 { selected.insert(agent.id) } else { selected.remove(agent.id) } }
                ))
            }
            HStack {
                Spacer()
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("创建群聊") {
                    Task { if await create(name, selected.sorted()) { dismiss() } }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || name.count > 160)
            }
        }.padding(20).frame(width: 400, height: 390).disabled(viewModel.isCreating)
    }
}
