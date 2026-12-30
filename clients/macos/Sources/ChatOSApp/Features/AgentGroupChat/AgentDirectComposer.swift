import ChatOSConnector
import ChatOSCore
import SwiftUI

struct AgentDirectComposer: View {
    @Environment(\.chatLanguage) private var language
    @Environment(\.directTaskStatusAvailable) private var taskStatusAvailable
    @ObservedObject var model: AgentDirectChatViewModel
    @ObservedObject var draft: AgentChatComposerState
    let tasks: [LocalAgentDirectTaskActivity]
    @State private var selection = PausedWorkSelection()
    @State private var cancelTarget: PausedWorkTarget?
    @State private var confirmingResume = false

    private var choices: [PausedWorkTarget] {
        PausedWorkTarget.choices(work: model.roomWork, tasks: tasks, available: taskStatusAvailable)
    }

    private var selected: PausedWorkTarget? {
        guard let target = selection.target, choices.contains(target) else { return nil }
        return target
    }

    var body: some View {
        let action = model.composerAction
        let paused = action == .resume
        let hasTask = model.roomWork?.hasTask == true
        let target = selected
        VStack(spacing: 0) {
            if hasTask || action != .send {
                AgentDirectActivityStrip(tasks: tasks, action: action, available: taskStatusAvailable,
                    hasTask: hasTask, isSending: model.isSending, onControl: control)
            }
            AgentChatComposerView(
                state: draft, isSending: model.isSending,
                onRestoreProjects: model.restoreDraftProjects,
                sendDisabled: paused ? target == nil || !ProjectDelivery.changesEnabled : !model.canSubmit,
                isRevising: paused,
                onPause: action == .pause ? { control(.pause) } : nil,
                placeholder: paused
                    ? language.localized("输入新要求，回车提交…", english: "Enter changes and press Return…")
                    : language.localized("输入消息，或粘贴图片、文档和长文本…",
                                         english: "Type a message or paste images, documents or text…"),
                mentionCandidates: [], onMentionSelected: { _ in },
                onSend: {
                    if paused {
                        guard let target, target == selected else { return }
                        model.changePausedWork(target, cancel: false)
                    } else {
                        Task { await model.sendMessage() }
                    }
                }
            ) {
                if paused {
                    PausedWorkActions(
                        selection: Binding(get: { selected }, set: { selection.target = $0 }),
                        choices: choices, tasks: tasks, onCancel: { cancelTarget = $0 },
                        onPauseAll: { model.pauseRemainingWork() }
                    )
                } else {
                    projectPicker
                }
            }
            .padding(14)
        }
        .onChange(of: paused ? choices : [], initial: true) { _, options in
            if paused { selection.update(options, taskCount: tasks.count) }
        }
        .onChange(of: action) { _, newAction in
            if newAction != .resume {
                cancelTarget = nil
                confirmingResume = false
            }
            if newAction == .send || newAction == .pause { selection = .init() }
        }
        .confirmationDialog(language.localized("全部按原计划继续？", english: "Resume all original plans?"),
                            isPresented: $confirmingResume, titleVisibility: .visible) {
            Button(AgentComposerAction.resume.title(language)) {
                model.performComposerControl(.resume, confirmed: true)
            }
            Button(language.localized("保持暂停", english: "Stay paused"), role: .cancel) {}
        } message: {
            Text(language.localized("所有暂停的任务都会继续。输入框中的草稿会保留，不会应用到任务。",
                                    english: "All paused tasks will resume. Your draft will stay here and won't be applied."))
        }
        .confirmationDialog(language.localized("取消后不会撤销已完成的操作", english: "Completed actions will remain in effect"),
                            isPresented: Binding(get: { cancelTarget != nil }, set: { if !$0 { cancelTarget = nil } }),
                            titleVisibility: .visible, presenting: cancelTarget) { target in
            Button(language.localized("确认取消", english: "Confirm cancellation"), role: .destructive) {
                guard selected == target else { return }
                model.changePausedWork(target, cancel: true)
            }
        }
    }

    private func control(_ action: AgentComposerAction) {
        if action == .resume && (draft.hasDraft || tasks.count > 1 || (model.roomWork?.hasTask == true && selected == nil)) {
            confirmingResume = true
        } else {
            model.performComposerControl(action)
        }
    }

    private var projectPicker: some View {
        let computerReadWrite = model.conversation?.defaultAgentID
            .flatMap { model.profilesByID[$0] }?.draft.permissionIDs.contains(LocalAgentPermission.computerFileReadWrite) == true
        return AgentMessageProjectPicker(viewModel: model, computerReadWrite: computerReadWrite)
    }
}
