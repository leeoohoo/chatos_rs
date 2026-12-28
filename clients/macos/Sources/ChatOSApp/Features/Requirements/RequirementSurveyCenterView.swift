import ChatOSConnector
import SwiftUI

enum RequirementSurveyMonitoringPolicy {
    static let eventDebounce = Duration.milliseconds(250)
    static let consistencyCheckInterval = Duration.seconds(300)
    private static let refreshEventTypes: Set<String> = [
        "user_input_requested",
        "requirement_survey_waiting",
        "requirement_survey_resolved", "requirement_survey_projection", "requirement_plan_review_written_back",
        "requirement_survey_removed",
        "requirement_plan_revising", "requirement_plan_dispatch_scheduled", "requirement_plan_saved", "requirement_plan_waiting", "requirement_plan_confirmed",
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
        projects: [ResourceItem],
        contacts: [ResourceItem]
    ) -> String? {
        if let project = projects.first(where: { $0.id == projectResourceID }) {
            return project.title
        }
        if projectResourceID.hasPrefix("conversation:"),
           let conversationID = projectResourceID.split(separator: ":", maxSplits: 1).last,
           let contact = contacts.first(where: { $0.conversationID == String(conversationID) }) {
            return contact.title
        }
        return fallbackSurveyTitle
    }
}

enum RequirementSurveyScopeKind: Hashable {
    case project
    case conversation
    case unavailable
}

struct RequirementSurveyScopeDescriptor: Identifiable, Hashable {
    let id: String
    let title: String
    let kind: RequirementSurveyScopeKind
}

struct RequirementSurveyScopeReference: Equatable {
    let projectResourceID: String
    let sourceConversationID: String
    let fallbackTitle: String
}

enum RequirementSurveyScopePolicy {
    static func descriptors(
        projects: [ResourceItem],
        contacts: [ResourceItem],
        surveys: [RequirementSurveyScopeReference]
    ) -> [RequirementSurveyScopeDescriptor] {
        var descriptors = projects.map {
            RequirementSurveyScopeDescriptor(id: $0.id, title: $0.title, kind: .project)
        }
        var knownIDs = Set(descriptors.map(\.id))

        for survey in surveys where knownIDs.insert(survey.projectResourceID).inserted {
            let isConversation = survey.projectResourceID.hasPrefix("conversation:")
            let contact = contacts.first {
                $0.conversationID == survey.sourceConversationID
                    || $0.conversationID.map { "conversation:\($0)" } == survey.projectResourceID
            }
            descriptors.append(RequirementSurveyScopeDescriptor(
                id: survey.projectResourceID,
                title: contact?.title ?? survey.fallbackTitle,
                kind: isConversation ? .conversation : .unavailable
            ))
        }
        return descriptors
    }
}

@MainActor
private final class RequirementSurveyCenterViewModel: ObservableObject {
    @Published var surveys: [LocalAgentHostRequirementSurvey] = []
    @Published private(set) var openedSurvey: LocalAgentHostRequirementSurvey?
    @Published private(set) var removingSurveyIDs: Set<String> = []
    @Published var submittingSurveyIDs: Set<String> = []
    @Published var isLoading = false
    @Published var errorMessage: String?
    @Published var submissionError: String?

    private let ownerUserID: String
    private let client: NativeLocalAgentRequirementSurveyClient
    private let eventHub: NativeLocalAgentEventHub
    private var eventTask: Task<Void, Never>?
    private var consistencyTask: Task<Void, Never>?
    private var debouncedRefreshTask: Task<Void, Never>?
    private var isRefreshInFlight = false
    private var needsRefresh = false
    private var openedSurveyID: String?
    private var removedSurveyIDs: Set<String> = []

    func includeOpenedSurvey(_ survey: LocalAgentHostRequirementSurvey) {
        openedSurveyID = survey.id
        openedSurvey = survey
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
                let loaded = try await client.list(ownerUserID: ownerUserID)
                if let openedSurveyID {
                    let previous = openedSurvey
                    if let visible = loaded.first(where: { $0.id == openedSurveyID }) {
                        openedSurvey = visible
                    } else {
                        // Keep directly opened records out of the grid, including removed cards.
                        let opened = try? await client.get(ownerUserID: ownerUserID, surveyID: openedSurveyID)
                        if self.openedSurveyID == openedSurveyID, openedSurvey == previous {
                            openedSurvey = opened
                        }
                    }
                }
                // A list request started before removal may still contain the removed card.
                surveys = loaded.filter { !removedSurveyIDs.contains($0.id) }.sorted {
                    ($0.createdAtUnixMs, $0.id) > ($1.createdAtUnixMs, $1.id)
                }
                if showsProgress { errorMessage = nil }
            } catch {
                errorMessage = error.localizedDescription
            }
        } while needsRefresh && !Task.isCancelled
    }

    func remove(_ survey: LocalAgentHostRequirementSurvey) async {
        guard removingSurveyIDs.insert(survey.id).inserted else { return }
        defer { removingSurveyIDs.remove(survey.id) }
        do {
            try await client.remove(ownerUserID: ownerUserID, surveyID: survey.id)
            removedSurveyIDs.insert(survey.id)
            surveys.removeAll { $0.id == survey.id }
            await load(showsProgress: false)
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func submit(
        survey: LocalAgentHostRequirementSurvey,
        answers: [String: LocalAgentJSONValue]
    ) async -> Bool {
        guard submittingSurveyIDs.insert(survey.id).inserted else { return false }
        submissionError = nil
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
            if openedSurveyID == survey.id { openedSurvey = resolution.survey }
            errorMessage = nil
            return true
        } catch {
            submissionError = error.localizedDescription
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
    let contacts: [ResourceItem]
    @Binding private var navigationTarget: RequirementSurveyNavigationTarget?
    @State private var projectPath: [RequirementSurveyScopeDescriptor] = []
    @State private var focusedSurveyID: String?
    @State private var navigationError: String?
    @StateObject private var viewModel: RequirementSurveyCenterViewModel
    @State private var projectPage = 0
    @State private var projectPageSize = 20
    @State private var conversationPage = 0
    @State private var conversationPageSize = 20
    @State private var unavailablePage = 0
    @State private var unavailablePageSize = 20

    init(
        ownerUserID: String,
        projects: [ResourceItem],
        contacts: [ResourceItem],
        client: NativeLocalAgentRequirementSurveyClient,
        eventHub: NativeLocalAgentEventHub,
        navigationTarget: Binding<RequirementSurveyNavigationTarget?> = .constant(nil)
    ) {
        self.projects = projects
        self.contacts = contacts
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

                        if surveyScopes.isEmpty {
                            ContentUnavailableView {
                                Label("暂无需求调研", systemImage: "list.clipboard")
                            } description: {
                                Text("主聊天或任务发起需求调研后，可以在这里统一查看。")
                            }
                            .frame(maxWidth: .infinity, minHeight: 360)
                            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 18))
                        } else {
                            scopeSection(
                                title: "项目",
                                subtitle: "选择项目查看主聊天与任务的调研记录",
                                scopes: surveyScopes.filter { $0.kind == .project },
                                page: $projectPage,
                                pageSize: $projectPageSize
                            )
                            scopeSection(
                                title: "会话",
                                subtitle: "查看联系人会话中发起的需求调研",
                                scopes: surveyScopes.filter { $0.kind == .conversation },
                                page: $conversationPage,
                                pageSize: $conversationPageSize
                            )
                            scopeSection(
                                title: "其他调研",
                                subtitle: "查看来源项目已不在当前列表中的历史调研",
                                scopes: surveyScopes.filter { $0.kind == .unavailable },
                                page: $unavailablePage,
                                pageSize: $unavailablePageSize
                            )
                        }
                    }
                    .padding(26)
                    .frame(maxWidth: 1480)
                    .frame(maxWidth: .infinity)
                }
                .navigationDestination(for: RequirementSurveyScopeDescriptor.self) { scope in
                    let opened = viewModel.openedSurvey.flatMap { $0.projectResourceID == scope.id ? $0 : nil }
                    ProjectRequirementSurveysView(
                        surveys: viewModel.surveys(projectID: scope.id),
                        submittingSurveyIDs: viewModel.submittingSurveyIDs,
                        removingSurveyIDs: viewModel.removingSurveyIDs,
                        showsNavigationBackButton: true,
                        heading: scope.title,
                        explanation: "填写调研，帮助 AI 理解你的目标、偏好和限制。提交后，AI 会根据你的回答整理需求与后续方案。",
                        requestedSurveyID: focusedSurveyID,
                        openedSurvey: opened,
                        followUpClient: client,
                        eventHub: eventHub,
                        onSubmit: viewModel.submit,
                        onRemove: viewModel.remove
                    )
                    .navigationTitle(scope.title)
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
        .onChange(of: projectPath.isEmpty) { _, isEmpty in
            if isEmpty { focusedSurveyID = nil }
        }
        .task { await viewModel.activate() }
        .task(id: navigationTarget?.id) { await openRequestedSurvey() }
        .alert(
            "需求调研错误",
            isPresented: Binding(
                get: { presentedError != nil },
                set: { if !$0 { dismissError() } }
            )
        ) {
            Button("好", role: .cancel) { dismissError() }
        } message: {
            Text(presentedError ?? "")
        }
    }

    private var presentedError: String? {
        navigationError ?? viewModel.submissionError ?? viewModel.errorMessage
    }

    private func dismissError() {
        navigationError = nil
        viewModel.submissionError = nil
        viewModel.errorMessage = nil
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

    private var surveyScopes: [RequirementSurveyScopeDescriptor] {
        RequirementSurveyScopePolicy.descriptors(
            projects: projects,
            contacts: contacts,
            surveys: viewModel.surveys.map {
                RequirementSurveyScopeReference(
                    projectResourceID: $0.projectResourceID,
                    sourceConversationID: $0.sourceConversationID,
                    fallbackTitle: $0.title
                )
            }
        )
    }

    @ViewBuilder
    private func scopeSection(
        title: String,
        subtitle: String,
        scopes: [RequirementSurveyScopeDescriptor],
        page: Binding<Int>,
        pageSize: Binding<Int>
    ) -> some View {
        if !scopes.isEmpty {
            HStack(alignment: .firstTextBaseline) {
                Text(title).appFont(.title2.weight(.semibold))
                Text(subtitle).appFont(.caption).foregroundStyle(.secondary)
                Spacer()
            }

            LazyVGrid(
                columns: [GridItem(.adaptive(minimum: 310, maximum: 480), spacing: 16)],
                spacing: 16
            ) {
                ForEach(scopes.agentPage(index: page.wrappedValue, size: pageSize.wrappedValue)) { scope in
                    NavigationLink(value: scope) { scopeCard(scope) }
                        .buttonStyle(.plain)
                }
            }
            AgentListPaginationBar(
                totalCount: scopes.count,
                page: page,
                pageSize: pageSize
            )
        }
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

    private func scopeCard(_ scope: RequirementSurveyScopeDescriptor) -> some View {
        let surveys = viewModel.surveys(projectID: scope.id)
        let open = surveys.filter { $0.status == .open }.count
        let resolved = surveys.filter { $0.status == .resolved }.count
        let accent: Color = open > 0 ? AppPalette.ai : .green
        return VStack(alignment: .leading, spacing: 16) {
            HStack(alignment: .top, spacing: 12) {
                ZStack {
                    RoundedRectangle(cornerRadius: 11).fill(accent.opacity(0.11))
                    Image(systemName: scope.kind == .conversation ? "bubble.left.and.bubble.right.fill" : "folder.fill")
                        .foregroundStyle(accent)
                }
                .frame(width: 42, height: 42)
                VStack(alignment: .leading, spacing: 4) {
                    Text(scope.title).appFont(.headline).lineLimit(1)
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
            let heading = RequirementSurveyNavigationPolicy.destinationHeading(
                projectResourceID: survey.projectResourceID,
                fallbackSurveyTitle: survey.title,
                projects: projects,
                contacts: contacts
            ) ?? survey.title
            let scope = surveyScopes.first { $0.id == survey.projectResourceID }
                ?? RequirementSurveyScopeDescriptor(
                    id: survey.projectResourceID,
                    title: heading,
                    kind: survey.projectResourceID.hasPrefix("conversation:") ? .conversation : .unavailable
                )
            projectPath = [scope]
            navigationTarget = nil
        } catch {
            guard !Task.isCancelled, navigationTarget == target else { return }
            navigationError = "这张调研暂时无法打开，请刷新列表后重试。"
            navigationTarget = nil
        }
    }
}
