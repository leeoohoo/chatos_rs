import ChatOSCore
import SwiftUI
import UniformTypeIdentifiers

struct PetQuickChatTimeline: View {
    let conversation: ConversationSessionViewModel
    let onInspectTaskReply: (TaskReplyInspectorViewModel) -> Void
    @ObservedObject private var timelineObservationState: ConversationTimelineObservationState
    @Environment(\.chatLanguage) private var language

    init(
        conversation: ConversationSessionViewModel,
        onInspectTaskReply: @escaping (
            TaskReplyInspectorViewModel
        ) -> Void
    ) {
        self.conversation = conversation
        self.onInspectTaskReply = onInspectTaskReply
        _timelineObservationState = ObservedObject(
            wrappedValue: conversation.timelineObservationState
        )
    }

    var body: some View {
        let _ = timelineObservationState.revision
        ScrollViewReader { proxy in
            ScrollView {
                VStack(spacing: 10) {
                    if conversation.turns.isEmpty {
                        PetQuickChatEmptyState(conversation: conversation)
                    }
                    ForEach(Array(conversation.turns.suffix(6))) { turn in
                        messageBubble(turn.userMessage, isUser: true)
                        if let assistantReply = turn.assistantReplies.last {
                            messageBubble(
                                assistantReply.message,
                                isUser: false,
                                taskSelection: assistantReply.taskCallback == nil
                                    ? nil
                                    : TaskReplySelection(
                                        turn: turn,
                                        reply: assistantReply,
                                        initialSection: .detail
                                    )
                            )
                        } else if let finalAssistantMessage = turn.finalAssistantMessage {
                            messageBubble(finalAssistantMessage, isUser: false)
                        } else if turn.status == .streaming {
                            HStack(spacing: 7) {
                                ProgressView().controlSize(.small)
                                Text(language.localized("正在回复…", english: "Replying…"))
                                    .font(.system(size: 11))
                                    .foregroundStyle(.secondary)
                                Spacer()
                            }
                            .id("assistant-\(turn.id)")
                        }
                    }
                    Color.clear.frame(height: 1).id("pet-chat-bottom")
                }
                .padding(12)
            }
            .onAppear {
                conversation.refreshLatest()
                scrollToBottom(proxy, animated: false)
            }
            .onChange(of: conversation.turns.count) {
                scrollToBottom(proxy, animated: true)
            }
            .onChange(of: conversation.turns.last?.revision) {
                scrollToBottom(proxy, animated: true)
            }
        }
        .frame(maxHeight: .infinity)
        .background(Color(nsColor: .textBackgroundColor).opacity(0.28))
    }

    private func messageBubble(
        _ message: ChatMessage,
        isUser: Bool,
        taskSelection: TaskReplySelection? = nil
    ) -> some View {
        HStack {
            if isUser { Spacer(minLength: 54) }
            VStack(alignment: .leading, spacing: 8) {
                Text(message.text)
                    .font(.system(size: 12))
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)

                if !message.attachments.isEmpty {
                    MessageAttachmentChips(attachments: message.attachments)
                }

                if let taskSelection {
                    Divider()
                    Button {
                        guard let viewModel = conversation.makeTaskReplyInspectorViewModel(
                            selection: taskSelection
                        ) else { return }
                        onInspectTaskReply(viewModel)
                    } label: {
                        Label(
                            language.localized("查看详情与执行过程", english: "View Details and Execution"),
                            systemImage: "doc.text.magnifyingglass"
                        )
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(Color.accentColor)
                    }
                    .buttonStyle(.plain)
                    .help(language.localized(
                        "直接在宠物窗口中查看任务详情和执行过程",
                        english: "View task details and execution without leaving the pet window"
                    ))
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .foregroundStyle(isUser ? Color.white : Color.primary)
            .background(
                isUser ? Color.accentColor : Color(nsColor: .controlBackgroundColor),
                in: RoundedRectangle(cornerRadius: 11)
            )
            .id(message.id)
            if !isUser { Spacer(minLength: 54) }
        }
        .frame(maxWidth: .infinity)
    }

    private func scrollToBottom(_ proxy: ScrollViewProxy, animated: Bool) {
        DispatchQueue.main.async {
            if animated {
                withAnimation(.easeOut(duration: 0.18)) {
                    proxy.scrollTo("pet-chat-bottom", anchor: .bottom)
                }
            } else {
                proxy.scrollTo("pet-chat-bottom", anchor: .bottom)
            }
        }
    }
}

private struct PetQuickChatEmptyState: View {
    @ObservedObject var conversation: ConversationSessionViewModel
    @Environment(\.chatLanguage) private var language

    var body: some View {
        if !conversation.isRefreshing {
            Text(language.localized("还没有聊天记录", english: "No messages yet"))
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
                .padding(.top, 80)
        }
    }
}
