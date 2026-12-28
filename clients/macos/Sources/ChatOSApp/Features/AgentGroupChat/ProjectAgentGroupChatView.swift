import ChatOSAgentRuntime
import ChatOSConnector
import ChatOSCore
import SwiftUI

struct ProjectAgentGroupChatView: View {
    @EnvironmentObject var model: AppModel
    @StateObject var viewModel: AgentGroupChatViewModel
    @State var showMembers = false
    @State var showsCreateAgent = false
    @State var showsAddExistingAgent = false
    @State private var showsStopAllConfirmation = false
    @State var editingMember: AgentGroupChatViewModel.MemberPresentation?
    @State var preparingMemberEditorAgentID: String?
    @State var memberPage = 0
    @State var memberPageSize = 10
    init(
        projectID: String,
        ownerUserID: String,
        service: NativeAgentGroupChatService,
        scheduler: LocalAgentGroupChatScheduler,
        builderService: LocalAgentBuilderService,
        projectsService: NativeLocalProjectsService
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
            "停止本群正在进行的回复？",
            isPresented: $showsStopAllConfirmation,
            titleVisibility: .visible
        ) {
            Button("停止回复", role: .destructive) {
                Task { await viewModel.stopAllAgents() }
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("未开始的回复将取消，已经发送的消息会保留。")
        }
    }

    private var roomContent: some View {
        VStack(spacing: 0) {
            HStack {
                AgentTeamHeader(
                    name: viewModel.room?.draft.name ?? "群聊",
                    isRunning: viewModel.isRunningAgents, isStopping: viewModel.isStoppingAgents,
                    onStop: { showsStopAllConfirmation = true }
                )
                Button("群成员（\(viewModel.members.count)）", systemImage: "person.2") { showMembers.toggle() }
                    .padding(.trailing, 14)
                    .popover(isPresented: $showMembers) {
                        ScrollView { memberSidebar }.frame(width: 288, height: 500)
                    }
            }.background(AppPalette.surface)
            Divider()
            transcript.frame(maxWidth: .infinity, maxHeight: .infinity)
            Divider()
            composer.fixedSize(horizontal: false, vertical: true)
        }
        .background(AppPalette.canvas)
    }
}
