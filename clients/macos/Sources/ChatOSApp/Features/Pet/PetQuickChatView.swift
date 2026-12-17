import ChatOSCore
import SwiftUI
import UniformTypeIdentifiers

struct PetQuickChatView: View {
    @EnvironmentObject private var model: AppModel
    @ObservedObject var interactionState: PetOverlayInteractionState
    let translationViewModel: PetTranslationViewModel
    let notepadViewModel: NotepadViewModel
    let onInspectTaskReply: (TaskReplyInspectorViewModel) -> Void

    var body: some View {
        let resources = model.petQuickChatResources
        let selectedResource = interactionState.selectedQuickChatResourceID.flatMap { selectedID in
            resources.first(where: { $0.id == selectedID })
        }
        let conversation = selectedResource.flatMap { model.petConversation(for: $0) }

        PetQuickChatContentView(
            interactionState: interactionState,
            translationViewModel: translationViewModel,
            notepadViewModel: notepadViewModel,
            resources: resources,
            selectedResource: selectedResource,
            conversation: conversation,
            onDeactivateConversation: { model.deactivatePetConversation($0) },
            onInspectTaskReply: onInspectTaskReply
        )
        .equatable()
    }
}

private struct PetQuickChatContentView: View {
    @ObservedObject var interactionState: PetOverlayInteractionState
    @ObservedObject var translationViewModel: PetTranslationViewModel
    @ObservedObject var notepadViewModel: NotepadViewModel
    let resources: [PetQuickChatResource]
    let selectedResource: PetQuickChatResource?
    let conversation: ConversationSessionViewModel?
    let onDeactivateConversation: (ConversationSessionViewModel) -> Void
    let onInspectTaskReply: (TaskReplyInspectorViewModel) -> Void
    @Environment(\.chatLanguage) private var language

    var body: some View {
        Group {
            if interactionState.isTranslationPresented {
                PetTranslationView(
                    viewModel: translationViewModel,
                    onBack: closeTranslation,
                    onClose: close
                )
            } else if interactionState.isNotepadPresented {
                PetQuickNotepadView(
                    viewModel: notepadViewModel,
                    onBack: closeNotepad,
                    onClose: close
                )
            } else if let selectedResource {
                PetQuickChatConversationView(
                    resource: selectedResource,
                    conversation: conversation,
                    onBack: { interactionState.selectedQuickChatResourceID = nil },
                    onClose: close,
                    onDeactivateConversation: onDeactivateConversation,
                    onInspectTaskReply: onInspectTaskReply
                )
            } else {
                resourceList
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(Color(nsColor: .windowBackgroundColor), in: RoundedRectangle(cornerRadius: 16))
        .overlay {
            RoundedRectangle(cornerRadius: 16)
                .stroke(Color(nsColor: .separatorColor), lineWidth: 1)
        }
        .shadow(color: .black.opacity(0.28), radius: 18, y: 9)
    }

    private var resourceList: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 10) {
                Image(systemName: "message.fill")
                    .foregroundStyle(.tint)
                    .frame(width: 30, height: 30)
                    .background(Color.accentColor.opacity(0.11), in: Circle())
                VStack(alignment: .leading, spacing: 2) {
                    Text(language.localized("快捷聊天", english: "Quick Chat"))
                        .font(.system(size: 14, weight: .semibold))
                    Text(language.localized(
                        "选择快速功能、联系人或常用项目",
                        english: "Choose a quick action, contact, or favorite project"
                    ))
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
                Spacer()
                closeButton
            }
            .padding(14)

            Divider()

            ScrollView {
                LazyVStack(spacing: 8) {
                    translationButton
                    notepadButton

                    ForEach(resources) { resource in
                        resourceButton(resource)
                    }

                    if resources.isEmpty || resources.allSatisfy({ $0.kind == .contact }) {
                        Text(language.localized(
                            resources.isEmpty
                                ? "可直接使用快速翻译；也可在项目设置中添加常用项目。"
                                : "可在项目设置中开启“设为常用项目”。",
                            english: resources.isEmpty
                                ? "Use Quick Translate now, or add favorite projects in Project Settings."
                                : "Enable “Add to Favorite Projects” in Project Settings."
                        ))
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .padding(.top, 10)
                    }
                }
                .padding(12)
            }
        }
    }

    private var translationButton: some View {
        Button {
            interactionState.selectedQuickChatResourceID = nil
            interactionState.isNotepadPresented = false
            interactionState.isTranslationPresented = true
        } label: {
            HStack(spacing: 11) {
                Image(systemName: "translate")
                    .font(.system(size: 15))
                    .foregroundStyle(Color.purple)
                    .frame(width: 34, height: 34)
                    .background(Color.purple.opacity(0.1), in: RoundedRectangle(cornerRadius: 9))
                VStack(alignment: .leading, spacing: 3) {
                    Text(language.localized("快速翻译", english: "Quick Translate"))
                        .font(.system(size: 13, weight: .semibold))
                    Text(language.localized(
                        "粘贴文字、截图或拖入文件",
                        english: "Paste text, screenshots, or drop files"
                    ))
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Image(systemName: "chevron.right")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.tertiary)
            }
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.purple.opacity(0.06), in: RoundedRectangle(cornerRadius: 11))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private var notepadButton: some View {
        Button {
            interactionState.selectedQuickChatResourceID = nil
            interactionState.isTranslationPresented = false
            interactionState.isNotepadPresented = true
        } label: {
            HStack(spacing: 11) {
                Image(systemName: "note.text")
                    .font(.system(size: 15))
                    .foregroundStyle(Color.orange)
                    .frame(width: 34, height: 34)
                    .background(Color.orange.opacity(0.1), in: RoundedRectangle(cornerRadius: 9))
                VStack(alignment: .leading, spacing: 3) {
                    Text(language.localized("快速记事本", english: "Quick Notepad"))
                        .font(.system(size: 13, weight: .semibold))
                    Text(language.localized(
                        "快速记录，与完整记事本同步",
                        english: "Capture notes synced with the full notepad"
                    ))
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Image(systemName: "chevron.right")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.tertiary)
            }
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.orange.opacity(0.06), in: RoundedRectangle(cornerRadius: 11))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func resourceButton(_ resource: PetQuickChatResource) -> some View {
        Button {
            interactionState.isTranslationPresented = false
            interactionState.isNotepadPresented = false
            interactionState.selectedQuickChatResourceID = resource.id
        } label: {
            HStack(spacing: 11) {
                Image(systemName: resource.kind == .contact ? "person.crop.circle.fill" : "folder.fill")
                    .font(.system(size: 15))
                    .foregroundStyle(resource.kind == .contact ? Color.orange : Color.accentColor)
                    .frame(width: 34, height: 34)
                    .background(
                        (resource.kind == .contact ? Color.orange : Color.accentColor).opacity(0.1),
                        in: RoundedRectangle(cornerRadius: 9)
                    )
                VStack(alignment: .leading, spacing: 3) {
                    Text(resource.title)
                        .font(.system(size: 13, weight: .semibold))
                        .lineLimit(1)
                    Text(resource.subtitle ?? language.localized("最近会话", english: "Recent conversation"))
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer()
                if resource.conversationID == nil {
                    ProgressView().controlSize(.small)
                } else {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.tertiary)
                }
            }
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color(nsColor: .controlBackgroundColor).opacity(0.66), in: RoundedRectangle(cornerRadius: 11))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private var closeButton: some View {
        Button(action: close) {
            Image(systemName: "xmark")
                .font(.system(size: 11, weight: .semibold))
                .frame(width: 26, height: 26)
                .background(Color(nsColor: .controlBackgroundColor), in: Circle())
        }
        .buttonStyle(.plain)
        .help(language.localized("关闭", english: "Close"))
    }

    private func close() {
        translationViewModel.cancel()
        interactionState.isTranslationPresented = false
        interactionState.isNotepadPresented = false
        interactionState.selectedQuickChatResourceID = nil
        interactionState.isQuickChatPresented = false
    }

    private func closeTranslation() {
        translationViewModel.cancel()
        interactionState.isTranslationPresented = false
    }

    private func closeNotepad() {
        interactionState.isNotepadPresented = false
    }
}

extension PetQuickChatContentView: @MainActor Equatable {
    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.interactionState === rhs.interactionState
            && lhs.translationViewModel === rhs.translationViewModel
            && lhs.notepadViewModel === rhs.notepadViewModel
            && lhs.resources == rhs.resources
            && lhs.selectedResource == rhs.selectedResource
            && lhs.conversation === rhs.conversation
    }
}

private struct PetQuickChatConversationView: View {
    let resource: PetQuickChatResource
    let conversation: ConversationSessionViewModel?
    let onBack: () -> Void
    let onClose: () -> Void
    let onDeactivateConversation: (ConversationSessionViewModel) -> Void
    let onInspectTaskReply: (TaskReplyInspectorViewModel) -> Void
    @Environment(\.chatLanguage) private var language

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            if let conversation {
                PetQuickChatTimeline(
                    conversation: conversation,
                    onInspectTaskReply: onInspectTaskReply
                )
                Divider()
                PetQuickChatComposer(conversation: conversation)
            } else {
                ContentUnavailableView(
                    language.localized("会话准备中", english: "Preparing Conversation"),
                    systemImage: "ellipsis.message",
                    description: Text(language.localized(
                        "项目会话创建完成后即可在这里发送消息。",
                        english: "You can send messages here once the project conversation is ready."
                    ))
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .onDisappear {
            if let conversation {
                onDeactivateConversation(conversation)
            }
        }
    }

    private var header: some View {
        HStack(spacing: 10) {
            Button(action: onBack) {
                Image(systemName: "chevron.left")
                    .frame(width: 26, height: 26)
                    .background(Color(nsColor: .controlBackgroundColor), in: Circle())
            }
            .buttonStyle(.plain)
            VStack(alignment: .leading, spacing: 2) {
                Text(resource.title)
                    .font(.system(size: 14, weight: .semibold))
                    .lineLimit(1)
                Text(resource.kind == .contact
                     ? language.localized("联系人会话", english: "Contact Conversation")
                     : language.localized("项目会话", english: "Project Conversation"))
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }
            Spacer()
            if let conversation {
                PetQuickChatRefreshIndicator(conversation: conversation)
            }
            Button(action: onClose) {
                Image(systemName: "xmark")
                    .font(.system(size: 11, weight: .semibold))
                    .frame(width: 26, height: 26)
                    .background(Color(nsColor: .controlBackgroundColor), in: Circle())
            }
            .buttonStyle(.plain)
        }
        .padding(13)
    }
}

private struct PetQuickChatRefreshIndicator: View {
    @ObservedObject var conversation: ConversationSessionViewModel

    var body: some View {
        if conversation.isRefreshing {
            ProgressView().controlSize(.small)
        }
    }
}

struct PetQuickChatTaskInspectorView: View {
    @StateObject private var viewModel: TaskReplyInspectorViewModel
    @Environment(\.chatLanguage) private var language
    let selection: TaskReplySelection
    private let onClose: () -> Void
    @State private var confirmsRestart = false
    @State private var confirmsCancellation = false

    init(
        selection: TaskReplySelection,
        viewModel: TaskReplyInspectorViewModel,
        onClose: @escaping () -> Void
    ) {
        self.selection = selection
        self.onClose = onClose
        _viewModel = StateObject(wrappedValue: viewModel)
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            ScrollView {
                TaskReplyInspectorContent(viewModel: viewModel)
                    .padding(20)
            }
        }
        .frame(width: 720, height: 620)
        .background(
            Color(nsColor: .windowBackgroundColor),
            in: RoundedRectangle(cornerRadius: 16)
        )
        .overlay {
            RoundedRectangle(cornerRadius: 16)
                .stroke(Color(nsColor: .separatorColor), lineWidth: 1)
        }
        .task {
            viewModel.update(selection: selection)
            viewModel.load()
        }
        .confirmationDialog(
            language.localized("恢复执行这个任务？", english: "Recover this task?"),
            isPresented: $confirmsRestart,
            titleVisibility: .visible
        ) {
            Button(language.localized("终止当前运行并重新执行", english: "Stop Current Run and Restart"), role: .destructive) {
                viewModel.restartActiveTask()
            }
            Button(language.localized("取消", english: "Cancel"), role: .cancel) {}
        } message: {
            Text(language.localized(
                "之前的点击、导出、授权或文件修改可能已经发生，请确认重复执行是安全的。",
                english: "Earlier clicks, exports, approvals, or file changes may already have happened. Confirm that repeating them is safe."
            ))
        }
        .confirmationDialog(
            language.localized("停止这个任务？", english: "Stop this task?"),
            isPresented: $confirmsCancellation,
            titleVisibility: .visible
        ) {
            Button(language.localized("停止任务", english: "Stop Task"), role: .destructive) {
                viewModel.cancelActiveTask()
            }
            Button(language.localized("取消", english: "Cancel"), role: .cancel) {}
        } message: {
            Text(language.localized(
                "任务和正在运行的插件进程会被终止；已经发生的外部操作不会自动撤销。",
                english: "The task and running plugin process will stop. External actions already performed will not be undone."
            ))
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                Image(systemName: "doc.text.magnifyingglass")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(AppPalette.ai)
                    .frame(width: 32, height: 32)
                    .background(AppPalette.ai.opacity(0.1), in: Circle())
                VStack(alignment: .leading, spacing: 2) {
                    Text(language.localized("任务详情与执行过程", english: "Task Details and Execution"))
                        .font(.system(size: 15, weight: .semibold))
                    Text(viewModel.task?.title ?? language.localized(
                        "正在读取任务信息…",
                        english: "Loading task information…"
                    ))
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                }
                Spacer()
                if viewModel.isLoading || viewModel.isLoadingModelOutput {
                    ProgressView().controlSize(.small)
                }
                if viewModel.canRestartActiveTask || viewModel.canCancelActiveTask {
                    Menu {
                        if viewModel.canRestartActiveTask {
                            Button {
                                confirmsRestart = true
                            } label: {
                                Label(
                                    language.localized("恢复执行", english: "Recover Execution"),
                                    systemImage: "arrow.clockwise.circle"
                                )
                            }
                        }
                        if viewModel.canCancelActiveTask {
                            Button(role: .destructive) {
                                confirmsCancellation = true
                            } label: {
                                Label(
                                    language.localized("停止任务", english: "Stop Task"),
                                    systemImage: "stop.circle"
                                )
                            }
                        }
                    } label: {
                        Image(systemName: "ellipsis.circle")
                    }
                    .menuStyle(.borderlessButton)
                    .fixedSize()
                    .disabled(viewModel.isRestarting || viewModel.isCancelling)
                    .help(language.localized("任务操作", english: "Task Actions"))
                }
                Button {
                    viewModel.refresh()
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .buttonStyle(.plain)
                .help(language.localized("刷新", english: "Refresh"))
                Button(action: onClose) {
                    Image(systemName: "xmark")
                        .font(.system(size: 11, weight: .semibold))
                        .frame(width: 26, height: 26)
                        .background(Color(nsColor: .controlBackgroundColor), in: Circle())
                }
                .buttonStyle(.plain)
                .help(language.localized("关闭", english: "Close"))
            }

            Picker(
                language.localized("查看内容", english: "View"),
                selection: Binding(
                    get: { viewModel.section },
                    set: { viewModel.selectSection($0) }
                )
            ) {
                ForEach(TaskReplyInspectorSection.allCases, id: \.self) { section in
                    Text(section.title(language: language)).tag(section)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
        }
        .padding(16)
    }
}
