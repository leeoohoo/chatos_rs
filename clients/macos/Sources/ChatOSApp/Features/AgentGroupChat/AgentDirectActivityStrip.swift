import ChatOSConnector
import ChatOSCore
import SwiftUI

/// One live indicator for the current private room. The durable room snapshot
/// controls visibility, even when the host is offline or still submitting.
struct AgentDirectActivityStrip: View {
    @Environment(\.directTaskStatusSelection) private var showStatus
    @Environment(\.chatLanguage) private var language
    let tasks: [LocalAgentDirectTaskActivity]
    let action: AgentComposerAction
    let available: Bool

    var hasTask = true
    var isSending = false
    var onControl: (AgentComposerAction) -> Void = { _ in }

    var running: Bool { action == .pause && (!hasTask || (available && tasks.contains(where: \.isExecuting))) }

    private var state: String {
        if action == .resume, tasks.contains(where: { $0.runStatus != "paused" }) {
            return language.localized("部分任务仍暂停", english: "Some tasks remain paused")
        }
        if action == .resume { return language.localized("已暂停", english: "Paused") }
        if action == .pausing { return language.localized("等待当前操作结束", english: "Waiting for the current operation") }
        if (hasTask && !available) || action == .retry { return language.localized("状态暂不可用", english: "Status unavailable") }
        if !hasTask { return language.localized("正在回复", english: "Replying") }
        if running { return language.localized("执行中", english: "Running") }
        if tasks.contains(where: { $0.runStatus == "waiting_user" }) {
            return language.localized("等你回复", english: "Waiting for you")
        }
        if tasks.contains(where: { $0.runStatus == "needs_review" }) {
            return language.localized("需要复核", english: "Needs review")
        }
        if tasks.contains(where: { $0.runStatus == "retry_scheduled" }) {
            return language.localized("准备重试", english: "Retry scheduled")
        }
        if tasks.contains(where: { $0.runStatus == "queued" }) {
            return language.localized("排队中", english: "Queued")
        }
        return language.localized("后台任务", english: "Background tasks")
    }

    var body: some View {
        HStack(spacing: 12) {
            if hasTask {
                Button { showStatus.wrappedValue = true } label: {
                    ViewThatFits(in: .horizontal) {
                        summary(compact: false)
                        summary(compact: true)
                    }
                }
                .buttonStyle(.plain)
                .help(language.localized("查看运行状态", english: "View run status"))
                .accessibilityIdentifier("agent.direct.status")
            } else {
                summary(compact: true)
            }
            if action == .resume || action == .retry {
                if hasTask { Divider().frame(height: 14) }
                Button { onControl(action) } label: {
                    Label(controlTitle, systemImage: action.symbol)
                }
                .buttonStyle(.borderless)
                .fixedSize()
                .disabled(isSending)
                .help(action.help(language))
                .accessibilityIdentifier("agent.direct.\(action)")
            }
        }
        .font(.callout)
        .foregroundStyle(Color.accentColor)
        .padding(.horizontal, 18)
        .frame(height: 34)
        .background(Color.accentColor.opacity(0.05))
    }

    private var controlTitle: String {
        if action == .resume && tasks.count == 1 && available {
            return language.localized("按原计划继续", english: "Resume original plan")
        }
        return action.title(language)
    }

    private func summary(compact: Bool) -> some View {
        HStack(spacing: 8) {
            if running || action == .pausing { AgentDirectTaskSpinner() }
            else { Image(systemName: action == .resume ? "pause.circle" : "list.bullet") }
            Text(state).fontWeight(.medium).layoutPriority(2)
            if tasks.count > 1 {
                Text(language.localized("共 \(tasks.count) 项", english: "\(tasks.count) tasks")).layoutPriority(1)
            }
            if !compact, action != .resume, let task = tasks.first(where: \.isExecuting) ?? tasks.first {
                Text(verbatim: task.title).foregroundStyle(.secondary).frame(idealWidth: 90)
            }
            Spacer(minLength: 4)
            if hasTask {
                if !compact { Text("运行状态").fixedSize() }
                Image(systemName: "chevron.right").font(.caption2)
            }
        }
        .lineLimit(1)
        .frame(height: 34)
        .contentShape(Rectangle())
    }
}
