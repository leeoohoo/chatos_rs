import SwiftUI

struct ProjectWorkspaceView: View {
    @EnvironmentObject private var model: AppModel
    let projectID: String
    @State private var showDeliveries = false

    @ViewBuilder
    private var projectActions: some View {
        Button(model.localized("需求与方案", english: "Requirements & plans"), systemImage: "doc.on.doc") {
            model.showRequirements(.project(projectID))
        }
        Button("交付中心", systemImage: "checklist.checked") { showDeliveries = true }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Picker(
                    model.localized("项目工作面", english: "Project Workspace"),
                    selection: $model.projectTab
                ) {
                    ForEach(ProjectWorkspaceTab.allCases) { tab in
                        Text(tab.title(language: model.interfaceLanguage)).tag(tab)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(maxWidth: 460)
                Spacer()
                ViewThatFits(in: .horizontal) {
                    HStack { projectActions }.fixedSize()
                    Menu(model.localized("更多", english: "More")) { projectActions }.fixedSize()
                }
                .disabled(model.localProjectOwnerUserID == nil)
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 10)
            .background(.bar)

            Divider()
            selectedWorkspace
                .workspaceFill()
        }
        .sheet(isPresented: $showDeliveries) {
            if let owner = model.localProjectOwnerUserID {
                VStack(alignment: .trailing) {
                    ProjectDeliveryCenter(owner: owner, projectID: projectID)
                        .id(owner + "/" + projectID)
                    Button("关闭") { showDeliveries = false }.keyboardShortcut(.cancelAction).padding()
                }.frame(minWidth: 760, idealWidth: 880, minHeight: 480, idealHeight: 640)
            }
        }
        .navigationTitle(
            model.projects.first(where: { $0.id == projectID })?.title ?? projectID
        )
    }

    @ViewBuilder
    private var selectedWorkspace: some View {
        Group {
            let project = model.workspaceProject(id: projectID)
            switch model.projectTab {
            case .directory:
                ProjectDirectoryView(
                    projectID: projectID,
                    rootPath: project?.rootPath,
                    service: model.projectFilesystemService,
                    codeNavigationService: model.projectCodeNavigationService,
                    gitService: model.projectGitService
                )
                .id(project?.rootPath ?? projectID)
            case .messages:
                ProjectMessagesView(projectID: projectID)
            case .settings:
                ProjectRunSettingsView(
                    projectID: projectID,
                    projectName: project?.name ?? projectID,
                    rootPath: project?.displayRootPath ?? project?.rootPath,
                    service: model.projectRunService,
                    petPreferences: model.petPreferences
                )
            }
        }
    }
}
