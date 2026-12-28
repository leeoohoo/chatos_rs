import ChatOSCore
import SwiftUI

struct ConversationTimelineView: View {
    let conversation: ConversationSessionViewModel
    let title: String
    var projectRootPath: String? = nil
    var showsConversationRequirements = false
    @EnvironmentObject private var model: AppModel

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text(title).appFont(.subheadline.weight(.semibold))
                Spacer()
                if showsConversationRequirements {
                    ConversationRequirementButton(conversation: conversation.sessionID).id(conversation.sessionID)
                }
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 12)

            Divider()
            ConversationHistoryStatusView(conversation: conversation)
                .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
                    if conversation.historySource == .localPreview {
                        conversation.refreshLatestSilently()
                    }
                }
            ConversationTimelineContentView(
                conversation: conversation,
                projectRootPath: projectRootPath
            )
            .id(conversation.sessionID)
            .workspaceFill()
            ComposerView(conversation: conversation)
                .padding(16)
        }
        .workspaceFill()
        .background(Color(nsColor: .textBackgroundColor))
        .conversationFileLinks(conversationID: conversation.sessionID, projectRootPath: projectRootPath)
    }
}

private struct ConversationTimelineContentView: View {
    private static let bottomAnchorID = "conversation-timeline-bottom"
    private static let scrollCoordinateSpace = "conversation-timeline-scroll"

    let conversation: ConversationSessionViewModel
    let projectRootPath: String?
    @ObservedObject private var timelineObservationState: ConversationTimelineObservationState
    @Environment(\.chatLanguage) private var language
    @State private var turnProcessPresentation: TurnProcessPresentation?
    @State private var taskWorkspacePresentation: TaskWorkspacePresentation?
    @State private var selectedTaskReply: TaskReplySelection?
    @State private var hasPositionedInitialTimeline = false
    @State private var initialPositionTask: Task<Void, Never>?
    @State private var isPinnedToBottom = true

    init(conversation: ConversationSessionViewModel, projectRootPath: String?) {
        self.conversation = conversation
        self.projectRootPath = projectRootPath
        _timelineObservationState = ObservedObject(
            wrappedValue: conversation.timelineObservationState
        )
    }

    var body: some View {
        let _ = timelineObservationState.revision
        GeometryReader { viewport in
            ZStack {
                // Keep the chat mounted while inspecting a task. Replacing it
                // tears down ScrollViewReader and loses its viewport on return.
                timeline
                    .opacity(isInspectingWorkspace ? 0 : 1)
                    .allowsHitTesting(!isInspectingWorkspace)
                    .accessibilityHidden(isInspectingWorkspace)

                if let presentation = taskWorkspacePresentation {
                    MessageTaskWorkspaceSheet(viewModel: presentation.viewModel) {
                        taskWorkspacePresentation = nil
                    }
                    .id(presentation.turnID)
                } else if let presentation = turnProcessPresentation {
                    TurnProcessSheet(viewModel: presentation.viewModel) {
                        turnProcessPresentation = nil
                    }
                    .id(presentation.turnID)
                }
            }
            // Detail content must fit the existing chat viewport, never resize
            // the parent AppKit window through its intrinsic minimum size.
            .frame(width: viewport.size.width, height: viewport.size.height)
            .clipped()
        }
        .alert(
            language.localized("任务操作失败", english: "Task Action Failed"),
            isPresented: Binding(
                get: {
                    conversation.taskCancellationError != nil
                        || conversation.taskRecoveryError != nil
                },
                set: {
                    if !$0 {
                        conversation.taskCancellationError = nil
                        conversation.taskRecoveryError = nil
                    }
                }
            )
        ) {
            Button(language.localized("好", english: "OK")) {
                conversation.taskCancellationError = nil
                conversation.taskRecoveryError = nil
            }
        } message: {
            Text(conversation.taskRecoveryError ?? conversation.taskCancellationError ?? "")
        }
    }

    private var timeline: some View {
        GeometryReader { viewport in
            ScrollViewReader { proxy in
                ZStack(alignment: .bottom) {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 0) {
                            if conversation.hasOlder {
                                if conversation.isLoadingOlder {
                                    ProgressView(language.localized(
                                        "正在加载更早消息…",
                                        english: "Loading earlier messages…"
                                    ))
                                        .controlSize(.small)
                                        .frame(maxWidth: .infinity)
                                } else {
                                    Button(
                                        language.localized("加载更早消息", english: "Load Earlier Messages"),
                                        systemImage: "arrow.up"
                                    ) {
                                        conversation.loadOlder()
                                    }
                                    .controlSize(.small)
                                    .frame(maxWidth: .infinity)
                                }
                            }

                            if conversation.turns.isEmpty && conversation.unavailableTurnCount == 0 {
                                let preview = conversation.historySource == .localPreview
                                ContentUnavailableView(
                                    language.localized(
                                        preview ? "本机暂无历史记录" : "开始一段新对话",
                                        english: preview ? "No local history" : "Start a new conversation"
                                    ),
                                    systemImage: "bubble.left.and.bubble.right",
                                    description: Text(language.localized(
                                        preview ? "重连后可查看云端记录。" : "这个会话还没有消息。",
                                        english: preview ? "Reconnect to view cloud history." : "This conversation has no messages yet."
                                    ))
                                )
                                .frame(maxWidth: .infinity, minHeight: 300)
                            }

                            ForEach(conversation.timelineItems) { item in
                                timelineRow(item)
                                    .padding(.top, item.spacingBefore)
                            }

                            Color.clear
                                .frame(height: 1)
                                .id(Self.bottomAnchorID)
                                .background {
                                    GeometryReader { bottom in
                                        Color.clear.preference(
                                            key: ConversationTimelineBottomPreferenceKey.self,
                                            value: bottom.frame(
                                                in: .named(Self.scrollCoordinateSpace)
                                            ).maxY
                                        )
                                    }
                                }
                        }
                        .padding(.horizontal, 28)
                        .padding(.vertical, 20)
                    }
                    .coordinateSpace(name: Self.scrollCoordinateSpace)
                    // Nested horizontal scroll views used by Markdown tables and code
                    // blocks can otherwise draw beyond the vertical timeline viewport
                    // on macOS, including across the conversation header and title bar.
                    .clipped()

                    if conversation.unreadNewerCount > 0 || !isPinnedToBottom {
                        Button(
                            conversation.unreadNewerCount > 0
                                ? language.localized(
                                    "\(conversation.unreadNewerCount) 条新消息",
                                    english: "\(conversation.unreadNewerCount) new messages"
                                )
                                : language.localized("回到最新消息", english: "Jump to Latest"),
                            systemImage: "arrow.down"
                        ) {
                            scrollToBottom(using: proxy)
                        }
                        .buttonStyle(.borderedProminent)
                        .padding(.bottom, 10)
                    }

                    if selectedTaskReply != nil {
                        HStack {
                            Spacer()
                            Button(
                                language.localized("收起详情", english: "Collapse Details"),
                                systemImage: "chevron.up"
                            ) {
                                withAnimation(.easeInOut(duration: 0.18)) {
                                    selectedTaskReply = nil
                                }
                            }
                            .buttonStyle(.borderedProminent)
                            .tint(AppPalette.ai)
                            .help(language.localized(
                                "收起当前任务详情或执行过程",
                                english: "Collapse the current task details or execution process"
                            ))
                        }
                        .padding(.horizontal, 16)
                        .padding(.bottom, 10)
                    }
                }
                .onAppear {
                    positionInitialTimeline(using: proxy)
                    applyFocusRequest(using: proxy)
                }
                .onChange(of: isInspectingWorkspace) { _, inspecting in
                    if !inspecting && isPinnedToBottom { scrollToBottomAfterLayout(using: proxy) }
                }
                .onChange(of: timelineUpdateToken) { _, _ in
                    guard !isInspectingWorkspace else { return }
                    guard hasPositionedInitialTimeline else {
                        positionInitialTimeline(using: proxy)
                        return
                    }
                    guard isPinnedToBottom, conversation.unreadNewerCount == 0 else { return }
                    scrollToBottomAfterLayout(using: proxy)
                }
                .onChange(of: conversation.selectedTurnID) { _, selectedTurnID in
                    guard let selectedTurnID else { return }
                    scrollToTurn(selectedTurnID, using: proxy)
                }
                .onChange(of: focusAvailabilityToken) {
                    applyFocusRequest(using: proxy)
                }
                .onPreferenceChange(ConversationTimelineBottomPreferenceKey.self) { bottomY in
                    guard !isInspectingWorkspace else { return }
                    let nextPinned = bottomY <= viewport.size.height + 28
                    guard ConversationViewportPolicy.shouldPublishPinnedState(
                        currentIsPinned: isPinnedToBottom,
                        detectedIsPinned: nextPinned,
                        unreadNewerCount: conversation.unreadNewerCount
                    ) else { return }
                    isPinnedToBottom = nextPinned
                    conversation.setTimelinePinnedToBottom(nextPinned)
                }
                .onDisappear {
                    initialPositionTask?.cancel()
                }
            }
        }
    }

    private struct TimelineUpdate: Equatable {
        var id: String?
        var revision: Int64?
        var count: Int
    }

    private var timelineUpdateToken: TimelineUpdate {
        let item = conversation.timelineItems.last
        let revision: Int64? = switch item {
        case let .reply(turn, _), let .additionalUser(turn, _), let .user(turn, _): turn.revision
        case .prompt, nil: nil
        }
        return TimelineUpdate(id: item?.id, revision: revision, count: conversation.timelineItems.count)
    }

    @ViewBuilder
    private func timelineRow(_ item: ConversationTimelineItem) -> some View {
        switch item {
        case let .user(turn, _):
            UserTurnMessageView(
                turn: turn,
                showsTaskGraph: conversation.hasTaskGraph(for: turn),
                onOpenProcess: { openTurnProcess(for: turn) },
                onOpenTaskGraph: {
                    openTaskWorkspace(for: turn)
                }
            )

        case let .additionalUser(turn, message):
            UserTurnMessageView(
                turn: turn,
                showsTaskGraph: false,
                onOpenProcess: {},
                onOpenTaskGraph: {},
                messageOverride: message
            )

        case let .reply(turn, reply):
            if reply.taskCallback != nil {
                VStack(alignment: .leading, spacing: 14) {
                    TaskAgentReplyView(
                        reply: reply,
                        live: conversation.liveTasks.card(for: reply, turnID: turn.id),
                        expandedSection: expandedSection(for: reply),
                        projectRootPath: projectRootPath,
                        onToggleInspector: { section in
                            toggleTaskReply(turn, reply, section)
                        }
                    )
                    if let selection = expandedSelection(for: turn, reply: reply),
                       let viewModel = conversation.makeTaskReplyInspectorViewModel(
                           selection: selection
                       ) {
                        TaskReplyInlineInspectorView(
                            selection: selection,
                            requestedSection: selection.initialSection,
                            viewModel: viewModel
                        )
                        .padding(.leading, 30)
                        .transition(.opacity.combined(with: .move(edge: .top)))
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                if reply.id.hasPrefix("task-graph:") {
                    TaskGraphDeliveryReplyView(reply: reply)
                } else {
                    AssistantReplyView(reply: reply, projectRootPath: projectRootPath)
                }
            }

        case let .prompt(prompt):
            AskUserPromptCardView(conversation: conversation, prompt: prompt)
                .padding(.leading, 30)
        }
    }

    private func toggleTaskReply(
        _ turn: ConversationTurn,
        _ reply: ConversationAssistantReply,
        _ section: TaskReplyInspectorSection
    ) {
        withAnimation(.easeInOut(duration: 0.18)) {
            if selectedTaskReply?.reply.id == reply.id,
               selectedTaskReply?.initialSection == section {
                selectedTaskReply = nil
            } else {
                selectedTaskReply = TaskReplySelection(
                    turn: turn,
                    reply: reply,
                    initialSection: section
                )
            }
        }
    }

    private func expandedSelection(
        for turn: ConversationTurn,
        reply: ConversationAssistantReply
    ) -> TaskReplySelection? {
        guard selectedTaskReply?.reply.id == reply.id else { return nil }
        return TaskReplySelection(
            turn: turn,
            reply: reply,
            initialSection: selectedTaskReply?.initialSection ?? .detail
        )
    }

    private func expandedSection(
        for reply: ConversationAssistantReply
    ) -> TaskReplyInspectorSection? {
        guard selectedTaskReply?.reply.id == reply.id else { return nil }
        return selectedTaskReply?.initialSection
    }

    private func positionInitialTimeline(using proxy: ScrollViewProxy) {
        guard !hasPositionedInitialTimeline, !conversation.turns.isEmpty else { return }
        hasPositionedInitialTimeline = true
        initialPositionTask?.cancel()
        initialPositionTask = Task { @MainActor in
            await Task.yield()
            guard !Task.isCancelled else { return }
            proxy.scrollTo(Self.bottomAnchorID, anchor: .bottom)
        }
    }

    private func scrollToTurn(_ turnID: String, using proxy: ScrollViewProxy) {
        withAnimation(.easeOut(duration: 0.18)) {
            proxy.scrollTo(turnID, anchor: .bottom)
        }
    }

    private var focusAvailabilityToken: String {
        let requestID = conversation.focusRequest?.id.uuidString ?? "none"
        let turnIDs = conversation.turns.map(\.id).joined(separator: ",")
        let promptIDs = conversation.askUserPrompts.map(\.id).joined(separator: ",")
        return "\(requestID)|\(turnIDs)|\(promptIDs)|\(conversation.hasOlder)|\(conversation.isLoadingOlder)"
    }

    private func applyFocusRequest(using proxy: ScrollViewProxy) {
        guard let request = conversation.focusRequest else { return }

        if let promptID = request.promptID,
           conversation.timelineItems.contains(where: { $0.id == "ask-user-\(promptID)" }) {
            withAnimation(.easeOut(duration: 0.18)) {
                proxy.scrollTo("ask-user-\(promptID)", anchor: .center)
            }
            conversation.consumeFocusRequest(id: request.id)
            return
        }

        let targetTurn = request.turnID.flatMap { turnID in
            conversation.turns.first(where: { $0.id == turnID })
        } ?? request.taskID.flatMap { taskID in
            conversation.turns.first(where: { turn in
                turn.assistantReplies.contains { $0.taskCallback?.taskID == taskID }
            })
        }

        if let targetTurn {
            scrollToTurn(targetTurn.id, using: proxy)
            if request.taskID != nil || request.runID != nil {
                openTaskWorkspace(
                    for: targetTurn,
                    initialTaskID: request.taskID,
                    initialRunID: request.runID
                )
            }
            conversation.consumeFocusRequest(id: request.id)
            return
        }

        if conversation.hasOlder, !conversation.isLoadingOlder {
            conversation.loadOlder()
        } else if request.turnID == nil,
                  request.promptID == nil,
                  request.taskID == nil,
                  request.runID == nil {
            conversation.consumeFocusRequest(id: request.id)
        }
    }

    private func openTaskWorkspace(
        for turn: ConversationTurn,
        initialTaskID: String? = nil,
        initialRunID: String? = nil
    ) {
        guard let viewModel = conversation.makeMessageTaskWorkspaceViewModel(
            for: turn,
            initialTaskID: initialTaskID,
            initialRunID: initialRunID
        ) else { return }
        initialPositionTask?.cancel()
        turnProcessPresentation = nil
        taskWorkspacePresentation = TaskWorkspacePresentation(
            turnID: turn.id,
            viewModel: viewModel
        )
    }

    private var isInspectingWorkspace: Bool {
        taskWorkspacePresentation != nil || turnProcessPresentation != nil
    }

    private func openTurnProcess(for turn: ConversationTurn) {
        guard let viewModel = conversation.makeTurnProcessViewModel(for: turn) else { return }
        initialPositionTask?.cancel()
        taskWorkspacePresentation = nil
        turnProcessPresentation = TurnProcessPresentation(turnID: turn.id, viewModel: viewModel)
    }

    private func scrollToBottom(using proxy: ScrollViewProxy) {
        withAnimation(.easeOut(duration: 0.18)) {
            proxy.scrollTo(Self.bottomAnchorID, anchor: .bottom)
        }
    }

    private func scrollToBottomAfterLayout(using proxy: ScrollViewProxy) {
        initialPositionTask?.cancel()
        initialPositionTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(80))
            guard !Task.isCancelled else { return }
            proxy.scrollTo(Self.bottomAnchorID, anchor: .bottom)
        }
    }

}

private struct ConversationTimelineBottomPreferenceKey: PreferenceKey {
    static let defaultValue = CGFloat.greatestFiniteMagnitude

    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = nextValue()
    }
}

private struct TaskWorkspacePresentation: Identifiable {
    let turnID: String
    let viewModel: MessageTaskWorkspaceViewModel

    var id: String { turnID }
}

private struct TurnProcessPresentation {
    let turnID: String
    let viewModel: TurnProcessViewModel
}
