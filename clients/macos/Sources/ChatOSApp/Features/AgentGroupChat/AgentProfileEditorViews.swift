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
    @State private var canReadComputerFiles: Bool
    @State private var canUseLocalTerminal: Bool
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
        _canReadComputerFiles = State(initialValue: grants.contains(LocalAgentPermission.computerFileRead))
        _canUseLocalTerminal = State(initialValue: grants.contains(LocalAgentPermission.localTerminal))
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
                    Toggle(isOn: $canManageStaff) {
                        VStack(alignment: .leading, spacing: 3) {
                            Text("允许招募和解雇成员")
                                .font(.subheadline.weight(.medium))
                            Text("授权后，Agent 可直接创建、邀请、移出和归档其他 Agent，无需再次确认。归档会取消未完成的任务，并将该 Agent 移出所有团队。")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    Toggle(isOn: $canAccessLocalProjects) {
                        VStack(alignment: .leading, spacing: 3) {
                            Text("允许查看项目并创建团队")
                                .font(.subheadline.weight(.medium))
                            Text("授权后，Agent 可直接查看项目列表、为已有项目建群，或新建、导入项目并建群，无需再次确认。私聊选中项目后，仅能查看所选项目并为其建群。")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    Toggle(isOn: $canReadComputerFiles) {
                        VStack(alignment: .leading, spacing: 3) {
                            Text("允许私聊读取整台电脑的文件")
                                .font(.subheadline.weight(.medium))
                            Text("未关联项目时，可浏览本机和外接硬盘、查找文件并读取文本。关联项目后仅限所选项目。读取结果会发送给所选模型，访问范围受 macOS 权限限制。此授权不允许写入或删除。")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    Toggle(isOn: $canUseLocalTerminal) {
                        VStack(alignment: .leading, spacing: 3) {
                            Text("允许私聊使用本机终端")
                                .font(.subheadline.weight(.medium))
                            Text("未关联项目时，后台任务可执行本机命令，包括读取、修改和删除文件。命令遵循现有审批设置，结果会发送给模型。关联项目后按项目权限执行。")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    Toggle("允许私聊读取记事本", isOn: $canReadNotes)
                        .onChange(of: canReadNotes) { _, enabled in
                            if !enabled { canWriteNotes = false }
                        }
                    Toggle("允许私聊新建和修改笔记", isOn: $canWriteNotes)
                        .disabled(!canReadNotes)
                    Text("仅供此 Agent 在你发起的私聊中按要求使用。相关笔记会发送给所选模型。不能删除笔记。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Divider()
                    Toggle(isOn: $heartbeatEnabled) {
                        VStack(alignment: .leading, spacing: 3) {
                            Text("主动巡检")
                                .font(.subheadline.weight(.medium))
                            Text("按周期唤醒这个 Agent，依次检查它加入的全部团队和私聊；无事时不会发送消息。")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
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
                        Text("主动巡检会产生模型调用；通讯与任务执行分离，同一 Agent 的同类运行仍会串行。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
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
                            canReadComputerFiles: canReadComputerFiles,
                            canUseLocalTerminal: canUseLocalTerminal,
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

struct CreateAgentTeamSheet: View {
    @Environment(\.dismiss) private var dismiss
    let projects: [ResourceItem]
    @ObservedObject var viewModel: AgentGroupChatWorkspaceViewModel
    let create: (String, String, String, String?, String?) async -> Bool

    @State private var useTemplate = true
    @State private var modelID = ""
    @State private var selectedProjectID = ""
    @State private var managerID = ""
    @State private var name = ""
    @State private var goal = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("创建 Agent 团队")
                .font(.title2.weight(.semibold))
            Text("选择一个项目。只有主动创建团队的项目才会进入 Agent 群聊。")
                .font(.callout)
                .foregroundStyle(.secondary)

            Picker("绑定项目", selection: $selectedProjectID) {
                Text("请选择项目").tag("")
                ForEach(projects) { project in
                    Text(project.title).tag(project.id)
                }
            }

            Picker("创建方式", selection: $useTemplate) {
                Text("项目交付团队").tag(true)
                Text("手动组建").tag(false)
            }.pickerStyle(.segmented)
            if useTemplate {
                Text("新建项目经理、开发、文档、验收四位成员。经理负责分工，成员共用所选模型。默认关闭主动巡检，不授予额外插件或人员管理权限。")
                    .font(.callout)
                if viewModel.availableModels.isEmpty {
                    HStack {
                        Text("请先在设置中配置可用模型，或选择手动组建。")
                        Button("刷新模型") { Task { _ = await viewModel.refreshModelCatalog(reportErrors: true) } }
                    }
                } else {
                    AgentModelPicker(selection: $modelID, models: viewModel.availableModels)
                }
            } else if viewModel.agents.contains(where: { $0.status == .active }) {
                Picker("项目经理", selection: $managerID) {
                    Text("暂不指定").tag("")
                    ForEach(viewModel.agents.filter { $0.status == .active }) { agent in
                        Text(agent.draft.name).tag(agent.id)
                    }
                }
            }

            TextField("团队名称", text: $name)
            TextField("团队目标（可选）", text: $goal, axis: .vertical)
                .lineLimit(2...5)

            Text("团队创建后，可以手动创建 Agent，也可以让 Agent Builder 生成草案并由你确认。")
                .font(.caption)
                .foregroundStyle(.secondary)

            HStack {
                Spacer()
                Button("取消") { dismiss() }
                Button("创建团队") {
                    Task {
                        if await create(selectedProjectID, resolvedName, goal,
                                        useTemplate || managerID.isEmpty ? nil : managerID,
                                        useTemplate ? modelID : nil) {
                            dismiss()
                        }
                    }
                }
                .buttonStyle(.borderedProminent)
                .disabled(viewModel.isCreating || selectedProjectID.isEmpty ||
                          (useTemplate && !viewModel.availableModels.contains { $0.id == modelID }))
            }
        }
        .padding(24)
        .frame(width: 520)
        .task { await viewModel.loadModelCatalogIfNeeded() }
        .onChange(of: viewModel.availableModels, initial: true) { _, options in
            if !options.contains(where: { $0.id == modelID }) { modelID = options.first?.id ?? "" }
        }
        .onAppear {
            guard selectedProjectID.isEmpty else { return }
            selectedProjectID = projects.first?.id ?? ""
        }
    }

    private var resolvedName: String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty { return trimmed }
        let projectName = projects.first(where: { $0.id == selectedProjectID })?.title ?? "项目"
        return "\(projectName) Agent 团队"
    }
}
