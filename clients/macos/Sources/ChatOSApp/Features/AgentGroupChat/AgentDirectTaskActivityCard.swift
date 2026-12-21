import ChatOSConnector
import ChatOSCore
import SwiftUI

struct AgentDirectTaskActivityCard: View {
    @EnvironmentObject private var model: AppModel
    @State private var showsProcess = false
    let task: LocalAgentDirectTaskActivity

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: task.isTerminal ? "checklist" : "bolt.circle")
                .foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 3) {
                Text(task.title)
                    .font(.callout.weight(.semibold))
                    .lineLimit(2)
                Text(task.projectName + " · " + status)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                if let detail = task.activity?.detail, !detail.isEmpty, detail != status, !task.isTerminal {
                    Text(detail).font(.caption2).foregroundStyle(.secondary).lineLimit(2)
                }
            }
            Spacer(minLength: 10)
            if task.activity != nil {
                Button("查看") { showsProcess = true }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
            }
        }
        .padding(12)
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 10))
        .sheet(isPresented: $showsProcess) {
            if let activity = task.activity {
                AgentDirectTaskProcessSheet(activity: activity)
            }
        }
    }

    private var status: String {
        guard let state = task.taskStatus else {
            return model.localized("正在提交任务", english: "Submitting Task")
        }
        if !task.isTerminal {
            switch task.runStatus {
            case "waiting_user": return model.localized("等待你的回复", english: "Waiting for Your Reply")
            case "waiting_tool_result": return model.localized("正在执行本地工具", english: "Running Local Tools")
            case "retry_scheduled": return model.localized("等待本地重试", english: "Waiting to Retry")
            case "paused": return model.localized("已暂停", english: "Paused")
            case "needs_review": return model.localized("需要检查执行结果", english: "Execution Review Required")
            default: break
            }
        }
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
