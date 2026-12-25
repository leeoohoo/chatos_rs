import ChatOSConnector
import ChatOSCore
import SwiftUI

struct PausedWorkActions: View {
    @Environment(\.chatLanguage) private var language
    @ObservedObject var model: AgentDirectChatViewModel
    @ObservedObject var draft: AgentChatComposerState
    let tasks: [LocalAgentDirectTaskActivity]
    @State private var selected: String?
    @State private var confirmingCancel = false

    private var needsSelection: Bool { model.roomWork?.hasTask == true && target == nil }

    private var target: LocalAgentDirectTaskActivity? {
        tasks.count == 1 ? tasks.first : tasks.first { $0.id == selected }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if tasks.count > 1 {
                Picker(language.localized("只修改", english: "Change only"), selection: $selected) {
                    Text(language.localized("选择一项任务", english: "Select a task")).tag(String?.none)
                    ForEach(tasks) { task in
                        Text(task.title + " · " + task.projectName + " · " + task.id.suffix(6)).tag(Optional(task.id))
                    }
                }
            } else {
                Text(target?.title ?? language.localized("当前私聊指令", english: "Current instruction")).lineLimit(1)
            }
            HStack {
                Button(language.localized("按新要求继续", english: "Continue with changes")) { apply(cancel: false) }
                    .buttonStyle(.borderedProminent)
                    .disabled(needsSelection || !ProjectDelivery.changesEnabled || draft.draftMessage.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ||
                              !draft.attachments.isEmpty || draft.draftMessage.count > 4000)
                Button(language.localized("取消选中任务", english: "Cancel selected task"), role: .destructive) {
                    confirmingCancel = true
                }.disabled(needsSelection || !ProjectDelivery.changesEnabled)
                Spacer()
                if tasks.contains(where: { $0.runStatus != "paused" && $0.taskStatus != "unavailable" }) {
                    Button(language.localized("重新暂停全部", english: "Pause all again")) { pauseAll() }
                }
                Button(language.localized("全部按原计划继续", english: "Resume all original plans")) {
                    model.performComposerControl()
                }
            }
            .disabled(model.changingPause)
        }
        .padding(.horizontal, 14).padding(.top, 8)
        .confirmationDialog(language.localized("取消后不会撤销已完成的操作", english: "Completed actions will remain in effect"),
                            isPresented: $confirmingCancel, titleVisibility: .visible) {
            Button(language.localized("确认取消", english: "Confirm cancellation"), role: .destructive) { apply(cancel: true) }
        }
    }

    private func pauseAll() {
        guard let service = model.pauseService, !model.changingPause else { return }
        model.changingPause = true
        Task { @MainActor in
            defer { model.changingPause = false }
            do {
                try await service.setPaused(true, ownerUserID: model.ownerUserID, roomID: model.conversationID)
                model.executionState = .pausing
            } catch { model.errorMessage = error.localizedDescription }
        }
    }

    private func apply(cancel: Bool) {
        guard let service = model.pauseService, !model.changingPause else { return }
        let graph = target?.id
        let text = draft.draftMessage
        model.changingPause = true
        Task { @MainActor in
            defer { model.changingPause = false }
            do {
                try await service.changePausedWork(ownerUserID: model.ownerUserID, roomID: model.conversationID,
                                                   graphID: graph, text: cancel ? nil : text)
                if !cancel && draft.draftMessage == text { draft.draftMessage = "" }
                await model.refreshRoomWork()
                model.executionState = model.roomWork?.isPaused == true ? .pausing : .active
                if model.executionState == .active { model.resumeAfterPause() }
            } catch {
                model.errorMessage = error.localizedDescription
                model.executionState = .pausing
            }
        }
    }
}
