import ChatOSConnector
import ChatOSCore
import SwiftUI

extension EnvironmentValues {
    @Entry var directTaskStatusAvailable = true
    @Entry var directTaskStatusSelection: Binding<Bool> = .constant(false)
}

extension LocalAgentDirectTaskActivity {
    /// A progress receipt can outlive its run. Animate only confirmed live work.
    var isExecuting: Bool {
        guard taskStatus == "running" else { return false }
        switch runStatus {
        case "model_ready", "model_running", "waiting_tool_result", "continuation_ready", "pausing": return true
        default: return false
        }
    }

    func pauseTitle(_ language: ChatOSLanguage) -> String? {
        guard !isTerminal else { return nil }
        switch runStatus {
        case "pausing": return AgentComposerAction.pausing.title(language)
        case "paused": return language.localized("已暂停", english: "Paused")
        default: return nil
        }
    }
}

struct AgentDirectTaskSpinner: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Group {
            if reduceMotion {
                Image(systemName: "play.circle.fill")
            } else {
                TimelineView(.animation(minimumInterval: 1.0 / 30)) { frame in
                    let turn = frame.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 1)
                    Circle()
                        .stroke(Color.accentColor.opacity(0.2), lineWidth: 2)
                        .overlay {
                            Circle().trim(from: 0, to: 0.32)
                                .stroke(style: StrokeStyle(lineWidth: 2, lineCap: .round))
                                .rotationEffect(.degrees(turn * 360))
                        }
                        .padding(1)
                }
            }
        }
        .foregroundStyle(Color.accentColor)
        .frame(width: 15, height: 15)
        .accessibilityHidden(true)
    }
}

struct AgentDirectTaskActivityCard: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.directTaskStatusAvailable) private var statusAvailable
    @State private var showsProcess = false
    @State private var showsReport = false
    let task: LocalAgentDirectTaskActivity
    let owner: String
    let agentID: String

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            if statusAvailable && task.isExecuting {
                AgentDirectTaskSpinner()
            } else {
                Image(systemName: task.isTerminal ? "checklist" : task.runStatus == "paused" ? "pause.circle" : "bolt.circle")
                    .foregroundStyle(.secondary)
            }
            VStack(alignment: .leading, spacing: 3) {
                Text(task.title)
                    .font(.callout.weight(.semibold))
                    .lineLimit(2)
                Text(task.projectName + " · " + status)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                if statusAvailable, task.runStatus != "paused", let detail = task.activity?.detail, !detail.isEmpty, detail != status, !task.isTerminal {
                    Text(detail).font(.caption2).foregroundStyle(.secondary).lineLimit(2)
                }
            }
            Spacer(minLength: 10)
            if task.isTerminal {
                Button("报告") { showsReport = true }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
            }
            if task.activity != nil {
                Button("查看") { showsProcess = true }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
            }
        }
        .padding(12)
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 10))
        .sheet(isPresented: $showsReport) {
            AgentDirectReportSheet(task: task, owner: owner, agentID: agentID)
        }
        .sheet(isPresented: $showsProcess) {
            if let activity = task.activity {
                AgentDirectTaskProcessSheet(activity: activity)
            }
        }
    }

    private var status: String {
        if !statusAvailable && !task.isTerminal {
            return model.localized("状态暂不可用", english: "Status unavailable")
        }
        if let title = task.pauseTitle(model.interfaceLanguage) { return title }
        guard let state = task.taskStatus else {
            return model.localized("正在提交任务", english: "Submitting Task")
        }
        if !task.isTerminal {
            switch task.runStatus {
            case "queued": return model.localized("排队中", english: "Queued")
            case "waiting_user": return model.localized("等待你的回复", english: "Waiting for Your Reply")
            case "waiting_tool_result": return model.localized("正在执行本地工具", english: "Running Local Tools")
            case "retry_scheduled": return model.localized("等待本地重试", english: "Waiting to Retry")
            case "needs_review": return model.localized("需要检查执行结果", english: "Execution Review Required")
            default: break
            }
        }
        if state == "succeeded" { return model.localized("执行已结束", english: "Execution ended") }
        return MessageTaskStatusPresentation.title(forRawStatus: state) { model.localized($0, english: $1) }
    }
}

struct AgentDirectTaskProcessSheet: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss
    let activity: PetActivity

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Spacer()
                Button("关闭") { dismiss() }
            }
            .padding(12)
            Divider()
            PetTaskProcessInlineView(activity: activity, onLoadTask: model.loadPetTask)
        }
        .frame(width: 680, height: 520)
    }
}
