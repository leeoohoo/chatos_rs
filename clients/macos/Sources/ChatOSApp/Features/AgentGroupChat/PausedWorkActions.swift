import ChatOSConnector
import ChatOSCore
import SwiftUI

enum PausedWorkTarget: Hashable {
    case instruction
    case task(String)

    static func choices(work: DirectRoomWork?, tasks: [LocalAgentDirectTaskActivity],
                        available: Bool) -> [Self] {
        guard let work, work.isPaused else { return [] }
        if !work.hasTask { return work.hasDelivery && tasks.isEmpty ? [.instruction] : [] }
        guard available else { return [] }
        return tasks.compactMap { task in
            guard !task.isTerminal, task.runStatus == "paused", task.taskStatus != "unavailable" else { return nil }
            return .task(task.id)
        }
    }
}

/// A refresh must never silently retarget a draft or a cancellation.
struct PausedWorkSelection {
    var target: PausedWorkTarget?
    private var presented = false

    mutating func update(_ choices: [PausedWorkTarget], taskCount: Int) {
        if let target, !choices.contains(target) { self.target = nil }
        guard !presented, !choices.isEmpty else { return }
        presented = true
        if choices.count == 1 && taskCount <= 1 { target = choices.first }
    }
}

struct PausedWorkActions: View {
    @Environment(\.chatLanguage) private var language
    @Binding var selection: PausedWorkTarget?
    let choices: [PausedWorkTarget]
    let tasks: [LocalAgentDirectTaskActivity]
    let onCancel: (PausedWorkTarget) -> Void
    let onPauseAll: () -> Void

    var body: some View {
        if !ProjectDelivery.changesEnabled {
            Text(language.localized("当前未启用任务修改", english: "Task changes are disabled"))
            Spacer()
        } else {
            if choices.isEmpty {
                Text(language.localized("等待确认暂停的任务", english: "Waiting for paused tasks"))
                    .foregroundStyle(.secondary).lineLimit(1)
            } else if tasks.count > 1 || selection == nil {
                Picker(language.localized("只修改", english: "Change only"), selection: $selection) {
                    Text(language.localized("选择任务", english: "Select a task")).tag(PausedWorkTarget?.none)
                    ForEach(choices, id: \.self) { choice in
                        Text(verbatim: title(choice)).tag(Optional(choice))
                    }
                }
                .frame(maxWidth: 340)
                .accessibilityIdentifier("agent.direct.changeTarget")
            } else if let selection {
                Label(title(selection), systemImage: "pause.circle")
                    .lineLimit(1).truncationMode(.middle).help(title(selection))
            }
            Spacer(minLength: 0)
            Button(role: .destructive) {
                if let selection { onCancel(selection) }
            } label: {
                Text(language.localized("取消选中任务", english: "Cancel selected task"))
            }
            .disabled(selection == nil)
            .fixedSize()
            .accessibilityIdentifier("agent.direct.cancel")
        }
        if tasks.contains(where: { $0.runStatus != "paused" && $0.taskStatus != "unavailable" }) {
            Button(language.localized("重新暂停全部", english: "Pause all again"), action: onPauseAll)
                .fixedSize()
        }
    }

    private func title(_ choice: PausedWorkTarget) -> String {
        if case let .task(id) = choice, let task = tasks.first(where: { $0.id == id }) {
            let label = task.title + " · " + task.projectName
            return tasks.count > 1 ? label + " · " + id.suffix(6) : label
        }
        return language.localized("当前私聊指令", english: "Current instruction")
    }
}
