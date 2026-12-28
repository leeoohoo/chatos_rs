import ChatOSAgentRuntime
import ChatOSConnector
import ChatOSCore
import SwiftUI

extension ProjectAgentGroupChatView {
    private var pagedActiveMembers: [AgentGroupChatViewModel.MemberPresentation] {
        viewModel.activeMembers.agentPage(index: memberPage, size: memberPageSize)
    }

    var memberSidebar: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("群成员").appFont(.headline.weight(.semibold))
                    Text("点击成员即可 @")
                        .appFont(.caption2)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Text("\(viewModel.members.count)")
                    .appFont(.caption.weight(.semibold))
                    .foregroundStyle(AppPalette.ai)
                    .frame(minWidth: 24, minHeight: 24)
                    .background(AppPalette.aiSoft, in: Capsule())
            }
            if viewModel.activeMembers.isEmpty {
                Text("邀请成员开始聊天。")
                    .appFont(.caption)
                    .foregroundStyle(.secondary)
            }
            ForEach(pagedActiveMembers) { item in
                HStack(spacing: 8) {
                    Button {
                        viewModel.selectMention(agentID: item.member.agentID)
                        showMembers = false
                    } label: {
                        memberSummary(item)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .help("在消息中 @ 此成员")

                    Button {
                        editingMember = item
                        preparingMemberEditorAgentID = item.member.agentID
                        Task {
                            let isReady = await viewModel.prepareAgentEditor()
                            guard editingMember?.member.agentID == item.member.agentID else { return }
                            if isReady {
                                preparingMemberEditorAgentID = nil
                            } else {
                                editingMember = nil
                                preparingMemberEditorAgentID = nil
                            }
                        }
                    } label: {
                        if preparingMemberEditorAgentID == item.member.agentID {
                            ProgressView()
                                .controlSize(.small)
                                .frame(width: 24, height: 24)
                        } else {
                            Image(systemName: "slider.horizontal.3")
                                .frame(width: 24, height: 24)
                        }
                    }
                    .buttonStyle(.borderless)
                    .help("编辑 Agent")
                    .disabled(preparingMemberEditorAgentID == item.member.agentID)
                    .popover(
                        isPresented: memberEditorPresentation(for: item.member.agentID),
                        attachmentAnchor: .rect(.bounds),
                        arrowEdge: .trailing
                    ) {
                        if preparingMemberEditorAgentID == item.member.agentID {
                            ProgressView("正在准备 Agent 设置…")
                                .frame(width: 320, height: 160)
                        } else {
                            EditLocalAgentSheet(viewModel: viewModel, item: item)
                        }
                    }
                }
                .padding(10)
                .background(
                    AppPalette.surface,
                    in: RoundedRectangle(cornerRadius: 12)
                )
                .overlay {
                    RoundedRectangle(cornerRadius: 12)
                        .stroke(AppPalette.border.opacity(0.65), lineWidth: 1)
                }
            }
            if !viewModel.activeMembers.isEmpty {
                AgentListPaginationBar(
                    totalCount: viewModel.activeMembers.count,
                    page: $memberPage,
                    pageSize: $memberPageSize,
                    pageSizeOptions: [5, 10, 20],
                    compact: true
                )
            }
            Spacer()
            Button {
                showMembers = false
                showsAddExistingAgent = true
            } label: {
                Label("邀请 Agent", systemImage: "person.crop.circle.badge.plus")
            }
            .buttonStyle(.borderedProminent)
            .frame(maxWidth: .infinity)
            Button("创建新 Agent", systemImage: "plus") {
                showMembers = false
                Task { if await viewModel.prepareAgentEditor() { showsCreateAgent = true } }
            }
            .disabled(viewModel.isLoadingModels)
        }
        .padding(16)
        .background(AppPalette.surfaceSubtle)
    }

    private func memberSummary(_ item: AgentGroupChatViewModel.MemberPresentation) -> some View {
        HStack(alignment: .top, spacing: 10) {
            AgentAvatarView(
                name: item.profile?.draft.name ?? "A",
                data: item.profile?.draft.avatarData,
                size: AgentAvatarMetrics.message,
                cornerRadius: 20
            )

            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text(item.profile?.draft.name ?? item.member.agentID)
                        .appFont(.body.weight(.medium))
                    Spacer()
                    Circle()
                        .fill(AppPalette.terminalGreen)
                        .frame(width: 7, height: 7)
                        .help("可用")
                }
            }
        }
    }

    private func memberEditorPresentation(for agentID: String) -> Binding<Bool> {
        Binding(
            get: { editingMember?.member.agentID == agentID },
            set: { isPresented in
                guard !isPresented, editingMember?.member.agentID == agentID else { return }
                editingMember = nil
                preparingMemberEditorAgentID = nil
            }
        )
    }
}
