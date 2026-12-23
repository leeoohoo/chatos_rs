import ChatOSConnector
import ChatOSCore
import SwiftUI
struct AgentDirectChatView: View {
    @EnvironmentObject private var model: AppModel
    @StateObject private var viewModel: AgentDirectChatViewModel
    @State private var showingVoice = false
    @State private var inspectingActivity: PetActivity?
    @State private var reviewingMemory = false
    @State private var choosingProjects = false
    private let ownerUserID: String
    private let directTasks: [LocalAgentDirectTaskActivity]

    init(
        ownerUserID: String,
        conversationID: String,
        service: NativeAgentGroupChatService,
        scheduler: LocalAgentGroupChatScheduler,
        builderService: LocalAgentBuilderService,
        projectsService: NativeLocalProjectsService,
        directTasks: [LocalAgentDirectTaskActivity] = []
    ) {
        self.ownerUserID = ownerUserID
        self.directTasks = directTasks.filter { $0.roomID == conversationID }
        _viewModel = StateObject(wrappedValue: AgentDirectChatViewModel(
            ownerUserID: ownerUserID,
            conversationID: conversationID,
            service: service,
            scheduler: scheduler,
            builderService: builderService,
            projectsService: projectsService
        ))
    }

    var body: some View {
        let placement = AgentDirectTaskPlacement(items: viewModel.timelineItems, tasks: directTasks)
        VStack(spacing: 0) {
            header
            if showingVoice, viewModel.isHumanDirect, let agent = viewModel.conversation?.defaultAgentID {
                Divider()
                AgentVoicePanel(chat: viewModel, agent: agent) { showingVoice = false }
                    .id(viewModel.conversationID + ":" + agent)
            }
            Divider()
            if !viewModel.hasCompletedInitialLoad {
                ProgressView("正在读取聊天记录…")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                transcript(placement)
            }
            let displayedMessageIDs = Set(viewModel.messages.map(\.id))
            ForEach(placement.unattached.filter { !$0.isTerminal && !displayedMessageIDs.contains($0.sourceMessageID) }) { task in
                AgentDirectTaskActivityCard(task: task)
                    .frame(maxWidth: 520)
                    .frame(maxWidth: .infinity, alignment: .trailing)
                    .padding(.horizontal, 18)
                    .padding(.vertical, 4)
            }
            if let errorMessage = viewModel.presentedErrorMessage {
                Divider()
                errorBanner(errorMessage)
            } else if viewModel.isRetryingHistory {
                Divider()
                HStack(spacing: 10) {
                    ProgressView().controlSize(.small)
                    Text("正在自动重试读取聊天历史")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                    Spacer()
                }
                .padding(.horizontal, 18)
                .padding(.vertical, 10)
            }
            if viewModel.isHumanDirect {
                Divider()
                composer
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .task { await viewModel.activate() }
        .task {
            if !viewModel.selectedProjectIDs.isEmpty { await viewModel.refreshProjectOptions() }
        }
        .sheet(item: $inspectingActivity) { activity in
            AgentDirectTaskProcessSheet(activity: activity)
        }
        .sheet(isPresented: $reviewingMemory) {
            if let agentID = viewModel.conversation?.defaultAgentID {
                AgentMemoryReviewSheet(tenantID: ownerUserID, agentID: agentID,
                                       projectID: DirectMemoryPartition.projectID(viewModel.selectedProjectIDs))
            }
        }
    }

    private func errorBanner(_ message: String) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.red)
            Text(message)
                .font(.callout)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
            Button {
                viewModel.dismissError()
            } label: {
                Image(systemName: "xmark")
            }
            .buttonStyle(.plain)
            .help("关闭错误提示")
            .accessibilityLabel("关闭错误提示")
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 10)
        .background(Color.red.opacity(0.08))
    }

    private var header: some View {
        HStack(spacing: 12) {
            if viewModel.isHumanDirect,
               let agentID = viewModel.conversation?.defaultAgentID,
               let agent = viewModel.profilesByID[agentID] {
                AgentAvatarView(
                    name: agent.draft.name,
                    data: agent.draft.avatarData,
                    size: AgentAvatarMetrics.header,
                    cornerRadius: 24
                )
            } else {
                Image(systemName: "person.2.wave.2.fill")
                    .font(.title2)
                    .foregroundStyle(Color.accentColor)
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(viewModel.title).font(.headline)
                Text(viewModel.isHumanDirect ? "私聊" : "Agent 之间的私聊")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            if viewModel.isHumanDirect, viewModel.conversation?.defaultAgentID != nil {
                Button("语音通话", systemImage: showingVoice ? "phone.down.fill" : "phone.fill") {
                    showingVoice.toggle()
                }
                .tint(showingVoice ? .red : .accentColor)
                .help("打开或关闭语音通话面板")
                Button("记忆", systemImage: "tray.full") { reviewingMemory = true }
                    .accessibilityLabel("查看和管理 Agent 记忆")
            }
            if viewModel.isRunningAgents {
                ProgressView().controlSize(.small)
            }
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 12)
    }

    private func transcript(_ placement: AgentDirectTaskPlacement) -> some View {
        AgentChatTimelineView(
            items: viewModel.timelineItems,
            isInitialContentReady: viewModel.isInitialTimelineReady,
            hasOlderItems: viewModel.hasOlderMessages,
            isLoadingOlderItems: viewModel.isLoadingOlderMessages,
            scrollToLatestRequest: viewModel.scrollToLatestRequest,
            rowState: .init(
                profiles: viewModel.agents,
                attachmentThumbnails: viewModel.attachmentThumbnailsByID,
                teams: viewModel.teams, actionIDs: viewModel.proposalActionIDs
            ),
            loadOlderItems: {
                guard let anchor = await viewModel.loadOlderMessages() else { return nil }
                return viewModel.timelineItems.first { $0.containsMessage(anchor) }?.id
            },
            rowContent: { item in
                Group {
                    switch item {
                    case let .task(updates):
                        let activity = placement.byMessage[updates.latest.id]
                        AgentDirectTaskUpdatesView(
                            updates: updates,
                            runStatus: activity?.isTerminal == false ? activity?.runStatus : nil,
                            inspect: activity?.activity.map { value in { inspectingActivity = value } }
                        )
                        .padding(.leading, AgentAvatarMetrics.message + 12)
                    case let .message(message):
                        VStack(alignment: .trailing, spacing: 8) {
                            messageRow(message)
                            ForEach(placement.unattached.filter { $0.sourceMessageID == message.id }) { task in
                                AgentDirectTaskActivityCard(task: task)
                                    .frame(maxWidth: 520)
                                    .padding(.trailing, AgentAvatarMetrics.message + 12)
                            }
                        }
                    case let .agentProposal(proposal):
                        agentProposalCard(proposal)
                    case let .teamProposal(proposal):
                        proposalCard(proposal)
                    case let .membershipProposal(proposal):
                        membershipProposalCard(proposal)
                    }
                }
            },
            emptyContent: {
                ContentUnavailableView {
                    Label("开始对话", systemImage: "bubble.left")
                }
            }
        )
    }

    private func messageRow(_ message: ProjectAgentMessage) -> some View {
        let isHuman = message.senderKind == .human
        let displayName = viewModel.displayName(for: message)
        return HStack(alignment: .top, spacing: 12) {
            if isHuman { Spacer(minLength: 80) }
            if !isHuman {
                AgentAvatarView(
                    name: displayName,
                    data: viewModel.profilesByID[message.senderID]?.draft.avatarData,
                    size: AgentAvatarMetrics.message,
                    cornerRadius: 20
                )
            }
            VStack(alignment: isHuman ? .trailing : .leading, spacing: 6) {
                HStack(spacing: 8) {
                    Text(displayName)
                        .font(.caption.weight(.medium))
                    Text(formattedMessageTime(message.createdAtUnixMs))
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                }
                .foregroundStyle(.secondary)
                if let projects = message.selectedProjects, !projects.isEmpty {
                    Label(projects.map(\.name).joined(separator: "、"), systemImage: "folder")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
                if !message.content.isEmpty {
                    MarkdownDocumentView(
                        markdown: message.content,
                        allowsTextSelection: true,
                        widthBehavior: .fitContent
                    )
                        .projectFileLinks(projectIDs: message.selectedProjects?.map(\.id) ?? [])
                        .padding(.horizontal, 14)
                        .padding(.vertical, 12)
                        .background(messageBubbleBackground(isHuman: isHuman))
                        .overlay {
                            RoundedRectangle(cornerRadius: 13)
                                .stroke(
                                    isHuman
                                        ? Color.accentColor.opacity(0.22)
                                        : Color.primary.opacity(0.07),
                                    lineWidth: 1
                                )
                        }
                }
                if !message.attachmentItems.isEmpty {
                    AgentMessageAttachmentChips(
                        ownerUserID: message.ownerUserID,
                        roomID: message.roomID,
                        messageID: message.id,
                        creatorName: displayName,
                        attachments: message.attachmentItems,
                        thumbnailsByID: viewModel.attachmentThumbnailsByID,
                        service: model.agentGroupChatService
                    )
                }
            }
            .frame(maxWidth: 900, alignment: isHuman ? .trailing : .leading)
            if isHuman {
                AgentAvatarView(
                    name: "你",
                    data: nil,
                    size: AgentAvatarMetrics.message,
                    cornerRadius: 20
                )
            }
            if !isHuman { Spacer(minLength: 80) }
        }
        .frame(maxWidth: .infinity)
    }

    private func messageBubbleBackground(isHuman: Bool) -> AnyShapeStyle {
        isHuman
            ? AnyShapeStyle(Color.accentColor.opacity(0.11))
            : AnyShapeStyle(Color(nsColor: .controlBackgroundColor))
    }

    private func formattedMessageTime(_ unixMs: Int64) -> String {
        Date(timeIntervalSince1970: TimeInterval(unixMs) / 1_000)
            .formatted(date: .omitted, time: .shortened)
    }

    private func proposalCard(_ proposal: LocalAgentTeamCreationProposal) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Label(
                proposal.draft.importedProjectDraft == nil ? "创建团队" : "导入目录并创建团队",
                systemImage: "person.3.sequence.fill"
            )
                .font(.headline)
            Text(proposal.draft.teamName)
            if let importedDraft = proposal.draft.importedProjectDraft,
               let absolutePath = proposal.draft.importedProjectAbsolutePath {
                Text("项目：\(importedDraft.name)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Text("目录：\(absolutePath)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                Text("只注册这个现有目录，不会创建、移动、复制或链接目录。")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            if !proposal.draft.teamGoal.isEmpty {
                Text(proposal.draft.teamGoal).font(.caption).foregroundStyle(.secondary)
            }
            HStack {
                Button("拒绝", role: .destructive) {
                    Task { await viewModel.rejectTeamProposal(proposal) }
                }
                Button(
                    proposal.draft.existingProjectID == nil
                        ? "确认创建项目和团队"
                        : "确认创建团队"
                ) {
                    Task {
                        if let project = await viewModel.approveTeamProposal(proposal) {
                            model.registerCreatedProject(project)
                        }
                    }
                }
                .buttonStyle(.borderedProminent)
            }
            .disabled(viewModel.proposalActionIDs.contains(proposal.id))
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.accentColor.opacity(0.08), in: RoundedRectangle(cornerRadius: 12))
    }

    private func membershipProposalCard(
        _ proposal: LocalAgentMembershipProposal
    ) -> some View {
        let agentName = viewModel.profilesByID[proposal.draft.targetAgentID]?.draft.name
            ?? "Agent"
        let teamName = viewModel.teamsByID[proposal.draft.targetTeamRoomID]?.draft.name
            ?? "项目团队"
        return VStack(alignment: .leading, spacing: 8) {
            Label("邀请现有 Agent", systemImage: "person.crop.circle.badge.plus")
                .font(.headline)
            Text("\(agentName) → \(teamName)")
            Text("职责：\(proposal.draft.role)")
                .font(.caption)
                .foregroundStyle(.secondary)
            if !proposal.draft.responsibility.isEmpty {
                Text(proposal.draft.responsibility)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            HStack {
                Button("拒绝", role: .destructive) {
                    Task { await viewModel.rejectMembershipProposal(proposal) }
                }
                Button("确认加入团队") {
                    Task { await viewModel.approveMembershipProposal(proposal) }
                }
                .buttonStyle(.borderedProminent)
            }
            .disabled(viewModel.proposalActionIDs.contains(proposal.id))
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.accentColor.opacity(0.08), in: RoundedRectangle(cornerRadius: 12))
    }

    private func agentProposalCard(_ proposal: LocalAgentCreationProposal) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Label("创建 Agent", systemImage: "person.badge.plus")
                .font(.headline)
            Text("\(proposal.draft.name) · \(proposal.draft.role)")
            Text("思考等级：\(proposal.draft.thinkingLevel ?? "跟随模型默认")")
                .font(.caption)
                .foregroundStyle(.secondary)
            if !proposal.draft.responsibility.isEmpty {
                Text(proposal.draft.responsibility).font(.caption).foregroundStyle(.secondary)
            }
            HStack {
                Button("拒绝", role: .destructive) {
                    Task { await viewModel.rejectAgentProposal(proposal) }
                }
                Button("确认创建") {
                    Task { await viewModel.approveAgentProposal(proposal) }
                }
                .buttonStyle(.borderedProminent)
            }
            .disabled(viewModel.proposalActionIDs.contains(proposal.id))
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.accentColor.opacity(0.08), in: RoundedRectangle(cornerRadius: 12))
    }

    private var projectPicker: some View {
        let names = viewModel.selectedProjectNames.joined(separator: "、")
        let grants = viewModel.conversation?.defaultAgentID
            .flatMap { viewModel.profilesByID[$0] }?.draft.permissionIDs ?? []
        let computerRead = grants.contains(LocalAgentPermission.computerFileRead)
        let terminal = grants.contains(LocalAgentPermission.localTerminal)
        let title = if viewModel.selectedProjectIDs.isEmpty {
            if terminal {
                String(localized: "关联项目 · 本机终端")
            } else {
                computerRead ? String(localized: "关联项目 · 整机只读") : String(localized: "关联项目")
            }
        } else if names.isEmpty {
            String(localized: "已选项目")
        } else {
            names
        }
        return Button {
            choosingProjects.toggle()
        } label: {
            Label(title, systemImage: "folder")
                .lineLimit(1)
                .frame(maxWidth: 150, alignment: .leading)
        }
        .help(title)
        .popover(isPresented: $choosingProjects, arrowEdge: .bottom) {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text("为接下来的消息选择项目").font(.headline)
                    Spacer()
                    Button("清空") { viewModel.clearProjectSelection() }
                        .disabled(viewModel.selectedProjectIDs.isEmpty)
                }
                Group {
                    if terminal {
                        Text("未关联项目时，后台任务可使用本机终端。选中项目后，任务绑定所选项目。清空后恢复本机授权。")
                    } else if computerRead {
                        Text("未关联项目时可读取整机文件。选中项目后，文件、项目列表和团队任务仅限所选项目。清空后恢复整机只读。")
                    } else {
                        Text("选中后，项目列表、文件和团队任务仅限所选项目。清空后恢复原有授权范围。")
                    }
                }
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                Group {
                    if viewModel.availableProjects.isEmpty {
                        Text("没有可选项目").foregroundStyle(.secondary)
                    } else {
                        ScrollView {
                            VStack(alignment: .leading, spacing: 8) {
                                ForEach(viewModel.availableProjects) { project in
                                    Toggle(
                                        project.draft.name,
                                        isOn: Binding(
                                            get: { viewModel.selectedProjectIDs.contains(project.id) },
                                            set: { _ in viewModel.toggleSelectedProject(project.id) }
                                        )
                                    )
                                }
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                }
                // Keep the popover tall enough when projects arrive after it opens.
                .frame(height: 260, alignment: .topLeading)
            }
            .padding(14)
            .frame(width: 300)
            .task { await viewModel.refreshProjectOptions() }
        }
    }

    private var composer: some View {
        AgentChatComposerView(
            state: viewModel.composerState,
            isSending: viewModel.isSending,
            placeholder: "输入消息，或粘贴图片、文档和长文本…",
            mentionCandidates: [],
            onMentionSelected: { _ in },
            onSend: { Task { await viewModel.sendMessage() } },
            leadingControl: { projectPicker }
        )
        .padding(14)
    }
}
