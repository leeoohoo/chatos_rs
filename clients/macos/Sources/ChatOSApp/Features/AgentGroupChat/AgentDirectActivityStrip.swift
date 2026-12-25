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

    var running: Bool { available && action == .pause && tasks.contains(where: \.isExecuting) }

    private var state: String {
        if action == .resume, tasks.contains(where: { $0.runStatus != "paused" }) {
            return language.localized("部分任务仍暂停", english: "Some tasks remain paused")
        }
        if action == .resume { return language.localized("已暂停", english: "Paused") }
        if action == .pausing { return language.localized("等待当前操作结束", english: "Waiting for the current operation") }
        if !available || action == .retry { return language.localized("状态暂不可用", english: "Status unavailable") }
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
        Button(action: { showStatus.wrappedValue = true }) {
            HStack(spacing: 8) {
                if running { AgentDirectTaskSpinner() }
                else { Image(systemName: action == .resume ? "pause.circle" : "list.bullet") }
                Text(state).fontWeight(.medium).fixedSize()
                if tasks.count > 1 {
                    Text(language.localized("共 \(tasks.count) 项", english: "\(tasks.count) tasks")).fixedSize()
                }
                if let task = tasks.first(where: \.isExecuting) ?? tasks.first {
                    Text(verbatim: task.title).lineLimit(1).foregroundStyle(.secondary)
                }
                Spacer(minLength: 4)
                Text("运行状态")
                Image(systemName: "chevron.right").font(.caption2)
            }
            .font(.callout)
            .foregroundStyle(Color.accentColor)
            .padding(.horizontal, 18)
            .frame(height: 34)
            .background(Color.accentColor.opacity(0.05))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}
