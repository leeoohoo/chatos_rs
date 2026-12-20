import ChatOSAgentRuntime
import ChatOSConnector
import ChatOSCore
import SwiftUI

enum AgentTeamSection: String, CaseIterable, Identifiable {
    case overview = "总览"
    case chat = "聊天"
    case tasks = "任务"
    case delivery = "交付中心"
    case assets = "共享资产"
    case runs = "运行"

    var id: String { rawValue }
}

struct ProjectAgentGroupChatView: View {
    private struct MemorySelection: Identifiable { let id: String }
    @EnvironmentObject var model: AppModel
    @StateObject var viewModel: AgentGroupChatViewModel
    @State private var showsCreateRoom = false
    @State var showsCreateAgent = false
    @State var showsAddExistingAgent = false
    @State var showsAgentBuilder = false
    @State private var showsStopAllConfirmation = false
    @State private var memorySelection: MemorySelection?
    @State var editingMember: AgentGroupChatViewModel.MemberPresentation?
    @State var preparingMemberEditorAgentID: String?
    @State var selectedSection: AgentTeamSection = .overview
    @State var selectedRunAgentID: String?
    @State private var editingAsset: LocalAgentTeamAsset?
    @State private var historyAsset: LocalAgentTeamAsset?
    @State private var inspectingRun: LocalAgentGroupChatRun?
    @State private var focusedTodoID: String?
    @State private var showsAssetEditor = false
    @State var memberPage = 0
    @State var memberPageSize = 10
    @State private var creationProposalPage = 0
    @State private var removalProposalPage = 0
    @State private var membershipProposalPage = 0
    @State private var teamProposalPage = 0
    @State private var proposalPageSize = 5

    init(
        projectID: String,
        ownerUserID: String,
        service: NativeAgentGroupChatService,
        scheduler: LocalAgentGroupChatScheduler,
        builderService: LocalAgentBuilderService,
        projectsService: NativeLocalProjectsService,
        focusedTodoID: String? = nil
    ) {
        _viewModel = StateObject(
            wrappedValue: AgentGroupChatViewModel(
                projectID: projectID,
                ownerUserID: ownerUserID,
                service: service,
                scheduler: scheduler,
                builderService: builderService,
                projectsService: projectsService
            )
        )
        _selectedSection = State(initialValue: focusedTodoID == nil ? .overview : .tasks)
        _focusedTodoID = State(initialValue: focusedTodoID)
    }

    var body: some View {
        Group {
            if viewModel.isLoading, viewModel.room == nil {
                ProgressView("正在读取Agent 群聊…")
            } else if viewModel.room == nil {
                emptyRoom
            } else {
                roomContent
            }
        }
        .task { await viewModel.activate() }
        .onChange(of: selectedSection) { _, section in
            guard section == .runs else { return }
            Task { await viewModel.loadRunHistory() }
        }
        .sheet(isPresented: $showsCreateRoom) {
            CreateAgentRoomSheet(viewModel: viewModel)
        }
        .sheet(item: $memorySelection) { selected in
            AgentMemoryReviewSheet(
                tenantID: viewModel.ownerUserID, agentID: selected.id, projectID: viewModel.projectID
            )
        }
        .sheet(isPresented: $showsCreateAgent) {
            CreateLocalAgentSheet(viewModel: viewModel)
        }
        .sheet(isPresented: $showsAddExistingAgent) {
            InviteExistingAgentSheet(viewModel: viewModel)
        }
        .sheet(isPresented: $showsAgentBuilder) {
            LocalAgentBuilderSheet(viewModel: viewModel)
        }
        .sheet(isPresented: $showsAssetEditor) {
            TeamAssetEditorSheet(viewModel: viewModel, asset: editingAsset)
        }
        .sheet(item: $historyAsset) { asset in
            TeamAssetHistorySheet(viewModel: viewModel, asset: asset)
        }
        .sheet(item: $inspectingRun) { run in
            TeamRunInspectorSheet(
                run: run,
                delivery: viewModel.recentRunDeliveries[run.id],
                agentName: viewModel.profilesByID[run.context.agentID]?.draft.name ?? "Agent",
                isActionPending: viewModel.recentRunDeliveries[run.id].map {
                    viewModel.runActionDeliveryIDs.contains($0.id)
                } ?? false,
                onRecovery: [.needsReview, .paused].contains(run.checkpoint.status)
                    && run.checkpoint.waitingForUser != true
                    && viewModel.recentRunDeliveries[run.id]?.status == .running
                    ? {
                        guard let deliveryID = viewModel.recentRunDeliveries[run.id]?.id else { return }
                        if run.checkpoint.status == .needsReview {
                            await viewModel.retryInterruptedRun(deliveryID: deliveryID)
                        } else {
                            await viewModel.resumeRun(deliveryID: deliveryID)
                        }
                        inspectingRun = nil
                    }
                    : nil
            )
        }
        .alert(
            "Agent 群聊错误",
            isPresented: Binding(
                get: { viewModel.presentedErrorMessage != nil },
                set: { if !$0 { viewModel.dismissPresentedError() } }
            )
        ) {
            Button("好", role: .cancel) { viewModel.dismissPresentedError() }
        } message: {
            Text(viewModel.presentedErrorMessage ?? "")
        }
        .confirmationDialog(
            "停止当前项目的全部 Agent？",
            isPresented: $showsStopAllConfirmation,
            titleVisibility: .visible
        ) {
            Button("停止全部 Agent", role: .destructive) {
                Task { await viewModel.stopAllAgents() }
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("正在运行的 delivery 会标记失败，尚未开始的 delivery 会取消；Run 检查点和事件会保留。")
        }
    }

    private var emptyRoom: some View {
        ContentUnavailableView {
            Label("创建项目 Agent 群聊", systemImage: "person.3.sequence.fill")
        } description: {
            Text("群聊、消息和 Agent 调度保存在本机。每个 Agent 使用独立 Memory。")
        } actions: {
            Button("创建群聊") { showsCreateRoom = true }
                .buttonStyle(.borderedProminent)
        }
    }

    private var roomContent: some View {
        HStack(alignment: .top, spacing: 0) {
            VStack(spacing: 0) {
                roomHeader
                    .fixedSize(horizontal: false, vertical: true)
                Divider()
                workspaceContent
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            Divider()
            memberSidebar
                .frame(width: 264)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(AppPalette.canvas)
    }

    @ViewBuilder
    private var workspaceContent: some View {
        switch selectedSection {
        case .overview:
            ProjectAgentDashboardView(
                room: viewModel.room,
                dashboard: viewModel.projectDashboard,
                todos: viewModel.teamTodos,
                runs: viewModel.recentRuns,
                runsByTodoID: viewModel.todoRunPresentationsByTodoID,
                profilesByID: viewModel.profilesByID,
                pendingApprovalCount: viewModel.pendingProposals.count
                    + viewModel.pendingRemovalProposals.count
                    + viewModel.pendingTeamProposals.count
                    + viewModel.pendingMembershipProposals.count,
                onOpen: { selectedSection = $0 },
                onInspectRun: { run in
                    inspectingRun = run
                }
            )
        case .chat:
            chatWorkspace
        case .delivery:
            ProjectDeliveryCenter(
                owner: viewModel.ownerUserID, projectID: viewModel.projectID,
                openTodo: { focusedTodoID = $0; selectedSection = .tasks },
                draftRequest: { request in
                    viewModel.draftMessage += (viewModel.draftMessage.isEmpty ? "" : "\n") + request
                    selectedSection = .chat
                }
            )
        case .tasks:
            TeamTodoBoardView(
                todos: viewModel.teamTodos,
                profilesByID: viewModel.profilesByID,
                runsByTodoID: viewModel.todoRunPresentationsByTodoID,
                focusedTodoID: focusedTodoID,
                wakeupStates: viewModel.todoWakeupStates,
                onRetryWakeup: viewModel.retryTodoWakeup,
                onOpenRequirement: openRequirement,
                onInspectRun: { runID in
                    Task { inspectingRun = await viewModel.loadRun(runID) }
                }
            )
        case .assets:
            TeamAssetsView(
                assets: viewModel.teamAssets,
                pendingReviews: viewModel.pendingTeamAssetReviews,
                todosByID: Dictionary(
                    uniqueKeysWithValues: viewModel.teamTodos.map { ($0.id, $0) }
                ),
                profilesByID: viewModel.profilesByID,
                onCreate: {
                    editingAsset = nil
                    showsAssetEditor = true
                },
                onEdit: { asset in
                    editingAsset = asset
                    showsAssetEditor = true
                },
                onHistory: { asset in
                    historyAsset = asset
                },
                onArchive: { asset in
                    Task { await viewModel.archiveTeamAsset(asset) }
                }
            )
        case .runs:
            TeamRunsView(
                runs: viewModel.recentRunHistorySummaries,
                profilesByID: viewModel.profilesByID,
                isLoading: viewModel.isLoadingRunHistory,
                selectedAgentID: selectedRunAgentID,
                onSelectAgent: { selectedRunAgentID = $0 },
                onInspect: { runID in
                    Task { inspectingRun = await viewModel.loadRun(runID) }
                }
            )
        }
    }

    private var chatWorkspace: some View {
        VStack(spacing: 0) {
            if !viewModel.pendingProposals.isEmpty
                || !viewModel.pendingRemovalProposals.isEmpty
                || !viewModel.pendingTeamProposals.isEmpty
                || !viewModel.pendingMembershipProposals.isEmpty {
                pendingProposals
                Divider()
            }
            transcript
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            Divider()
            composer
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var pendingProposals: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label("Agent 提交了待确认提案", systemImage: "checklist")
                .appFont(.caption)
                .fontWeight(.semibold)
            ForEach(
                viewModel.pendingProposals.agentPage(
                    index: creationProposalPage,
                    size: proposalPageSize
                )
            ) { proposal in
                HStack(alignment: .top, spacing: 12) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("\(proposal.draft.name) · \(proposal.draft.role)")
                            .appFont(.body)
                            .fontWeight(.medium)
                        Text("职业：\(profession(proposal.draft.professionKey)?.label ?? proposal.draft.professionKey)")
                            .appFont(.caption)
                            .foregroundStyle(.secondary)
                        Text("思考等级：\(proposal.draft.thinkingLevel ?? "跟随模型默认")")
                            .appFont(.caption)
                            .foregroundStyle(.secondary)
                        if !proposal.draft.responsibility.isEmpty {
                            Text(proposal.draft.responsibility)
                                .appFont(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(2)
                        }
                        Text("由 \(viewModel.profilesByID[proposal.proposerAgentID]?.draft.name ?? proposal.proposerAgentID) 提议；确认时会重新校验模型和本机 Plugin。")
                            .appFont(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    if viewModel.proposalActionIDs.contains(proposal.id) {
                        ProgressView().controlSize(.small)
                    } else {
                        Button("拒绝", role: .destructive) {
                            Task { await viewModel.rejectProposal(proposal) }
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        Button("确认创建") {
                            Task { await viewModel.approveProposal(proposal) }
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                    }
                }
                .padding(10)
                .background(.background.opacity(0.7), in: RoundedRectangle(cornerRadius: 9))
            }
            proposalPagination(
                totalCount: viewModel.pendingProposals.count,
                page: $creationProposalPage
            )
            ForEach(
                viewModel.pendingRemovalProposals.agentPage(
                    index: removalProposalPage,
                    size: proposalPageSize
                )
            ) { proposal in
                HStack(alignment: .top, spacing: 12) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("移出团队 · \(viewModel.profilesByID[proposal.draft.targetAgentID]?.draft.name ?? proposal.draft.targetAgentID)")
                            .appFont(.body)
                            .fontWeight(.medium)
                        Text(proposal.draft.reason)
                            .appFont(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                        if !proposal.draft.handoffPlan.isEmpty {
                            Text("交接：\(proposal.draft.handoffPlan)")
                                .appFont(.caption2)
                                .foregroundStyle(.secondary)
                                .lineLimit(2)
                        }
                        Text("只会移出当前项目团队；Agent、独立 Memory 和其他团队关系都会保留。")
                            .appFont(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    if viewModel.removalProposalActionIDs.contains(proposal.id) {
                        ProgressView().controlSize(.small)
                    } else {
                        Button("拒绝", role: .destructive) {
                            Task { await viewModel.rejectRemovalProposal(proposal) }
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        Button("确认移出", role: .destructive) {
                            Task { await viewModel.approveRemovalProposal(proposal) }
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                    }
                }
                .padding(10)
                .background(.background.opacity(0.7), in: RoundedRectangle(cornerRadius: 9))
            }
            proposalPagination(
                totalCount: viewModel.pendingRemovalProposals.count,
                page: $removalProposalPage
            )
            ForEach(
                viewModel.pendingMembershipProposals.agentPage(
                    index: membershipProposalPage,
                    size: proposalPageSize
                )
            ) { proposal in
                HStack(alignment: .top, spacing: 12) {
                    VStack(alignment: .leading, spacing: 4) {
                        let agentName = viewModel.profilesByID[
                            proposal.draft.targetAgentID
                        ]?.draft.name ?? "Agent"
                        let teamName = viewModel.teamsByID[
                            proposal.draft.targetTeamRoomID
                        ]?.draft.name ?? "项目团队"
                        Text("邀请现有 Agent · \(agentName)")
                            .appFont(.body)
                            .fontWeight(.medium)
                        Text("加入 \(teamName)，职责：\(proposal.draft.role)")
                            .appFont(.caption)
                            .foregroundStyle(.secondary)
                        if !proposal.draft.responsibility.isEmpty {
                            Text(proposal.draft.responsibility)
                                .appFont(.caption2)
                                .foregroundStyle(.secondary)
                                .lineLimit(2)
                        }
                        Text("确认后只新增这个团队的成员关系；Agent 的其他团队、私聊和独立 Memory 不受影响。")
                            .appFont(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    if viewModel.membershipProposalActionIDs.contains(proposal.id) {
                        ProgressView().controlSize(.small)
                    } else {
                        Button("拒绝", role: .destructive) {
                            Task { await viewModel.rejectMembershipProposal(proposal) }
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        Button("确认加入团队") {
                            Task { await viewModel.approveMembershipProposal(proposal) }
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                    }
                }
                .padding(10)
                .background(.background.opacity(0.7), in: RoundedRectangle(cornerRadius: 9))
            }
            proposalPagination(
                totalCount: viewModel.pendingMembershipProposals.count,
                page: $membershipProposalPage
            )
            ForEach(
                viewModel.pendingTeamProposals.agentPage(
                    index: teamProposalPage,
                    size: proposalPageSize
                )
            ) { proposal in
                HStack(alignment: .top, spacing: 12) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(proposal.draft.importedProjectDraft != nil
                            ? "导入现有目录并创建团队"
                            : (proposal.draft.newProjectName == nil
                                ? "为已有项目创建团队"
                                : "新建项目并创建团队"))
                            .appFont(.body)
                            .fontWeight(.medium)
                        if let newProjectName = proposal.draft.newProjectName {
                            Text("项目：\(newProjectName)")
                                .appFont(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(2)
                            if let key = proposal.draft.newProjectTypeKey,
                               let type = projectType(key) {
                                Text("类型：\(type.label)")
                                    .appFont(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        } else if let importedDraft = proposal.draft.importedProjectDraft,
                                  let absolutePath = proposal.draft.importedProjectAbsolutePath {
                            Text("项目：\(importedDraft.name)")
                                .appFont(.caption)
                                .foregroundStyle(.secondary)
                            Text("目录：\(absolutePath)")
                                .appFont(.caption)
                                .foregroundStyle(.secondary)
                                .textSelection(.enabled)
                        } else if let projectID = proposal.draft.existingProjectID {
                            Text("项目：\(model.workspaceProjects.first(where: { $0.id == projectID })?.name ?? "项目")")
                                .appFont(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(2)
                        }
                        Text("团队：\(proposal.draft.teamName)")
                            .appFont(.caption)
                            .foregroundStyle(.secondary)
                        Text(proposal.draft.importedProjectDraft != nil
                            ? "确认后只注册这个现有目录；不会创建、移动、复制或链接目录。"
                            : (proposal.draft.newProjectName == nil
                                ? "真实项目 ID 由客户端内部透传；Agent 不会看到它。"
                                : "确认后 ChatOS 会在默认工作区新建项目，并用生成的 ID 绑定团队。"))
                            .appFont(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    if viewModel.teamProposalActionIDs.contains(proposal.id) {
                        ProgressView().controlSize(.small)
                    } else {
                        Button("拒绝", role: .destructive) {
                            Task { await viewModel.rejectTeamProposal(proposal) }
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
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
                        .controlSize(.small)
                    }
                }
                .padding(10)
                .background(.background.opacity(0.7), in: RoundedRectangle(cornerRadius: 9))
            }
            proposalPagination(
                totalCount: viewModel.pendingTeamProposals.count,
                page: $teamProposalPage
            )
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(Color.accentColor.opacity(0.07))
    }

    @ViewBuilder
    private func proposalPagination(totalCount: Int, page: Binding<Int>) -> some View {
        if totalCount > proposalPageSize {
            AgentListPaginationBar(
                totalCount: totalCount,
                page: page,
                pageSize: $proposalPageSize,
                compact: true
            )
        }
    }

    func profession(_ key: String) -> LocalAgentProfessionDefinition? {
        guard let owner = model.localProjectOwnerUserID else { return nil }
        return model.agentSkillLibrary.profession(ownerUserID: owner, key: key)
    }

    private func projectType(_ key: String) -> LocalProjectTypeDefinition? {
        guard let owner = model.localProjectOwnerUserID else { return nil }
        return model.agentSkillLibrary.projectType(ownerUserID: owner, key: key)
    }

    private var roomHeader: some View {
        AgentTeamHeader(
            name: viewModel.room?.draft.name ?? "Agent 群聊",
            goal: viewModel.room?.draft.goal,
            selectedSection: $selectedSection,
            isRunning: viewModel.isRunningAgents,
            hasInterruptedRuns: !viewModel.interruptedRuns.isEmpty,
            isPausing: viewModel.isPausingAgents,
            isStopping: viewModel.isStoppingAgents,
            onPause: { Task { await viewModel.pauseAgents() } },
            onStop: { showsStopAllConfirmation = true },
            memoryAgents: viewModel.members.compactMap { member in
                viewModel.profilesByID[member.agentID].map { (member.agentID, $0.draft.name) }
            },
            onInspectMemory: { memorySelection = .init(id: $0) }
        )
    }

    private func openRequirement(for todo: LocalAgentTodo) async {
        guard let host = model.localAgentHost else { return }
        let owner = viewModel.ownerUserID
        let surveys = NativeLocalAgentRequirementSurveyClient(host: host)
        do {
            let candidates = try await surveys.list(
                ownerUserID: owner, projectResourceID: viewModel.projectID, sourceTaskID: todo.id
            )
            for survey in candidates.sorted(by: { $0.status == .open && $1.status != .open }) {
                guard let route = try await surveys.sourceTeamRoute(ownerUserID: owner, survey: survey),
                      route.todoID == todo.id, route.roomID == todo.teamRoomID else { continue }
                model.requestedRequirementSurvey = .init(ownerUserID: owner, surveyID: survey.id)
                break
            }
            model.selection = .requirementSurveys
        } catch {
            viewModel.errorMessage = error.localizedDescription
        }
    }
}

extension AgentTeamSection {
    var iconName: String {
        switch self {
        case .overview: "rectangle.3.group"
        case .chat: "bubble.left.and.bubble.right"
        case .tasks: "checklist"
        case .delivery: "checklist.checked"
        case .assets: "folder"
        case .runs: "waveform.path.ecg"
        }
    }
}
