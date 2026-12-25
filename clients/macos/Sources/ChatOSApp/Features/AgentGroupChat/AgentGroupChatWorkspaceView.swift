import ChatOSAgentRuntime
import ChatOSConnector
import ChatOSCore
import SwiftUI

extension Notification.Name {
    static let agentGroupChatRoomsDidChange = Notification.Name("ChatOS.AgentGroupChatRoomsDidChange")
    static let agentHeartbeatConfigurationDidChange = Notification.Name(
        "ChatOS.AgentHeartbeatConfigurationDidChange"
    )
}

private enum AgentGroupChatWorkspaceDestination: Hashable {
    case empty
    case agent(String)
    case artifacts
    case direct(String)
    case room(String)
}

struct AgentGroupChatWorkspaceView: View {
    @EnvironmentObject private var model: AppModel
    @ObservedObject private var viewModel: AgentGroupChatWorkspaceViewModel
    @State private var showsCreateTeam = false
    @State private var showsCreateProject = false
    @State private var showCollapsed = false
    @State private var destination: AgentGroupChatWorkspaceDestination = .empty
    @State private var showsCreateAgent = false
    @State private var isPreparingCreateAgent = false
    @State private var directChatLoadFailedAgentID: String?
    @State private var roomPendingDeletion: ProjectAgentRoom?
    @State private var activityNavigation: AgentTeamNavigationTarget?

    private let ownerUserID: String
    private let service: NativeAgentGroupChatService
    private let scheduler: LocalAgentGroupChatScheduler
    private let builderService: LocalAgentBuilderService

    init(
        ownerUserID: String,
        service: NativeAgentGroupChatService,
        scheduler: LocalAgentGroupChatScheduler,
        builderService: LocalAgentBuilderService,
        viewModel: AgentGroupChatWorkspaceViewModel
    ) {
        self.ownerUserID = ownerUserID
        self.service = service
        self.scheduler = scheduler
        self.builderService = builderService
        _viewModel = ObservedObject(wrappedValue: viewModel)
    }

    var body: some View {
        HStack(spacing: 0) {
            teamList
                .frame(width: 248)
            Divider()
            detail
                .workspaceFill()
        }
        .workspaceFill()
        .navigationTitle("Agent")
        .task {
            await viewModel.activate()
            selectAvailableAgent()
            applyRequestedNavigation()
        }
        .onChange(of: viewModel.agents.map(\.id)) { _, _ in
            selectAvailableAgent()
        }
        .onChange(of: model.requestedAgentTeamNavigation) { _, _ in
            applyRequestedNavigation()
        }
        .onReceive(NotificationCenter.default.publisher(for: .agentGroupChatRoomsDidChange)) { _ in
            Task { await viewModel.load() }
        }
        .sheet(isPresented: $showsCreateAgent) {
            AgentProfileEditorSheet(
                viewModel: viewModel,
                target: .create
            ) { profile in
                destination = .agent(profile.id)
            }
        }
        .sheet(isPresented: $showsCreateProject) {
            if let creator = model.localProjectCreator, let owner = model.localProjectOwnerUserID {
                CreateProjectSheetHost(connectorStatus: model.localConnectorControl.status,
                    filesystemService: model.projectFilesystemService, creationService: creator) { project in
                    guard model.localProjectOwnerUserID == owner else { return }
                    model.registerCreatedProject(project)
                }
            }
        }
        .sheet(isPresented: $showsCreateTeam) {
            CreateAgentTeamSheet(
                projects: availableProjects,
                viewModel: viewModel
            ) { projectID, name, goal, managerID, deliveryModelID, key, reuse in
                let created = await viewModel.createRoom(
                    projectID: projectID, name: name, goal: goal, projectManagerAgentID: managerID,
                    deliveryModelID: deliveryModelID, requestKey: key, reuseArchived: reuse
                )
                if created, let roomID = viewModel.selectedRoomID {
                    destination = .room(roomID)
                }
                return created
            }
        }
        .alert(
            model.localized("Agent 群聊错误", english: "Agent Group Chat Error"),
            isPresented: Binding(
                get: { viewModel.errorMessage != nil },
                set: { if !$0 { viewModel.errorMessage = nil } }
            )
        ) {
            Button(model.localized("好", english: "OK"), role: .cancel) {
                viewModel.errorMessage = nil
            }
        } message: {
            Text(viewModel.errorMessage ?? "")
        }
        .confirmationDialog(
            model.localized("删除这个 Agent 团队？", english: "Delete this Agent team?"),
            isPresented: Binding(
                get: { roomPendingDeletion != nil },
                set: { if !$0 { roomPendingDeletion = nil } }
            ),
            titleVisibility: .visible
        ) {
            Button(model.localized("删除团队", english: "Delete Team"), role: .destructive) {
                guard let room = roomPendingDeletion else { return }
                Task {
                    if await viewModel.deleteRoom(room) {
                        if destination == .room(room.id) {
                            destination = .empty
                            selectAvailableAgent()
                        }
                        roomPendingDeletion = nil
                    }
                }
            }
            Button(model.localized("取消", english: "Cancel"), role: .cancel) {
                roomPendingDeletion = nil
            }
        } message: {
            if let room = roomPendingDeletion {
                let members = viewModel.directory.values.filter { $0.teamIDs.contains(room.id) }
                let shared = members.filter { $0.teamIDs.count > 1 }.count
                let chats = members.filter { $0.hasChat }.count
                Text("专属 \(members.count - shared) · 共享 \(shared) · 有私聊 \(chats)。保留历史和置顶，未使用的专属模板成员将收起。")
            }
            Text(model.localized(
                "团队会立即从列表移除，尚未开始的工作会取消，正在运行的记录会停止；历史消息和运行记录仍保留在本机以保证数据完整。",
                english: "The team will disappear immediately. Queued work will be cancelled and active run records stopped; local history is retained for data integrity."
            ))
        }
    }

    private var availableProjects: [ResourceItem] {
        let boundProjectIDs = Set(viewModel.rooms.map(\.projectID))
        return model.projects.filter { !boundProjectIDs.contains($0.id) }
    }

    private var selectedRoom: ProjectAgentRoom? {
        guard case let .room(roomID) = destination else { return nil }
        return viewModel.rooms.first { $0.id == roomID }
    }

    private var selectedDirectConversation: ProjectAgentRoom? {
        guard case let .direct(roomID) = destination else { return nil }
        return viewModel.directConversations.first { $0.id == roomID }
    }

    private var teamList: some View {
        VStack(spacing: 0) {
            HStack {
                HStack(spacing: 10) {
                    Image(systemName: "sparkles")
                        .appFont(.headline)
                        .foregroundStyle(AppPalette.ai)
                        .frame(width: 32, height: 32)
                        .background(AppPalette.aiSoft, in: RoundedRectangle(cornerRadius: 10))
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Agent")
                            .appFont(.headline.weight(.semibold))
                        Text("私聊与项目团队")
                            .appFont(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                Spacer()
                Menu {
                    Button("创建 Agent", systemImage: "person.badge.plus", action: createAgent)
                        .disabled(isPreparingCreateAgent)
                    if availableProjects.isEmpty {
                        Button("先创建项目", systemImage: "folder.badge.plus") { showsCreateProject = true }
                            .disabled(model.localProjectCreator == nil)
                        if let team = viewModel.rooms.first {
                            Button("所有项目已绑定 · 打开已有团队") { destination = .room(team.id) }
                        }
                    } else {
                        Button("创建 Agent 团队", systemImage: "person.3") { showsCreateTeam = true }
                    }
                } label: {
                    if isPreparingCreateAgent {
                        ProgressView().controlSize(.small)
                    } else {
                        Image(systemName: "plus")
                    }
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .accessibilityLabel("Agent 操作")
            }
            .padding(14)
            .background(AppPalette.surface)

            Divider()

            if !viewModel.hasLoadedInitialSnapshot {
                ProgressView("正在加载 Agent…")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 3) {
                        directorySection("置顶", group: 0)
                        directorySection("我的私聊", group: 1)
                        directorySection("团队成员", group: 2)
                        if sidebarAgents.contains(where: { directoryGroup($0) == 3 }) {
                            DisclosureGroup("已收起", isExpanded: $showCollapsed) {
                                directorySection("已归档团队的成员", group: 3)
                            }.padding(.horizontal, 10)
                        }

                        navigationRow(.artifacts) {
                            Label {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text("Agent 文档")
                                        .font(.body.weight(.medium))
                                    Text("跨设备发现与预览")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                            } icon: {
                                Image(systemName: "icloud.and.arrow.down")
                                    .foregroundStyle(AppPalette.ai)
                            }
                        }

                        sidebarSectionTitle("团队")
                        if viewModel.rooms.isEmpty {
                            Text("还没有项目团队")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 6)
                        } else {
                            ForEach(viewModel.rooms) { room in
                                navigationRow(.room(room.id)) {
                                    HStack(spacing: 8) {
                                        Label {
                                            VStack(alignment: .leading, spacing: 3) {
                                                Text(room.draft.name)
                                                    .appFont(.body.weight(.medium))
                                                Text(projectName(for: room.projectID))
                                                    .appFont(.caption)
                                                    .foregroundStyle(.secondary)
                                                    .lineLimit(1)
                                            }
                                        } icon: {
                                            Image(systemName: "person.3.fill")
                                                .foregroundStyle(AppPalette.ai)
                                        }
                                        Spacer(minLength: 0)
                                        Menu {
                                            Button(
                                                model.localized("删除团队", english: "Delete Team"),
                                                systemImage: "trash",
                                                role: .destructive
                                            ) {
                                                roomPendingDeletion = room
                                            }
                                        } label: {
                                            Image(systemName: "ellipsis.circle")
                                                .foregroundStyle(.secondary)
                                        }
                                        .menuStyle(.borderlessButton)
                                        .menuIndicator(.hidden)
                                        .fixedSize()
                                    }
                                }
                            }
                        }

                        let agentChats = viewModel.directConversations.filter {
                            $0.conversationKind == .agentAgentDirect
                        }
                        if !agentChats.isEmpty {
                            sidebarSectionTitle("Agent 之间")
                            ForEach(agentChats, content: directConversationRow)
                        }
                    }
                    .padding(8)
                }
                .background(AppPalette.surfaceSubtle)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(AppPalette.surfaceSubtle)
    }

    private func directConversationRow(_ conversation: ProjectAgentRoom) -> some View {
        navigationRow(.direct(conversation.id)) {
            HStack(spacing: 12) {
                Image(systemName: "person.2.wave.2")
                    .foregroundStyle(AppPalette.ai)
                    .frame(width: AgentAvatarMetrics.navigation, height: AgentAvatarMetrics.navigation)
                    .background(AppPalette.aiSoft, in: RoundedRectangle(cornerRadius: 15))

                Text(conversation.draft.name)
                    .font(.body.weight(.medium))
                    .lineLimit(1)
            }
            .frame(minHeight: AgentAvatarMetrics.navigation + 8)
        }
    }

    private func directoryGroup(_ agent: LocalAgentProfile) -> Int {
        guard let entry = viewModel.directory[agent.id] else { return 1 }
        if entry.pinned { return 0 }
        if entry.collapsed { return 3 }
        return entry.hasChat || entry.teams.isEmpty ? 1 : 2
    }

    @ViewBuilder
    private func directorySection(_ title: LocalizedStringKey, group: Int) -> some View {
        let members = sidebarAgents.filter { directoryGroup($0) == group }
        if !members.isEmpty {
            sidebarSectionTitle(title)
            ForEach(members) { agent in
                navigationRow(.agent(agent.id)) {
                    HStack(spacing: 12) {
                        AgentAvatarView(name: agent.draft.name, data: agent.draft.avatarData,
                                        size: AgentAvatarMetrics.navigation, cornerRadius: 15)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(agent.draft.name).font(.body.weight(.medium)).lineLimit(1)
                            if let entry = viewModel.directory[agent.id] {
                                let detail = entry.affiliation.isEmpty ? entry.templateProjects.first.map(projectName) : entry.affiliation
                                if let detail { Text(detail).font(.caption).foregroundStyle(.secondary).lineLimit(1) }
                            }
                        }
                    }.frame(minHeight: AgentAvatarMetrics.navigation + 8)
                }.contextMenu {
                    Button(viewModel.directory[agent.id]?.pinned == true ? "取消置顶" : "置顶") {
                        Task { await viewModel.pin(agent) }
                    }
                }
            }
        }
    }

    private func sidebarSectionTitle(_ title: LocalizedStringKey) -> some View {
        Text(title)
            .font(.caption2.weight(.semibold))
            .foregroundStyle(.secondary)
            .accessibilityAddTraits(.isHeader)
            .padding(.horizontal, 10)
            .padding(.top, 12)
            .padding(.bottom, 3)
    }

    private func navigationRow<Content: View>(
        _ target: AgentGroupChatWorkspaceDestination,
        @ViewBuilder content: () -> Content
    ) -> some View {
        content()
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .background(
                destination == target ? Color.accentColor.opacity(0.12) : Color.clear,
                in: RoundedRectangle(cornerRadius: 8)
            )
            .contentShape(Rectangle())
            .onTapGesture { destination = target }
            .accessibilityAddTraits(.isButton)
            .accessibilityAddTraits(destination == target ? .isSelected : [])
            .accessibilityAction { destination = target }
    }

    @ViewBuilder
    private var detail: some View {
        if !viewModel.hasLoadedInitialSnapshot {
            ContentUnavailableView {
                Label("正在加载 Agent", systemImage: "person.3.sequence.fill")
            } description: {
                ProgressView()
                    .controlSize(.small)
            }
        } else if let agent = selectedAgent {
            AgentManagementView(
                viewModel: viewModel,
                agent: agent,
                ownerUserID: ownerUserID
            ) { directTasks in
                if let conversation = humanConversation(for: agent) {
                    AgentDirectChatView(
                        ownerUserID: ownerUserID,
                        conversationID: conversation.id,
                        service: service,
                        scheduler: scheduler,
                        builderService: builderService,
                        projectsService: model.localProjectsService,
                        pauseService: model.directProjectTasks, directTasks: directTasks
                    )
                    .id(conversation.id)
                } else if directChatLoadFailedAgentID == agent.id {
                    ContentUnavailableView {
                        Label("无法打开聊天", systemImage: "bubble.left")
                    } actions: {
                        Button("重试打开聊天") {
                            directChatLoadFailedAgentID = nil
                        }
                    }
                } else {
                    ProgressView("正在读取聊天记录…")
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .task {
                            let conversation = await viewModel.openDirect(with: agent)
                            guard !Task.isCancelled, destination == .agent(agent.id) else { return }
                            if conversation == nil { directChatLoadFailedAgentID = agent.id }
                        }
                }
            }
            .id(agent.id)
        } else if destination == .empty {
            ContentUnavailableView {
                Label("还没有 Agent", systemImage: "person.crop.rectangle.stack")
            } description: {
                Text("创建后可以直接私聊，也可以加入项目团队。")
            } actions: {
                Button("创建 Agent", action: createAgent)
                    .buttonStyle(.borderedProminent)
                    .disabled(isPreparingCreateAgent)
            }
        } else if destination == .artifacts {
            AgentArtifactLibraryView(ownerUserID: ownerUserID, service: service)
        } else if let conversation = selectedDirectConversation {
            AgentDirectChatView(
                ownerUserID: ownerUserID,
                conversationID: conversation.id,
                service: service,
                scheduler: scheduler,
                builderService: builderService,
                projectsService: model.localProjectsService,
                pauseService: model.directProjectTasks
            )
            .id(conversation.id)
        } else if let room = selectedRoom {
            let navigation = activityNavigation
                .flatMap { $0.roomID == room.id ? $0 : nil }
            ProjectAgentGroupChatView(
                projectID: room.projectID,
                ownerUserID: ownerUserID,
                service: service,
                scheduler: scheduler,
                builderService: builderService,
                projectsService: model.localProjectsService,
                focusedTodoID: navigation?.todoID
            )
            .id("\(room.id):\(navigation?.id.uuidString ?? "default")")
        } else {
            ContentUnavailableView {
                Label("团队不存在", systemImage: "person.3.sequence.fill")
            } description: {
                Text("请选择其他团队，或新建一个绑定项目的团队。")
            }
        }
    }

    private var selectedAgent: LocalAgentProfile? {
        guard case let .agent(id) = destination else { return nil }
        return viewModel.agents.first { $0.id == id }
    }

    private var sidebarAgents: [LocalAgentProfile] {
        let byID = Dictionary(uniqueKeysWithValues: viewModel.agents.map { ($0.id, $0) })
        let existing = viewModel.directConversations.compactMap { conversation -> LocalAgentProfile? in
            guard conversation.conversationKind == .humanAgentDirect,
                  let id = conversation.defaultAgentID else { return nil }
            return byID[id]
        }
        let existingIDs = Set(existing.map(\.id))
        return existing + viewModel.agents.filter { !existingIDs.contains($0.id) }
    }

    private func humanConversation(for agent: LocalAgentProfile) -> ProjectAgentRoom? {
        viewModel.directConversations.first {
            $0.conversationKind == .humanAgentDirect && $0.defaultAgentID == agent.id
        }
    }

    private func selectAvailableAgent() {
        switch destination {
        case .empty:
            break
        case .agent where selectedAgent == nil:
            break
        default:
            return
        }
        destination = sidebarAgents.first(where: { directoryGroup($0) != 3 }).map { .agent($0.id) } ?? .empty
    }

    private func createAgent() {
        guard !isPreparingCreateAgent else { return }
        isPreparingCreateAgent = true
        Task {
            showsCreateAgent = await viewModel.prepareAgentEditor()
            isPreparingCreateAgent = false
        }
    }

    private func projectName(for projectID: String) -> String {
        model.projects.first(where: { $0.id == projectID })?.title
            ?? model.localized("项目已移除", english: "Project Removed")
    }

    private func applyRequestedNavigation() {
        guard let target = model.requestedAgentTeamNavigation else { return }
        if let agentID = target.agentID {
            activityNavigation = nil
            destination = .agent(agentID)
        } else {
            activityNavigation = target
            destination = .room(target.roomID)
        }
        model.requestedAgentTeamNavigation = nil
    }
}

@MainActor
extension AppModel {
    func agentWorkspaceViewModel(ownerUserID: String) -> AgentGroupChatWorkspaceViewModel {
        if let existing = agentWorkspaceViewModels[ownerUserID] {
            return existing
        }
        let created = AgentGroupChatWorkspaceViewModel(
            ownerUserID: ownerUserID,
            service: agentGroupChatService,
            scheduler: agentGroupChatScheduler,
            builderService: agentGroupChatBuilderService
        )
        agentWorkspaceViewModels[ownerUserID] = created
        return created
    }
}
