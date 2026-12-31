import ChatOSAgentRuntime
import ChatOSConnector
import ChatOSCore
import SwiftUI

struct ProjectAgentGroupChatView: View {
    @EnvironmentObject var model: AppModel
    @StateObject var viewModel: AgentGroupChatViewModel
    @Binding private var todoTarget: AgentTeamNavigationTarget?
    @State var showMembers = false
    @State var showsCreateAgent = false
    @State var showsAddExistingAgent = false
    @State private var showsTeamStopConfirmation = false
    @State var editingMember: AgentGroupChatViewModel.MemberPresentation?
    @State var preparingMemberEditorAgentID: String?
    @State var memberPage = 0
    @State var memberPageSize = 10
    init(
        todoTarget: Binding<AgentTeamNavigationTarget?> = .constant(nil),
        projectID: String,
        ownerUserID: String,
        service: NativeAgentGroupChatService,
        scheduler: LocalAgentGroupChatScheduler,
        builderService: LocalAgentBuilderService,
        projectsService: NativeLocalProjectsService
    ) {
        _todoTarget = todoTarget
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
    }

    var body: some View {
        Group {
            if viewModel.isLoading, viewModel.room == nil {
                ProgressView("正在读取群聊…")
            } else if viewModel.room == nil {
                ContentUnavailableView("群聊不可用", systemImage: "person.3")
            } else {
                roomContent
            }
        }
        .task { await viewModel.activate() }
        .onDisappear { viewModel.deactivate() }
        .sheet(isPresented: $showsCreateAgent) {
            CreateLocalAgentSheet(viewModel: viewModel)
        }
        .sheet(isPresented: $showsAddExistingAgent) {
            InviteExistingAgentSheet(viewModel: viewModel)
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
            viewModel.activity.hasTasks ? "停止本团队的回复和执行中任务？" : "停止本团队正在进行的回复？",
            isPresented: $showsTeamStopConfirmation,
            titleVisibility: .visible
        ) {
            Button(viewModel.activity.hasTasks ? "停止回复和任务" : "停止回复", role: .destructive) {
                Task { await viewModel.stopLegacyTeam() }
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text(viewModel.activity.hasTasks
                ? "已启动的团队任务也会取消，未开始的待办和已发送的消息会保留。"
                : "未开始的回复将取消，已经发送的消息会保留。")
        }
    }

    private var roomContent: some View {
        VStack(spacing: 0) {
            HStack {
                AgentTeamHeader(
                    name: viewModel.room?.draft.name ?? "群聊",
                    isRunning: viewModel.room?.isGroupChat == false && viewModel.activity.hasActivity,
                    isStopping: viewModel.room?.isGroupChat == false && viewModel.isStoppingTeam,
                    includesTasks: viewModel.activity.hasTasks,
                    onStop: { showsTeamStopConfirmation = true }
                )
                if let roomID = viewModel.room?.id, !viewModel.teamTodos.isEmpty {
                    Menu(model.localized("团队任务", english: "Team tasks")) {
                        ForEach(viewModel.teamTodos) { todo in
                            Button(todo.title) { todoTarget = .init(roomID: roomID, todoID: todo.id) }
                        }
                    }.fixedSize()
                }
                Button("群成员（\(viewModel.members.count)）", systemImage: "person.2") { showMembers.toggle() }
                    .padding(.trailing, 14)
                    .popover(isPresented: $showMembers) {
                        ScrollView { memberSidebar }.frame(width: 288, height: 500)
                    }
            }.background(AppPalette.surface)
            Divider()
            if let target = todoTarget, let id = target.todoID, target.roomID == viewModel.room?.id {
                HStack(alignment: .top) {
                    if let todo = viewModel.teamTodos.first(where: { $0.id == id && $0.teamRoomID == target.roomID }) {
                        VStack(alignment: .leading, spacing: 5) {
                            Text(todo.title).fontWeight(.semibold)
                            Text(todo.result.isEmpty ? todo.detail : todo.result).lineLimit(4).textSelection(.enabled)
                        }
                        Spacer()
                        Button(model.localized("需求与方案", english: "Requirements & plans")) {
                            model.showRequirements(.task(id))
                        }
                    } else {
                        Text(model.localized("该任务暂不可用", english: "Task unavailable"))
                        Spacer()
                    }
                    Button { todoTarget = nil } label: { Image(systemName: "xmark") }
                }.padding().background(AppPalette.inputSurface)
            }
            transcript.frame(maxWidth: .infinity, maxHeight: .infinity)
            Divider()
            AgentSchedulerIssuesBanner(
                issues: viewModel.schedulerIssues,
                name: { viewModel.profilesByID[$0]?.draft.name ?? $0 },
                retry: viewModel.retryModel, dismiss: viewModel.dismissSchedulerIssue
            )
            composer.fixedSize(horizontal: false, vertical: true)
        }
        .background(AppPalette.canvas)
    }
}
