import ChatOSConnector
import SwiftUI

enum RequirementSurveyMonitoringPolicy {
    static let eventDebounce = Duration.milliseconds(250)
    static let consistencyCheckInterval = Duration.seconds(300)
    private static let refreshEventTypes: Set<String> = [
        "user_input_requested",
        "requirement_survey_waiting",
        "requirement_survey_resolved",
        "requirement_plan_saved", "requirement_plan_confirmed",
        "run_cancelled",
        "run_succeeded", "run_failed", "run_needs_review", "run_paused",
        "continuation_requested",
    ]

    static func shouldRefresh(for events: [LocalAgentEventRecord]) -> Bool {
        shouldRefresh(forEventTypes: events.map(\.eventType))
    }

    static func shouldRefresh(forEventTypes eventTypes: [String]) -> Bool {
        eventTypes.contains(where: refreshEventTypes.contains)
    }
}

enum RequirementSurveyNavigationPolicy {
    static func destinationHeading(
        projectResourceID: String,
        fallbackSurveyTitle: String?,
        projects: [ResourceItem]
    ) -> String? {
        projects.first(where: { $0.id == projectResourceID })?.title ?? fallbackSurveyTitle
    }
}

@MainActor
private final class RequirementSurveyCenterViewModel: ObservableObject {
    @Published var surveys: [LocalAgentHostRequirementSurvey] = []
    @Published var submittingSurveyIDs: Set<String> = []
    @Published var isLoading = false
    @Published var errorMessage: String?

    private let ownerUserID: String
    private let client: NativeLocalAgentRequirementSurveyClient
    private let eventHub: NativeLocalAgentEventHub
    private var eventTask: Task<Void, Never>?
    private var consistencyTask: Task<Void, Never>?
    private var debouncedRefreshTask: Task<Void, Never>?
    private var isRefreshInFlight = false
    private var needsRefresh = false
    private var openedSurveyID: String?

    func includeOpenedSurvey(_ survey: LocalAgentHostRequirementSurvey) {
        openedSurveyID = survey.id
        if !surveys.contains(where: { $0.id == survey.id }) { surveys.append(survey) }
    }

    init(
        ownerUserID: String,
        client: NativeLocalAgentRequirementSurveyClient,
        eventHub: NativeLocalAgentEventHub
    ) {
        self.ownerUserID = ownerUserID
        self.client = client
        self.eventHub = eventHub
    }

    deinit {
        eventTask?.cancel()
        consistencyTask?.cancel()
        debouncedRefreshTask?.cancel()
    }

    func surveys(projectID: String) -> [LocalAgentHostRequirementSurvey] {
        surveys.filter { $0.projectResourceID == projectID }
    }

    func activate() async {
        if eventTask == nil {
            // Subscribe before the first list request so a survey created during activation
            // cannot be missed until the low-frequency consistency pass.
            let updates = await eventHub.updates()
            guard !Task.isCancelled else { return }
            eventTask = Task { [weak self, ownerUserID] in
                for await update in updates {
                    guard !Task.isCancelled, let self else { return }
                    guard update.ownerUserID == ownerUserID else { continue }
                    switch update.kind {
                    case .reconcile:
                        await self.load(showsProgress: false)
                    case let .events(events):
                        guard RequirementSurveyMonitoringPolicy.shouldRefresh(for: events) else {
                            continue
                        }
                        self.scheduleEventRefresh()
                    }
                }
            }
        }
        if consistencyTask == nil {
            consistencyTask = Task { [weak self] in
                while !Task.isCancelled {
                    do {
                        try await Task.sleep(
                            for: RequirementSurveyMonitoringPolicy.consistencyCheckInterval
                        )
                    } catch {
                        return
                    }
                    guard !Task.isCancelled, let self else { return }
                    await self.load(showsProgress: false)
                }
            }
        }
        await load()
    }

    private func scheduleEventRefresh() {
        debouncedRefreshTask?.cancel()
        debouncedRefreshTask = Task { [weak self] in
            do {
                try await Task.sleep(for: RequirementSurveyMonitoringPolicy.eventDebounce)
            } catch {
                return
            }
            guard !Task.isCancelled, let self else { return }
            await self.load(showsProgress: false)
        }
    }

    func load(showsProgress: Bool = true) async {
        guard !isRefreshInFlight else {
            needsRefresh = true
            return
        }
        isRefreshInFlight = true
        if showsProgress { isLoading = true }
        defer {
            isRefreshInFlight = false
            if showsProgress { isLoading = false }
        }
        repeat {
            needsRefresh = false
            do {
                var loaded = try await client.list(ownerUserID: ownerUserID)
                // Deep links can target forms outside the bounded recent list. Fetch
                // that exact form rather than keeping a stale, possibly cancelled copy.
                if let openedSurveyID, !loaded.contains(where: { $0.id == openedSurveyID }),
                   let opened = try? await client.get(ownerUserID: ownerUserID, surveyID: openedSurveyID) {
                    loaded.append(opened)
                }
                surveys = loaded.sorted {
                    ($0.createdAtUnixMs, $0.id) > ($1.createdAtUnixMs, $1.id)
                }
                errorMessage = nil
            } catch {
                errorMessage = error.localizedDescription
            }
        } while needsRefresh && !Task.isCancelled
    }

    func submit(
        survey: LocalAgentHostRequirementSurvey,
        answers: [String: LocalAgentJSONValue]
    ) async -> Bool {
        guard submittingSurveyIDs.insert(survey.id).inserted else { return false }
        defer { submittingSurveyIDs.remove(survey.id) }
        do {
            let resolution = try await client.resolve(
                ownerUserID: ownerUserID,
                surveyID: survey.id,
                expectedVersion: survey.version,
                answers: answers
            )
            if let index = surveys.firstIndex(where: { $0.id == survey.id }) {
                surveys[index] = resolution.survey
            }
            errorMessage = nil
            return true
        } catch {
            errorMessage = error.localizedDescription
            await load(showsProgress: false)
            return false
        }
    }
}

struct RequirementSurveyCenterView: View {
    private let ownerUserID: String
    private let client: NativeLocalAgentRequirementSurveyClient
    private let eventHub: NativeLocalAgentEventHub
    let projects: [ResourceItem]
    @Binding private var navigationTarget: RequirementSurveyNavigationTarget?
    @State private var projectPath: [String] = []
    @State private var focusedSurveyID: String?
    @State private var navigationError: String?
    @StateObject private var viewModel: RequirementSurveyCenterViewModel
    @State private var projectPage = 0
    @State private var projectPageSize = 20

    init(
        ownerUserID: String,
        projects: [ResourceItem],
        client: NativeLocalAgentRequirementSurveyClient,
        eventHub: NativeLocalAgentEventHub,
        navigationTarget: Binding<RequirementSurveyNavigationTarget?> = .constant(nil)
    ) {
        self.projects = projects
        self.ownerUserID = ownerUserID
        self.client = client
        self.eventHub = eventHub
        _navigationTarget = navigationTarget
        _viewModel = StateObject(wrappedValue: RequirementSurveyCenterViewModel(
            ownerUserID: ownerUserID,
            client: client,
            eventHub: eventHub
        ))
    }

    var body: some View {
        NavigationStack(path: $projectPath) {
            ZStack {
                LinearGradient(
                    colors: [Color(nsColor: .windowBackgroundColor), AppPalette.ai.opacity(0.045)],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )
                .ignoresSafeArea()

                ScrollView {
                    VStack(alignment: .leading, spacing: 22) {
                        overviewHeader

                        if projects.isEmpty {
                            ContentUnavailableView {
                                Label("暂无项目", systemImage: "folder")
                            } description: {
                                Text("创建项目后，可以在这里查看主聊天或任务发起的需求调研。")
                            }
                            .frame(maxWidth: .infinity, minHeight: 360)
                            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 18))
                        } else {
                            HStack(alignment: .firstTextBaseline) {
                                Text("项目").appFont(.title2.weight(.semibold))
                                Text("选择项目查看主聊天与任务的调研记录")
                                    .appFont(.caption)
                                    .foregroundStyle(.secondary)
                                Spacer()
                            }

                            LazyVGrid(
                                columns: [GridItem(.adaptive(minimum: 310, maximum: 480), spacing: 16)],
                                spacing: 16
                            ) {
                                ForEach(projects.agentPage(index: projectPage, size: projectPageSize)) { project in
                                    NavigationLink(value: project.id) { projectCard(project) }
                                        .buttonStyle(.plain)
                                }
                            }
                            AgentListPaginationBar(
                                totalCount: projects.count,
                                page: $projectPage,
                                pageSize: $projectPageSize
                            )
                        }
                    }
                    .padding(26)
                    .frame(maxWidth: 1480)
                    .frame(maxWidth: .infinity)
                }
                .navigationDestination(for: String.self) { projectID in
                    let surveys = viewModel.surveys(projectID: projectID)
                    let fallbackTitle = surveys.first(where: { $0.id == focusedSurveyID })?.title
                        ?? surveys.first?.title
                    if let heading = RequirementSurveyNavigationPolicy.destinationHeading(
                        projectResourceID: projectID,
                        fallbackSurveyTitle: fallbackTitle,
                        projects: projects
                    ) {
                        ProjectRequirementSurveysView(
                            surveys: surveys,
                            submittingSurveyIDs: viewModel.submittingSurveyIDs,
                            showsNavigationBackButton: true,
                            heading: heading,
                            explanation: "填写调研，帮助 AI 理解你的目标、偏好和限制。提交后，AI 会根据你的回答整理需求与后续方案。",
                            requestedSurveyID: focusedSurveyID,
                            followUpClient: client,
                            eventHub: eventHub,
                            onSubmit: viewModel.submit
                        )
                        .navigationTitle(heading)
                    }
                }
            }
            .navigationTitle("需求调研")
            .toolbar {
                Button { Task { await viewModel.load() } } label: {
                    Label("刷新", systemImage: "arrow.clockwise")
                }
                .disabled(viewModel.isLoading)
            }
        }
        .task { await viewModel.activate() }
        .task(id: navigationTarget?.id) { await openRequestedSurvey() }
        .alert(
            "需求调研错误",
            isPresented: Binding(
                get: { viewModel.errorMessage != nil || navigationError != nil },
                set: { if !$0 { viewModel.errorMessage = nil; navigationError = nil } }
            )
        ) {
            Button("好", role: .cancel) { viewModel.errorMessage = nil; navigationError = nil }
        } message: {
            Text(navigationError ?? viewModel.errorMessage ?? "")
        }
    }

    private var overviewHeader: some View {
        let open = viewModel.surveys.filter { $0.status == .open }.count
        let resolved = viewModel.surveys.filter { $0.status == .resolved }.count
        return HStack(spacing: 20) {
            ZStack {
                RoundedRectangle(cornerRadius: 17, style: .continuous)
                    .fill(LinearGradient(
                        colors: [AppPalette.ai, Color.indigo],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    ))
                Image(systemName: "list.clipboard.fill")
                    .font(.system(size: 28, weight: .semibold))
                    .foregroundStyle(.white)
            }
            .frame(width: 64, height: 64)
            .shadow(color: AppPalette.ai.opacity(0.22), radius: 12, y: 5)

            VStack(alignment: .leading, spacing: 6) {
                Text("需求调研").appFont(.largeTitle.weight(.bold))
                Text("了解你的需求，整理目标与后续方案")
                    .appFont(.body)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 20)
            surveyMetric(value: open, title: "待填写", color: AppPalette.ai)
            surveyMetric(value: resolved, title: "已提交", color: .green)
        }
        .padding(24)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay { RoundedRectangle(cornerRadius: 18).stroke(AppPalette.ai.opacity(0.13)) }
        .shadow(color: .black.opacity(0.035), radius: 14, y: 5)
    }

    private func surveyMetric(value: Int, title: String, color: Color) -> some View {
        VStack(alignment: .trailing, spacing: 3) {
            Text("\(value)")
                .appFont(.title2.weight(.bold))
                .monospacedDigit()
                .foregroundStyle(color)
            Text(title).appFont(.caption).foregroundStyle(.secondary)
        }
        .frame(minWidth: 54, alignment: .trailing)
    }

    private func projectCard(_ project: ResourceItem) -> some View {
        let surveys = viewModel.surveys(projectID: project.id)
        let open = surveys.filter { $0.status == .open }.count
        let resolved = surveys.filter { $0.status == .resolved }.count
        let accent: Color = open > 0 ? AppPalette.ai : .green
        return VStack(alignment: .leading, spacing: 16) {
            HStack(alignment: .top, spacing: 12) {
                ZStack {
                    RoundedRectangle(cornerRadius: 11).fill(accent.opacity(0.11))
                    Image(systemName: "folder.fill").foregroundStyle(accent)
                }
                .frame(width: 42, height: 42)
                VStack(alignment: .leading, spacing: 4) {
                    Text(project.title).appFont(.headline).lineLimit(1)
                    Text(surveys.isEmpty ? "暂无需求调研" : "共 \(surveys.count) 张调研单")
                        .appFont(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Image(systemName: "chevron.right").foregroundStyle(.tertiary).padding(.top, 12)
            }
            HStack(spacing: 8) {
                statusBadge("\(open) 待填写", color: AppPalette.ai, isActive: open > 0)
                statusBadge("\(resolved) 已提交", color: .green, isActive: resolved > 0)
            }
            if viewModel.isLoading && surveys.isEmpty { ProgressView().controlSize(.small) }
        }
        .padding(18)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16))
        .overlay { RoundedRectangle(cornerRadius: 16).stroke(accent.opacity(0.14)) }
        .shadow(color: .black.opacity(0.035), radius: 10, y: 4)
    }

    private func statusBadge(_ title: String, color: Color, isActive: Bool) -> some View {
        Text(title)
            .appFont(.caption2.weight(.medium))
            .foregroundStyle(isActive ? color : .secondary)
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .background(isActive ? color.opacity(0.1) : AppPalette.inputSurface.opacity(0.7), in: Capsule())
    }

    @MainActor
    private func openRequestedSurvey() async {
        guard let target = navigationTarget, target.ownerUserID == ownerUserID else { return }
        do {
            let survey = try await client.get(ownerUserID: ownerUserID, surveyID: target.surveyID)
            guard !Task.isCancelled, navigationTarget == target else { return }
            viewModel.includeOpenedSurvey(survey)
            focusedSurveyID = survey.id
            projectPath = [survey.projectResourceID]
            navigationTarget = nil
        } catch {
            guard !Task.isCancelled, navigationTarget == target else { return }
            navigationError = "这张调研暂时无法打开，请刷新列表后重试。"
            navigationTarget = nil
        }
    }
}
