import ChatOSAgentRuntime
import ChatOSConnector
import ChatOSCore
import SwiftUI

/// Todo runs and background tasks have separate histories. Only live work
/// takes precedence over the executor's last recorded trigger.
struct AgentExecutionOverview {
    let running: Bool
    let status: String
    let detail: String?

    init?(tasks: [LocalAgentDirectTaskActivity], available: Bool, runningTodos: Int, language: ChatOSLanguage) {
        var count = runningTodos
        var queued = 0
        var executingTitle: String?
        var queuedTitle: String?
        var other: LocalAgentDirectTaskActivity?
        if available {
            for task in tasks where !task.isTerminal {
                if task.isExecuting && task.runStatus != "pausing" {
                    count += 1
                    if executingTitle == nil { executingTitle = task.title }
                } else if task.isWaitingToRun {
                    queued += 1
                    if queuedTitle == nil { queuedTitle = task.title }
                } else if other == nil {
                    other = task
                }
            }
        }
        running = count > 0
        var labels: [String] = []
        if running {
            labels.append(language.localized("执行中 \(count) 项", english: "\(count) running"))
        }
        if queued > 0 {
            labels.append(language.localized("等待执行 \(queued) 项", english: "\(queued) queued"))
        }
        if labels.isEmpty {
            guard other != nil || !available else { return nil }
            status = other?.statusTitle(language, available: available)
                ?? language.localized("状态暂不可用", english: "Status unavailable")
        } else {
            status = labels.joined(separator: " · ")
        }
        if running {
            detail = executingTitle ?? language.localized("正在执行 Todo", english: "Running Todo")
        } else {
            detail = queuedTitle ?? other?.title
        }
    }
}

enum AgentRunUsagePresentation {
    static func label(_ usage: AgentUsage?, modelCalls: Int) -> String {
        guard let usage, usage.requests > 0 || usage.inputTokens > 0 || usage.outputTokens > 0 else {
            return "未返回用量"
        }
        // Provider input counts include cached tokens.
        let total = usage.inputTokens + usage.outputTokens
        let coverage = usage.requests > 0 && usage.requests < modelCalls ? " · 仅 \(usage.requests) 次请求返回用量" : ""
        return "\(total) · 输入 \(usage.inputTokens)（含缓存 \(usage.cachedTokens)） · 输出 \(usage.outputTokens)\(coverage)"
    }
}

enum AgentProfileEditorTarget: Identifiable {
    case create
    case edit(LocalAgentProfile)

    var id: String {
        switch self {
        case .create: "new-agent"
        case let .edit(profile): profile.id
        }
    }
}
struct AgentManagementView<Chat: View>: View {
    @EnvironmentObject private var model: AppModel
    @ObservedObject var viewModel: AgentGroupChatWorkspaceViewModel
    let agent: LocalAgentProfile
    let ownerUserID: String
    @ViewBuilder let chat: ([LocalAgentDirectTaskActivity]) -> Chat

    private enum Tab: Hashable {
        case chat, activity, details
    }

    @State private var selectedTab = Tab.chat
    @State private var editorTarget: AgentProfileEditorTarget?
    @State private var taskDetail: AgentTaskDetail?
    @State private var preparingEditorTargetID: String?
    @State private var runToAbandon: AgentGroupChatWorkspaceViewModel.TriggerRunPresentation?
    @State private var agentPendingDeletion: LocalAgentProfile?
    @State private var expandedRunIDs: Set<UUID> = []
    @State private var directTasks: [LocalAgentDirectTaskActivity] = []
    @State private var archivedTasks: [LocalAgentDirectTaskActivity] = []
    @State private var archiveUnavailable = false
    @State private var archiveTotal = 0
    @State private var activityScope: [String] = []
    private var currentTasks: [LocalAgentDirectTaskActivity] {
        activityScope == [ownerUserID, agent.id] ? directTasks : []
    }
    private var taskHistory: [LocalAgentDirectTaskActivity] {
        let ids = Set(directTasks.map(\.id))
        return directTasks.agentPage(index: directTaskPage, size: activityPageSize)
            + archivedTasks.filter { !ids.contains($0.id) }
    }
    @State private var directTaskPage = 0
    @State private var triggerRunPage = 0
    @State private var taskStatusUnavailable = false
    @State private var taskRefreshGeneration = 0
    private let activityPageSize = 10

    var body: some View {
        TabView(selection: $selectedTab) {
            chat(currentTasks)
                .tabItem { Text("聊天") }
                .tag(Tab.chat)

            triggerRunsPanel
                .tabItem { Text("运行状态") }
                .tag(Tab.activity)

            ScrollView {
                agentDetails
                    .frame(maxWidth: 650)
                    .padding(18)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .task { await viewModel.loadModelCatalogIfNeeded() }
            .tabItem { Text("详情") }
            .tag(Tab.details)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .environment(\.directTaskStatusAvailable, !taskStatusUnavailable)
        .environment(\.directTaskStatusSelection, Binding(
            get: { selectedTab == .activity },
            set: { show in
                if show {
                    directTaskPage = 0
                    selectedTab = .activity
                }
            }
        ))
        .task(id: selectedTab) {
            guard !Task.isCancelled else { return }
            if selectedTab == .activity {
                await viewModel.selectAgent(agent.id)
            } else {
                viewModel.closeActivity(for: agent.id)
            }
        }
        .onDisappear { viewModel.closeActivity(for: agent.id) }
        .task(id: [ownerUserID, agent.id, String(describing: selectedTab), String(directTaskPage)]) {
            guard !Task.isCancelled else { return }
            taskRefreshGeneration += 1
            if activityScope != [ownerUserID, agent.id] {
                directTasks = []
                taskStatusUnavailable = false
                archivedTasks = []
                archiveTotal = 0
                directTaskPage = 0
                activityScope = [ownerUserID, agent.id]
            }
            if selectedTab == .details { return }
            if selectedTab == .chat { directTasks.removeAll(where: \.isTerminal) }
            await observeDirectTasks()
        }
        .modifier(AgentTaskDetailPresenter(selection: $taskDetail, owner: ownerUserID,
                                           agentID: agent.id, loadTask: model.loadPetTask))
        .sheet(item: $editorTarget) { target in
            AgentProfileEditorSheet(
                viewModel: viewModel,
                target: target
            )
        }
        .confirmationDialog(
            "删除这个 Agent？",
            isPresented: Binding(
                get: { agentPendingDeletion != nil },
                set: { if !$0 { agentPendingDeletion = nil } }
            ),
            titleVisibility: .visible
        ) {
            Button(model.localized("删除 Agent", english: "Delete Agent"), role: .destructive) {
                guard let agent = agentPendingDeletion else { return }
                agentPendingDeletion = nil
                Task { await viewModel.deleteAgent(agent) }
            }
            Button("取消", role: .cancel) { agentPendingDeletion = nil }
        } message: {
            Text(model.localized(
                "Agent 会从列表和现有群聊中移除，未完成的任务与运行会停止，主动巡检会关闭；历史消息、运行记录和审计数据仍保留在本机。",
                english: "The Agent will be removed from the list and existing teams. Unfinished tasks and runs will stop, and proactive checks will be disabled. Messages, run history, and audit data remain on this Mac."
            ))
        }
        .confirmationDialog(
            "结束这次运行？",
            isPresented: Binding(
                get: { runToAbandon != nil },
                set: { if !$0 { runToAbandon = nil } }
            ),
            titleVisibility: .visible
        ) {
            Button("结束运行", role: .destructive) {
                guard let item = runToAbandon,
                      let deliveryID = item.delivery?.id else { return }
                runToAbandon = nil
                Task {
                    await viewModel.abandonRun(
                        deliveryID: deliveryID,
                        projectID: item.summary.projectID
                    )
                }
            }
            Button("取消", role: .cancel) { runToAbandon = nil }
        } message: {
            Text("运行会标记为失败并释放 Agent 队列；检查点和事件记录仍会保留。")
        }
    }

    private var agentDetails: some View {
        AgentProfileDetails(
            agent: agent,
            modelAvailability: .resolve(
                id: agent.draft.modelConfigID, models: viewModel.availableModels,
                catalogStatus: viewModel.modelCatalogStatus
            ),
            isPreparingEditor: preparingEditorTargetID == agent.id,
            isDeleting: viewModel.deletingAgentIDs.contains(agent.id),
            onEdit: { openEditor(.edit(agent)) },
            onDelete: { agentPendingDeletion = agent }
        )
        .equatable()
    }
    @ViewBuilder
    private var triggerRunsPanel: some View {
        if viewModel.selectedAgentID == agent.id {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Text(agent.draft.name)
                        .font(.headline)
                    Spacer()
                    if viewModel.isLoadingTriggerRuns {
                        ProgressView().controlSize(.small)
                    }
                    Button("刷新", systemImage: "arrow.clockwise") {
                        Task {
                            await viewModel.loadTriggerRuns()
                            await reloadDirectTasks()
                        }
                    }
                    .buttonStyle(.borderless)
                }

                HStack(spacing: 10) {
                    laneOverviewCard(
                        lane: .manager,
                        title: "沟通层",
                        subtitle: "处理消息、记忆与任务调度",
                        systemImage: "bubble.left.and.bubble.right"
                    )
                    laneOverviewCard(
                        lane: .executor,
                        title: "执行层",
                        subtitle: "执行 Todo、工具与 Plugin",
                        systemImage: "hammer"
                    )
                }

                if taskStatusUnavailable {
                    Label("暂时无法读取后台任务状态", systemImage: "exclamationmark.circle")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                if archiveUnavailable { Text("历史报告暂时无法读取").foregroundStyle(.secondary) }
                let tasks = activityScope == [ownerUserID, agent.id] ? taskHistory : []
                if tasks.isEmpty, viewModel.triggerRuns.isEmpty, !viewModel.isLoadingTriggerRuns {
                    ContentUnavailableView(
                        "还没有运行记录",
                        systemImage: "bolt.horizontal.circle",
                        description: Text("Agent 开始处理消息或任务后，会显示在这里。")
                    )
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 10) {
                            if !tasks.isEmpty {
                                activitySectionHeader("后台任务", count: directTasks.count + archiveTotal, page: $directTaskPage)
                                ForEach(tasks) { task in
                                    AgentDirectTaskActivityCard(
                                        task: task, owner: ownerUserID, agentID: agent.id,
                                        source: taskSource(task), present: { taskDetail = $0 }
                                    ) {
                                        await reloadDirectTasks()
                                    }
                                }
                            }
                            if !viewModel.triggerRuns.isEmpty {
                                activitySectionHeader(
                                    "通讯与群聊记录", count: viewModel.triggerRuns.count, page: $triggerRunPage
                                )
                                .padding(.top, tasks.isEmpty ? 0 : 8)
                                ForEach(viewModel.triggerRuns.agentPage(index: triggerRunPage, size: activityPageSize)) { item in
                                    triggerRunCard(item)
                                }
                            }
                        }
                    }
                }
            }
            .padding(18)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        } else {
            ProgressView()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func taskSource(_ task: LocalAgentDirectTaskActivity) -> String {
        if let room = viewModel.rooms.first(where: { $0.id == task.roomID }) {
            return model.localized("群聊", english: "Group") + " · " + room.draft.name
        }
        if viewModel.directConversations.contains(where: { $0.id == task.roomID }) {
            return model.localized("私聊", english: "Direct") + " · " + agent.draft.name
        }
        return model.localized("历史会话", english: "Past conversation")
    }

    private func activitySectionHeader(_ title: LocalizedStringKey, count: Int, page: Binding<Int>) -> some View {
        HStack {
            Text(title).font(.headline)
            Spacer()
            if count > activityPageSize {
                AgentListPaginationBar(
                    totalCount: count,
                    page: page,
                    pageSize: .constant(activityPageSize),
                    pageSizeOptions: [activityPageSize]
                )
                .fixedSize()
            }
        }
        .onChange(of: count, initial: true) { _, count in
            if count <= activityPageSize, page.wrappedValue != 0 {
                page.wrappedValue = 0
            }
        }
    }

    private func observeDirectTasks() async {
        guard model.directProjectTasks != nil else { await reloadDirectTasks(); return }
        guard let eventHub = model.localAgentEventHub else {
            await reloadDirectTasks()
            return
        }
        let changes = await model.agentGroupChatService.changes(ownerUserID: ownerUserID)
        let updates = await eventHub.updates()
        let coalescer = AgentChangeRefreshCoalescer(delay: .milliseconds(280)) {
            await reloadDirectTasks()
        }
        let chatChanges = Task {
            for await change in changes where change.kind == .roomUpdated && (change.requiresFullRefresh || change.agentID == agent.id) {
                coalescer.signal()
            }
        }
        defer {
            chatChanges.cancel()
            coalescer.cancel()
        }
        await reloadDirectTasks()
        for await update in updates where update.ownerUserID == ownerUserID {
            switch update.kind {
            case .reconcile:
                coalescer.signal()
            case let .events(events):
                let runIDs = Set(directTasks.compactMap { $0.activity?.route.runID })
                if events.contains(where: {
                    runIDs.contains($0.runID)
                    || ["task_run_created", "task_graph_written_back", "task_state_reconciled", "task_cancelled"].contains($0.eventType)
                }) {
                    coalescer.signal()
                }
            }
        }
    }

    private func reloadDirectTasks() async {
        guard !Task.isCancelled, selectedTab != .details else { return }
        taskRefreshGeneration += 1
        let generation = taskRefreshGeneration
        let page = directTaskPage
        if let service = model.directProjectTasks {
            do {
                let rows = try await service.activity(ownerUserID: ownerUserID, agentID: agent.id, includeHistory: false)
                guard !Task.isCancelled, taskRefreshGeneration == generation else { return }
                if directTasks != rows { directTasks = rows }
                if taskStatusUnavailable { taskStatusUnavailable = false }
            } catch {
                guard !Task.isCancelled, taskRefreshGeneration == generation else { return }
                if !taskStatusUnavailable { taskStatusUnavailable = true }
            }
        }
        guard selectedTab == .activity else { return }
        let start = page * activityPageSize
        let live = min(activityPageSize, max(0, directTasks.count - start))
        do {
            let store = try await model.agentGroupChatService.store()
            guard !Task.isCancelled, taskRefreshGeneration == generation else { return }
            let archive = try await store.directTaskArchivePage(ownerUserID: ownerUserID, agentID: agent.id,
                offset: max(0, start - directTasks.count), limit: activityPageSize - live)
            guard !Task.isCancelled, taskRefreshGeneration == generation else { return }
            let refreshed = try? await model.directProjectTasks?.refreshBlockedActivities(
                archive.items, owner: ownerUserID, agent: agent.id
            )
            guard !Task.isCancelled, taskRefreshGeneration == generation, page == directTaskPage else { return }
            archiveTotal = archive.total
            archivedTasks = refreshed ?? archive.items
            archiveUnavailable = false
            if start >= directTasks.count + archiveTotal, page > 0 { directTaskPage = 0 }
        } catch {
            if !Task.isCancelled, taskRefreshGeneration == generation {
                archiveUnavailable = true
                archivedTasks = []
            }
        }
    }

    private func triggerRunCard(
        _ item: AgentGroupChatWorkspaceViewModel.TriggerRunPresentation
    ) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            DisclosureGroup(isExpanded: Binding(
                get: { expandedRunIDs.contains(item.id) },
                set: { isExpanded in
                    if isExpanded {
                        expandedRunIDs.insert(item.id)
                        Task { await viewModel.loadTriggerRunDetails(item.id) }
                    } else {
                        expandedRunIDs.remove(item.id)
                        viewModel.releaseTriggerRunDetails(item.id)
                    }
                }
            )) {
                if let details = viewModel.triggerRunDetailsByID[item.id] {
                    triggerRunDetails(item, details: details)
                        .padding(.top, 8)
                } else {
                    ProgressView("正在读取运行详情…")
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.top, 8)
                        .task { await viewModel.loadTriggerRunDetails(item.id) }
                }
            } label: {
                HStack(spacing: 10) {
                    Image(systemName: triggerIcon(item.delivery?.triggerKind))
                        .foregroundStyle(triggerColor(item.summary.status))
                    VStack(alignment: .leading, spacing: 2) {
                        Text("\(laneLabel(item.summary.lane)) · \(runStatusLabel(item.summary.status))")
                            .font(.callout.weight(.medium))
                        Text("\(triggerLabel(item)) · \(item.room?.draft.name ?? "来源会话已移除") · \(formattedTime(item.summary.updatedAtUnixMs))")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Text(runSummary(item))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
            if isActionable(item) {
                Divider()
                HStack(spacing: 8) {
                    if let reason = displayedStopReason(item) {
                        Text(userFacingStopReason(reason))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                    }
                    Spacer()
                    if let deliveryID = item.delivery?.id,
                       viewModel.runActionDeliveryIDs.contains(deliveryID) {
                        ProgressView().controlSize(.small)
                    } else if let deliveryID = item.delivery?.id {
                        Button(item.summary.status == .needsReview
                               ? "重试中断步骤" : "继续运行") {
                            Task {
                                if item.summary.status == .needsReview {
                                    await viewModel.retryInterruptedRun(
                                        deliveryID: deliveryID,
                                        projectID: item.summary.projectID
                                    )
                                } else {
                                    await viewModel.resumeRun(
                                        deliveryID: deliveryID,
                                        projectID: item.summary.projectID
                                    )
                                }
                            }
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                        Button("结束", role: .destructive) {
                            runToAbandon = item
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                }
            }
        }
        .padding(12)
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 10))
    }

    @ViewBuilder
    private func triggerRunDetails(
        _ item: AgentGroupChatWorkspaceViewModel.TriggerRunPresentation,
        details: AgentGroupChatWorkspaceViewModel.TriggerRunDetails
    ) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 18) {
                runFact("运行通道", laneLabel(item.summary.lane))
                runFact("状态", runStatusLabel(item.summary.status))
                runFact("唤醒来源", triggerLabel(item))
                runFact("耗时", durationLabel(item.summary.elapsedSeconds))
                runFact("模型请求", "\(item.summary.modelCalls) 次")
                Spacer(minLength: 0)
            }
            runFact("Token 消耗", AgentRunUsagePresentation.label(
                details.run.checkpoint.usage, modelCalls: item.summary.modelCalls
            ))
            if let content = details.triggerMessage?.content,
               !content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                GroupBox("收到的内容") {
                    Text(content)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .lineLimit(3)
                        .textSelection(.enabled)
                }
            }
            if item.summary.status == .completed, item.summary.lane == .manager,
               details.run.context.selectedProjects != nil {
                let report = details.run.requestReport
                if report != nil || item.delivery?.triggerKind == .directTaskResult || details.run.handledBackgroundTask {
                    AgentRequestReportView(report: report, language: model.interfaceLanguage)
                }
            }
            let historyRetry = details.run.canRetryHistoryLookup
            if let reason = displayedStopReason(item) {
                Label(details.run.historyPauseReason ?? userFacingStopReason(reason),
                      systemImage: "exclamationmark.circle")
                    .font(.callout)
                    .foregroundStyle(triggerColor(item.summary.status))
                    .textSelection(.enabled)
            }
            if item.delivery?.status == .failed, details.run.canRetryUnavailableModel || historyRetry,
               item.room?.status == .active, let deliveryID = item.delivery?.id {
                HStack {
                    Button(historyRetry
                           ? model.localized("刷新群聊并继续", english: "Refresh chats and resume")
                           : model.localized("重试模型请求", english: "Retry model request")) {
                        Task {
                            await viewModel.retryInterruptedRun(deliveryID: deliveryID, projectID: item.summary.projectID)
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .disabled(viewModel.runActionDeliveryIDs.contains(deliveryID))
                    if viewModel.runActionDeliveryIDs.contains(deliveryID) {
                        ProgressView().controlSize(.small)
                    }
                    Text(model.localized("从上次中断处继续，保留已完成的工具结果。",
                                         english: "Resume with completed tool results."))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            if let result = details.run.checkpoint.result
                ?? details.run.checkpoint.completionResult,
               !result.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                GroupBox("处理结果") {
                    Text(LocalizedStringKey(result))
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .lineLimit(5)
                        .textSelection(.enabled)
                }
            }
            if !details.run.events.isEmpty {
                DisclosureGroup("技术诊断 · \(details.run.events.count) 条") {
                    VStack(alignment: .leading, spacing: 8) {
                        ForEach(details.run.events.suffix(12)) { event in
                            VStack(alignment: .leading, spacing: 2) {
                                Text(diagnosticEventLabel(event.kind))
                                    .font(.caption.weight(.medium))
                                Text(verbatim: AgentRunPresentation.detail(event, language: model.interfaceLanguage))
                                    .font(.caption2.monospaced())
                                    .foregroundStyle(.secondary)
                                    .lineLimit(3)
                                    .textSelection(.enabled)
                            }
                        }
                    }
                    .padding(.top, 6)
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            }
        }
    }

    private func triggerLabel(
        _ item: AgentGroupChatWorkspaceViewModel.TriggerRunPresentation
    ) -> String {
        switch item.delivery?.triggerKind {
        case .mention:
            item.room?.conversationKind.isDirect == true ? "私聊消息" : "群聊提及"
        case .defaultAgent:
            switch item.room?.conversationKind {
            case .humanAgentDirect: "私聊消息"
            case .agentAgentDirect: "Agent 私聊"
            case .projectTeam: "群聊消息"
            case nil: "消息唤醒"
            }
        case .agentMention:
            item.room?.conversationKind.isDirect == true ? "Agent 私聊" : "Agent 提及"
        case .heartbeat: "主动巡检"
        case .todo: "Todo 执行"
        case .todoStatus: "Todo 状态"
        case .directTaskResult: "后台任务结果"
        case nil: "系统唤醒"
        }
    }

    private func laneLabel(_ lane: LocalAgentRunLane) -> String {
        switch lane {
        case .manager: "沟通层"
        case .executor: "执行层"
        }
    }

    private func laneOverviewCard(
        lane: LocalAgentRunLane,
        title: String,
        subtitle: String,
        systemImage: String
    ) -> some View {
        let latest = viewModel.triggerRuns.first(where: { $0.summary.lane == lane })
        let overview = lane == .executor ? AgentExecutionOverview(
            tasks: currentTasks, available: !taskStatusUnavailable,
            runningTodos: viewModel.triggerRuns.count { $0.summary.lane == .executor && $0.summary.status == .running },
            language: model.interfaceLanguage
        ) : nil
        let color = overview.map { $0.running ? Color.accentColor : .secondary }
            ?? latest.map { triggerColor($0.summary.status) } ?? .secondary
        let status = overview?.status ?? latest.map { runStatusLabel($0.summary.status) } ?? "暂无运行"
        let detail = overview.map { $0.detail ?? subtitle }
            ?? latest.map { "\(subtitle) · \(formattedTime($0.summary.updatedAtUnixMs))" } ?? subtitle
        return HStack(spacing: 10) {
            Image(systemName: systemImage)
                .font(.title3)
                .foregroundStyle(color)
                .frame(width: 28)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(title).font(.callout.weight(.semibold))
                    Text(status)
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(.secondary)
                }
                Text(detail)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 0)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 9))
        .overlay {
            RoundedRectangle(cornerRadius: 9)
                .stroke(Color.primary.opacity(0.07), lineWidth: 1)
        }
    }

    private func runSummary(
        _ item: AgentGroupChatWorkspaceViewModel.TriggerRunPresentation
    ) -> String {
        if item.summary.hasResult {
            return "已有处理结果"
        }
        switch item.summary.status {
        case .running: return "正在处理"
        case .paused, .needsReview, .limitReached: return "等待处理"
        case .superseded: return model.localized("已由新消息接替", english: "Replaced by a new message")
        case .completed: return "处理完成"
        case .failed: return "未能完成"
        case .ready: return "等待开始"
        }
    }

    private func runFact(_ title: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).font(.caption2).foregroundStyle(.tertiary)
            Text(value).font(.caption.weight(.medium))
        }
    }

    private func durationLabel(_ seconds: Double) -> String {
        guard seconds >= 1 else { return "不足 1 秒" }
        if seconds < 60 { return "\(Int(seconds)) 秒" }
        return "\(Int(seconds) / 60) 分 \(Int(seconds) % 60) 秒"
    }

    private func userFacingStopReason(_ reason: String) -> String {
        if let status = AgentRuntimeError.unavailableHTTPStatus(in: reason) {
            return model.localized("模型服务暂时不可用（HTTP \(status)），请稍后重试。",
                                   english: "The model service is temporarily unavailable (HTTP \(status)). Try again later.")
        }
        if reason.localizedCaseInsensitiveContains("no such column") {
            return "当时本地数据升级未完成，运行已中断；现在可以重试。"
        }
        if reason.localizedCaseInsensitiveContains("cancel") || reason.contains("取消") {
            return "这次运行已取消。"
        }
        if reason.localizedCaseInsensitiveContains("timeout") || reason.contains("超时") {
            return "处理时间较长，这次运行已暂停，可以稍后恢复。"
        }
        return reason
    }

    private func displayedStopReason(
        _ item: AgentGroupChatWorkspaceViewModel.TriggerRunPresentation
    ) -> String? {
        if let reason = item.summary.stopReason?.trimmingCharacters(
            in: .whitespacesAndNewlines
        ), !reason.isEmpty {
            return reason
        }
        return item.summary.diagnosticReason
    }

    private func diagnosticEventLabel(_ kind: String) -> String {
        switch kind {
        case "completion_detected": model.localized("收到本轮处理结果", english: "Turn result received")
        case "completed": model.localized("本轮已结束", english: "Turn ended")
        case "memory_connecting": "准备历史上下文"
        case "memory_connected", "memory_reconnected", "memory_bound": "历史上下文已就绪"
        case "memory_syncing": "保存运行记录"
        case "memory_synced": "运行记录已保存"
        case "model_request": "请求模型"
        case "model_retry": "正在等待重试模型请求"
        case "model_request_timeout": "模型请求超时"
        case "model_service_unavailable": "模型请求暂时失败"
        case "history_retry_authorized": "已确认刷新群聊"
        case "model_retry_authorized": "已确认继续模型请求"
        case "model_response": "模型已响应"
        case "tool_started": "开始使用工具"
        case "tool_completed": "工具执行完成"
        case "tool_rejected": "工具未执行"
        case "needs_review": "运行中断"
        case "retry_authorized": "已确认重试"
        case "resume_failed": "恢复失败"
        case "memory_unavailable": "历史服务暂不可用"
        default: kind.replacingOccurrences(of: "_", with: " ")
        }
    }

    private func isActionable(
        _ item: AgentGroupChatWorkspaceViewModel.TriggerRunPresentation
    ) -> Bool {
        guard item.delivery?.status == .running else { return false }
        return switch item.summary.status {
        case .paused, .needsReview, .limitReached:
            true
        case .ready, .running, .completed, .failed, .superseded:
            false
        }
    }

    private func triggerIcon(_ kind: ProjectAgentDeliveryTriggerKind?) -> String {
        switch kind {
        case .heartbeat: "heart.circle"
        case .todo, .todoStatus: "checklist"
        case .directTaskResult: "arrow.turn.up.left"
        case .mention, .defaultAgent, .agentMention: "bubble.left.and.bubble.right"
        case nil: "bolt.horizontal.circle"
        }
    }

    private func runStatusLabel(_ status: AgentRunCheckpoint.Status) -> String {
        switch status {
        case .ready: "等待"
        case .running: "运行中"
        case .paused: "已暂停"
        case .needsReview: "运行中断"
        case .limitReached: "达到限制"
        case .superseded: model.localized("已由新消息接替", english: "Replaced by a new message")
        case .completed: model.localized("本轮已结束", english: "Turn ended")
        case .failed: "失败"
        }
    }

    private func triggerColor(_ status: AgentRunCheckpoint.Status) -> Color {
        switch status {
        case .completed: .secondary
        case .running: .accentColor
        case .paused, .needsReview, .limitReached: .orange
        case .failed: .red
        case .ready, .superseded: .secondary
        }
    }

    private func formattedTime(_ unixMs: Int64) -> String {
        Date(timeIntervalSince1970: Double(unixMs) / 1_000).formatted(
            date: .abbreviated,
            time: .shortened
        )
    }

    private func openEditor(_ target: AgentProfileEditorTarget) {
        preparingEditorTargetID = target.id
        Task {
            let isReady = await viewModel.prepareAgentEditor()
            guard preparingEditorTargetID == target.id else { return }
            preparingEditorTargetID = nil
            guard isReady else { return }
            editorTarget = target
        }
    }
}
