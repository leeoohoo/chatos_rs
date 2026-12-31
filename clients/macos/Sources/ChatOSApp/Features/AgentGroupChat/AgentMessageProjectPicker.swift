import ChatOSConnector
import ChatOSCore
import SwiftUI

@MainActor
protocol AgentMessageProjectSelecting: ObservableObject {
    var ownerUserID: String { get }
    var projectsService: NativeLocalProjectsService { get }
    var availableProjects: [LocalProjectRecord] { get set }
    var selectedProjectIDs: Set<String> { get set }
    var projectSelectionKey: String { get }
    var errorMessage: String? { get set }
}

extension AgentGroupChatViewModel: AgentMessageProjectSelecting {}
extension AgentDirectChatViewModel: AgentMessageProjectSelecting {}

extension AgentMessageProjectSelecting {
    var selectedProjectNames: [String] {
        let choices = projectChoices
        return choices.filter { selectedProjectIDs.contains($0.id) }.map { $0.label(in: choices) }
    }

    var projectChoices: [ProjectAgentMessageProject] {
        availableProjects.map { .init(id: $0.id, name: $0.draft.name) }
    }

    func refreshProjectOptions() async {
        do {
            try Task.checkCancellation()
            let registry = try await projectsService.registry()
            try Task.checkCancellation()
            let projects = try await registry.list(ownerUserID: ownerUserID)
            guard !Task.isCancelled else { return }
            if availableProjects != projects { availableProjects = projects }
        } catch {
            guard !Task.isCancelled else { return }
            errorMessage = error.localizedDescription
        }
    }

    func toggleSelectedProject(_ id: String) {
        if selectedProjectIDs.remove(id) == nil {
            guard selectedProjectIDs.count < 32 else { return }
            selectedProjectIDs.insert(id)
        }
        saveProjectSelection()
    }

    func restoreDraftProjects(_ ids: Set<String>) {
        selectedProjectIDs = ids
        saveProjectSelection()
    }

    func clearProjectSelection() {
        selectedProjectIDs = []
        saveProjectSelection()
    }

    private func saveProjectSelection() {
        UserDefaults.standard.set(selectedProjectIDs.sorted(), forKey: projectSelectionKey)
    }

    func selectedProjectsForSend(_ ids: Set<String>) async throws -> [ProjectAgentMessageProject] {
        guard !ids.isEmpty else { return [] }
        let registry = try await projectsService.registry()
        let projects = try await registry.list(ownerUserID: ownerUserID)
            .filter { ids.contains($0.id) }
        guard projects.count == ids.count else { throw ProjectRegistryError.notFound }
        return projects.map { .init(id: $0.id, name: $0.draft.name) }
    }
}

struct AgentMessageProjectPicker<Model: AgentMessageProjectSelecting>: View {
    @ObservedObject var viewModel: Model
    var computerReadWrite = false
    var isGroup = false
    @State private var choosingProjects = false

    var body: some View {
        let choices = viewModel.projectChoices
        let names = viewModel.selectedProjectNames.joined(separator: "、")
        let title = if viewModel.selectedProjectIDs.isEmpty {
            computerReadWrite ? String(localized: "关联项目 · 整机读写") : String(localized: "关联项目")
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
                    if isGroup {
                        Text("Agent 只能查阅本条消息选中的项目。清空后仍可查询和取消本群已有任务。")
                    } else if computerReadWrite {
                        Text("已授权整机读写。项目任务默认只访问目标项目，需要时可单独指定整机文件范围。")
                    } else {
                        Text("选中后，项目列表和文件仅限所选项目。清空后恢复原有授权范围。")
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
                                ForEach(choices) { project in
                                    Toggle(
                                        project.label(in: choices),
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
}
