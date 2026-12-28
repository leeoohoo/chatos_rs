import SwiftUI

struct RootView: View {
    @EnvironmentObject private var model: AppModel

    var body: some View {
        AuthenticationGateView(authentication: model.authentication) {
            workspace
        }
    }

    private var workspace: some View {
        NavigationSplitView(columnVisibility: $model.navigationSplitVisibility) {
            ResourceSidebar()
                .navigationSplitViewColumnWidth(min: 220, ideal: 244, max: 290)
        } detail: {
            detail
                .inspector(isPresented: Binding(
                    get: { model.requirementPanel?.compact == false },
                    set: { if !$0 && model.requirementPanel?.compact == false { model.requirementPanel = nil } }
                )) {
                    if let target = model.requirementPanel,
                       model.localProjectOwnerUserID == target.owner {
                        RequirementPanel(target: target) { model.requirementPanel = nil }
                            .id(target.id)
                            .inspectorColumnWidth(min: 340, ideal: 440, max: 760)
                    }
                }
                .sheet(isPresented: Binding(
                    get: { model.requirementPanel?.compact == true },
                    set: { if !$0 && model.requirementPanel?.compact == true { model.requirementPanel = nil } }
                )) {
                    if let target = model.requirementPanel, model.localProjectOwnerUserID == target.owner {
                        RequirementPanel(target: target) { model.requirementPanel = nil }
                            .id(target.id).frame(minWidth: 380, idealWidth: 520, minHeight: 420, idealHeight: 600)
                    }
                }
                .onChange(of: model.selection) { _, _ in model.requirementPanel = nil }
                .safeAreaInset(edge: .top, spacing: 0) {
                    if let error = model.localAgentHostError {
                        VStack(alignment: .leading, spacing: 4) {
                            Label("任务服务提示", systemImage: "exclamationmark.triangle")
                                .appFont(.callout.weight(.semibold))
                            Text(error).appFont(.caption)
                                .textSelection(.enabled)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(12)
                        .background(.orange.opacity(0.08))
                    }
                }
                .overlay(alignment: .topTrailing) {
                    GlobalApprovalOverlayHost(viewModel: model.localConnectorControl)
                        .padding(18)
                        .zIndex(30)
                }
                .overlay(alignment: model.localConnectorControl.pendingApprovals.isEmpty
                    ? .topTrailing
                    : .bottomTrailing) {
                    VisualSessionOverlayHost(
                        store: model.visualSessionStore,
                        currentConversationID: model.currentConversationID,
                        onSelectPrevious: model.selectPreviousVisualSession,
                        onSelectNext: model.selectNextVisualSession,
                        onToggle: model.toggleVisualSession
                    )
                    .padding(18)
                    .zIndex(20)
                }
        }
        .navigationSplitViewStyle(.balanced)
        .toolbar(removing: .sidebarToggle)
        .tint(.accentColor)
        .disabled(model.isNotepadPresented)
        .accessibilityHidden(model.isNotepadPresented)
        .overlay {
            if model.isNotepadPresented {
                // Keep the modal in the workspace's native full-screen Space.
                NotepadSheet(
                    service: model.notepadService,
                    eventHub: model.localAgentEventHub,
                    ownerUserID: model.localProjectOwnerUserID
                ) {
                    model.isNotepadPresented = false
                }
            }
        }
    }

    @ViewBuilder
    private var detail: some View {
        Group {
            switch model.selection {
            case let .project(projectID):
                ProjectWorkspaceView(projectID: projectID)
                    .id(projectID)
            case let .contact(contactID):
                ContactConversationView(contactID: contactID)
            case .localConnector:
                LocalConnectorControlCenterView(viewModel: model.localConnectorControl)
            case .applications:
                PluginApplicationsView()
            case .mediaStudio:
                MediaStudioView(viewModel: model.mediaStudio)
            case .agentGroupChat:
                if let ownerUserID = model.localProjectOwnerUserID {
                    AgentGroupChatWorkspaceView(
                        ownerUserID: ownerUserID,
                        service: model.agentGroupChatService,
                        scheduler: model.agentGroupChatScheduler,
                        builderService: model.agentGroupChatBuilderService,
                        viewModel: model.agentWorkspaceViewModel(ownerUserID: ownerUserID)
                    )
                    .id(ownerUserID)
                } else {
                    ContentUnavailableView(
                        model.localized("请先登录", english: "Sign in required"),
                        systemImage: "person.crop.circle.badge.exclamationmark"
                    )
                }
            case .requirementSurveys:
                if let ownerUserID = model.localProjectOwnerUserID,
                   let requirementSurveyClient = model.requirementSurveyClient,
                   let localAgentEventHub = model.localAgentEventHub {
                    RequirementSurveyCenterView(
                        ownerUserID: ownerUserID,
                        projects: model.projects,
                        contacts: model.contacts,
                        client: requirementSurveyClient,
                        eventHub: localAgentEventHub,
                        navigationTarget: $model.requestedRequirementSurvey
                    )
                    .id(ownerUserID)
                } else {
                    ContentUnavailableView(
                        model.localized("需求调研暂不可用", english: "Requirement surveys unavailable"),
                        systemImage: "externaldrive.badge.exclamationmark"
                    )
                }
            case let .pluginApplication(pluginID, componentKey):
                if let application = model.pluginApplication(
                    pluginID: pluginID,
                    componentKey: componentKey
                ), let viewModel = model.makePluginApplicationHostViewModel(
                    application: application
                ) {
                    PluginApplicationHostView(
                        application: application,
                        viewModel: viewModel
                    )
                    .id("\(application.id):\(model.workspaceAccountGeneration)")
                } else {
                    PluginApplicationsView()
                }
            case .terminal:
                TerminalWorkspaceView(workspace: model.terminalWorkspace)
            case let .remote(remoteID):
                RemoteConnectionDetailView(
                    connectionID: remoteID,
                    useCase: model.remoteConnectionManagementUseCase,
                    onDeleted: model.remoteConnectionDeletionHandler
                )
                    .id("\(remoteID):\(model.workspaceAccountGeneration)")
            case nil:
                ContentUnavailableView(
                    model.localized("选择一个资源开始", english: "Select a resource to begin"),
                    systemImage: "sidebar.left",
                    description: Text(model.localized(
                        "联系人用于持续对话，项目包含目录、用户消息、Plan 和运行设置。",
                        english: "Contacts provide ongoing conversations. Projects include files, messages, plans, and runtime settings."
                    ))
                )
            }
        }
        // NavigationStack destinations can otherwise remain cached by NavigationSplitView after
        // the sidebar selection changes. Key the complete detail subtree to the authoritative
        // sidebar selection so a pushed survey/project page can never cover another main area.
        .id(model.selection)
    }
}
