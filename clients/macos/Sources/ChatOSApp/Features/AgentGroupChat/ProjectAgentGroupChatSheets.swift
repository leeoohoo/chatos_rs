import ChatOSAgentRuntime
import ChatOSConnector
import ChatOSCore
import Foundation
import SwiftUI

struct EditLocalAgentSheet: View {
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var model: AppModel
    @ObservedObject var viewModel: AgentGroupChatViewModel
    let item: AgentGroupChatViewModel.MemberPresentation
    @State private var name: String
    @State private var avatarData: Data?
    @State private var rolePrompt: String
    @State private var modelConfigID: String
    @State private var thinkingLevel: String
    @State private var isSaving = false

    init(
        viewModel: AgentGroupChatViewModel,
        item: AgentGroupChatViewModel.MemberPresentation
    ) {
        self.viewModel = viewModel
        self.item = item
        let profile = item.profile
        _name = State(initialValue: profile?.draft.name ?? item.member.agentID)
        _avatarData = State(initialValue: profile?.draft.avatarData)
        _rolePrompt = State(initialValue: profile?.draft.rolePrompt ?? "")
        _modelConfigID = State(initialValue: profile?.draft.modelConfigID ?? "")
        _thinkingLevel = State(initialValue: profile?.draft.thinkingLevel ?? "")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("编辑 Agent").font(.title2).fontWeight(.semibold)
            Text("修改会同步到使用该 Agent 的其他会话。").foregroundStyle(.secondary)
            Form {
                AgentAvatarEditor(
                    avatarData: $avatarData,
                    agentName: name,
                    generatedImages: model.mediaStudio.history.flatMap(\.images)
                )
                TextField("名称", text: $name)
                TextField("角色 Prompt", text: $rolePrompt, axis: .vertical)
                    .lineLimit(4...8)
                AgentModelPicker(selection: $modelConfigID, models: viewModel.availableModels)
                Picker("思考等级", selection: $thinkingLevel) {
                    Text(defaultThinkingLabel).tag("")
                    ForEach(selectedModel?.thinkingLevels ?? [], id: \.self) { level in
                        Text(level).tag(level)
                    }
                    if selectedModel == nil, !thinkingLevel.isEmpty {
                        Text("\(thinkingLevel)（原配置）").tag(thinkingLevel)
                    }
                }
                .disabled(selectedModel?.supportsReasoning != true)
            }
            HStack {
                Spacer()
                Button("取消") { dismiss() }
                Button("保存") {
                    isSaving = true
                    Task {
                        let saved = await viewModel.updateAgentMembership(
                            agentID: item.member.agentID,
                            name: name,
                            avatarData: avatarData,
                            role: item.member.draft.role,
                            responsibility: item.member.draft.responsibility,
                            rolePrompt: rolePrompt,
                            modelConfigID: modelConfigID,
                            thinkingLevel: thinkingLevel
                        )
                        guard saved else {
                            isSaving = false
                            return
                        }
                        dismiss()
                        isSaving = false
                    }
                }
                .buttonStyle(.borderedProminent)
                .disabled(
                    isSaving || selectedModel == nil
                        || [name, rolePrompt, modelConfigID].contains {
                            $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                        }
                )
            }
        }
        .padding(24)
        .frame(width: 560)
        .onAppear { normalizeThinkingLevel() }
        .onChange(of: modelConfigID) { normalizeThinkingLevel() }
    }

    private var selectedModel: LocalAgentBuilderModelOption? {
        viewModel.availableModels.first(where: { $0.id == modelConfigID })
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
}

struct InviteExistingAgentSheet: View {
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var model: AppModel
    @ObservedObject var viewModel: AgentGroupChatViewModel
    @State private var selectedAgentID = ""
    @State private var isSaving = false
    @State private var page = 0
    @State private var pageSize = 10

    @State private var candidates: [LocalAgentProfile]?

    private var availableAgents: [LocalAgentProfile] {
        let memberIDs = Set(viewModel.members.map(\.agentID))
        return (candidates ?? []).filter { !memberIDs.contains($0.id) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("邀请 Agent")
                .font(.title2.weight(.semibold))
            Text("选择一个已有 Agent 加入当前群聊。同一个 Agent 可以加入多个群聊。")
                .font(.callout)
                .foregroundStyle(.secondary)

            if candidates == nil {
                ProgressView()
            } else if availableAgents.isEmpty {
                ContentUnavailableView(
                    "没有可邀请的 Agent",
                    systemImage: "person.crop.circle.badge.exclamationmark",
                    description: Text("所有已有 Agent 都已加入当前群聊，或尚未创建 Agent。")
                )
            } else {
                ScrollView {
                    LazyVStack(spacing: 8) {
                        ForEach(availableAgents.agentPage(index: page, size: pageSize)) { agent in
                            agentRow(agent)
                        }
                    }
                    .padding(1)
                }
                .frame(height: min(CGFloat(availableAgents.count) * 86, 360))
                AgentListPaginationBar(
                    totalCount: availableAgents.count,
                    page: $page,
                    pageSize: $pageSize
                )
            }

            HStack {
                Spacer()
                Button("取消") { dismiss() }
                Button("邀请") {
                    isSaving = true
                    Task {
                        if await viewModel.inviteAgent(agentID: selectedAgentID) { dismiss() }
                        isSaving = false
                    }
                }
                .buttonStyle(.borderedProminent)
                .disabled(isSaving || selectedAgentID.isEmpty || availableAgents.isEmpty)
            }
        }
        .padding(24)
        .frame(width: 620)
        .task {
            do {
                let store = try await viewModel.resolveStore()
                candidates = try await store.listAgents(ownerUserID: viewModel.ownerUserID)
                selectDefaultAgent()
            } catch {
                viewModel.errorMessage = error.localizedDescription
                dismiss()
            }
        }
    }

    private func agentRow(_ agent: LocalAgentProfile) -> some View {
        Button {
            selectedAgentID = agent.id
        } label: {
            HStack(spacing: 12) {
                Image(systemName: "person.crop.circle")
                    .font(.title2)
                    .foregroundStyle(agent.id == selectedAgentID ? Color.accentColor : .secondary)
                VStack(alignment: .leading, spacing: 4) {
                    Text(agent.draft.name).font(.headline)
                    Text(agent.draft.description.isEmpty ? modelName(agent.draft.modelConfigID) : agent.draft.description)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
                Spacer()
                if agent.id == selectedAgentID {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundStyle(.tint)
                }
            }
            .padding(12)
            .contentShape(Rectangle())
            .background(
                agent.id == selectedAgentID
                    ? Color.accentColor.opacity(0.10)
                    : Color.secondary.opacity(0.06),
                in: RoundedRectangle(cornerRadius: 10)
            )
            .overlay {
                RoundedRectangle(cornerRadius: 10)
                    .stroke(agent.id == selectedAgentID ? Color.accentColor : .clear, lineWidth: 1)
            }
        }
        .buttonStyle(.plain)
    }

    private func selectDefaultAgent() {
        guard selectedAgentID.isEmpty else { return }
        selectedAgentID = availableAgents.first?.id ?? ""
    }

    private func modelName(_ id: String) -> String {
        viewModel.availableModels.first(where: { $0.id == id })?.name ?? "已配置模型"
    }
}

struct CreateLocalAgentSheet: View {
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var model: AppModel
    @ObservedObject var viewModel: AgentGroupChatViewModel
    @State private var name = ""
    @State private var avatarData: Data?
    @State private var rolePrompt = ""
    @State private var modelConfigID = ""
    @State private var thinkingLevel = ""
    @State private var isSaving = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("创建Agent").font(.title2).fontWeight(.semibold)
            Form {
                AgentAvatarEditor(
                    avatarData: $avatarData,
                    agentName: name,
                    generatedImages: model.mediaStudio.history.flatMap(\.images)
                )
                TextField("名称", text: $name)
                TextField("角色 Prompt", text: $rolePrompt, axis: .vertical).lineLimit(4...8)
                if viewModel.availableModels.isEmpty {
                    Text("没有已启用且配置了密钥的模型")
                        .foregroundStyle(.secondary)
                } else {
                    Picker("模型", selection: $modelConfigID) {
                        ForEach(viewModel.availableModels) { model in
                            Text("\(model.name) · \(model.modelName)").tag(model.id)
                        }
                    }
                    Picker("思考等级", selection: $thinkingLevel) {
                        Text(defaultThinkingLabel).tag("")
                        ForEach(selectedModel?.thinkingLevels ?? [], id: \.self) { level in
                            Text(level).tag(level)
                        }
                    }
                    .disabled(selectedModel?.supportsReasoning != true)
                }
            }
            HStack {
                Spacer()
                Button("取消") { dismiss() }
                Button("创建并加入") {
                    isSaving = true
                    Task {
                        if await viewModel.createAgentAndJoin(
                            name: name,
                            avatarData: avatarData,
                            role: name,
                            responsibility: "",
                            rolePrompt: rolePrompt,
                            modelConfigID: modelConfigID,
                            thinkingLevel: thinkingLevel
                        ) { dismiss() }
                        isSaving = false
                    }
                }
                .buttonStyle(.borderedProminent)
                .disabled(
                    isSaving
                        || [name, rolePrompt, modelConfigID].contains {
                            $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                        }
                )
            }
        }
        .padding(24)
        .frame(width: 560)
        .onAppear {
            if modelConfigID.isEmpty {
                modelConfigID = viewModel.availableModels.first?.id ?? ""
            }
            normalizeThinkingLevel()
        }
        .onChange(of: modelConfigID) { normalizeThinkingLevel() }
    }

    private var selectedModel: LocalAgentBuilderModelOption? {
        viewModel.availableModels.first(where: { $0.id == modelConfigID })
    }

    private var defaultThinkingLabel: String {
        guard let configured = selectedModel?.defaultThinkingLevel,
              !configured.isEmpty else { return "跟随模型默认" }
        return "跟随模型默认（\(configured)）"
    }

    private func normalizeThinkingLevel() {
        thinkingLevel = LocalAgentThinkingLevelCatalog.normalized(
            thinkingLevel,
            allowedValues: selectedModel?.thinkingLevels ?? []
        ) ?? ""
    }
}
