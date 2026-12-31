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

    var isWaitingToRun: Bool {
        guard !isTerminal, let taskStatus else { return false }
        if let runStatus { return runStatus == "queued" }
        return taskStatus == "pending" || taskStatus == "ready"
    }

    func statusTitle(_ language: ChatOSLanguage, available: Bool) -> String {
        if !available && !isTerminal || taskStatus == "unavailable" {
            return language.localized("状态暂不可用", english: "Status unavailable")
        }
        if let title = pauseTitle(language) { return title }
        guard let state = taskStatus else {
            return language.localized("正在提交任务", english: "Submitting Task")
        }
        if runStatus == "needs_review" {
            return language.localized("需要检查执行结果", english: "Execution Review Required")
        }
        if !isTerminal {
            switch runStatus {
            case "queued": return language.localized("排队中", english: "Queued")
            case "waiting_user": return language.localized("等待你的回复", english: "Waiting for Your Reply")
            case "waiting_tool_result": return language.localized("正在执行本地工具", english: "Running Local Tools")
            case "retry_scheduled": return language.localized("等待本地重试", english: "Waiting to Retry")
            default: break
            }
        }
        if state == "running", !isExecuting { return language.localized("状态暂不可用", english: "Status unavailable") }
        if state == "succeeded" { return language.localized("执行已结束", english: "Execution ended") }
        return MessageTaskStatusPresentation.title(forRawStatus: state) { language.localized($0, english: $1) }
    }
}

struct AgentDirectTaskSpinner: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Group {
            if reduceMotion {
                Image(systemName: "play.circle.fill")
            } else {
                // Keep animation inside the native indicator. A TimelineView here
                // repeatedly invalidates the enclosing chat tab's size constraints.
                ProgressView()
                    .progressViewStyle(.circular)
                    .controlSize(.small)
                    .tint(.accentColor)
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
    @State private var cancelTarget: LocalAgentDirectTaskActivity?
    @State private var cancelling = false
    @State private var cancellationFailed = false
    let task: LocalAgentDirectTaskActivity
    let owner: String
    let agentID: String
    let source: String
    let present: (AgentTaskDetail) -> Void
    let reload: () async -> Void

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
                Button { present(.source(task, source)) } label: {
                    Label(source, systemImage: "text.bubble").lineLimit(1)
                }
                .font(.caption)
                .buttonStyle(.link)
                .help(model.localized("查看原消息", english: "View original message"))
                if statusAvailable, task.runStatus != "paused", let detail = task.activity?.detail, !detail.isEmpty, detail != status, !task.isTerminal {
                    Text(detail).font(.caption2).foregroundStyle(.secondary).lineLimit(2)
                }
            }
            Spacer(minLength: 10)
            if statusAvailable, task.canCancel, model.directProjectTasks != nil {
                Button(role: .destructive) { cancelTarget = task } label: {
                    Text(cancelling ? model.localized("取消中…", english: "Cancelling…") :
                        (task.taskStatus == "running" ? model.localized("停止并取消", english: "Stop and Cancel")
                                                     : model.localized("取消任务", english: "Cancel Task")))
                }
                .disabled(cancelling)
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
            if task.isTerminal {
                Button("报告") { present(.report(task)) }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
            }
            if let activity = task.activity {
                Button("查看") { present(.process(activity)) }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
            }
        }
        .padding(12)
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 10))
        .alert(model.localized("确认取消任务？", english: "Cancel Task?"),
               isPresented: Binding(get: { cancelTarget != nil }, set: { if !$0 { cancelTarget = nil } }),
               presenting: cancelTarget) { target in
            Button(model.localized("取消任务", english: "Cancel Task"), role: .destructive) {
                cancel(target)
            }
            Button(model.localized("保留任务", english: "Keep Task"), role: .cancel) {}
        } message: { target in
            Text(target.title + "\n" + target.projectName + " · " + source + "\n\n" + model.localized(
                "只停止这条任务，其他任务的状态保持不变。已发出的命令和已完成的操作不会自动撤销。",
                english: "Only this task will stop. Commands already issued and completed actions cannot be undone automatically."
            ))
        }
        .alert(model.localized("无法确认取消", english: "Cancellation Unconfirmed"), isPresented: $cancellationFailed) {
            Button(model.localized("知道了", english: "OK"), role: .cancel) {}
        } message: {
            Text(model.localized("任务状态可能已变化，请核对刷新后的状态。", english: "The task may have changed. Check its refreshed status."))
        }
    }

    private func cancel(_ target: LocalAgentDirectTaskActivity) {
        guard !cancelling, statusAvailable, target.id == task.id, target.version == task.version,
              model.authenticatedUserID == owner, let service = model.directProjectTasks else {
            cancellationFailed = true
            return
        }
        cancelling = true
        Task {
            defer { cancelling = false }
            do {
                try await service.cancelActivity(ownerUserID: owner, agentID: agentID, activity: target)
            } catch {
                cancellationFailed = true
            }
            await reload()
        }
    }

    private var status: String {
        task.statusTitle(model.interfaceLanguage, available: statusAvailable)
    }
}

// A live row can be replaced by an archive row with the same ID and no
// activity. Keep the selected route on the panel, independent of lazy rows.
enum AgentTaskDetail: Identifiable {
    case process(PetActivity)
    case report(LocalAgentDirectTaskActivity)
    case source(LocalAgentDirectTaskActivity, String)

    var id: String {
        switch self {
        case .process(let activity): "process:" + activity.id
        case .report(let task): "report:" + task.id
        case .source(let task, _): "source:" + task.id
        }
    }
}

struct AgentTaskDetailPresenter: ViewModifier {
    @Binding var selection: AgentTaskDetail?
    let owner: String
    let agentID: String
    let loadTask: (PetActivity) async throws -> MessageTask

    func body(content: Content) -> some View {
        content.sheet(item: $selection) { detail in
            switch detail {
            case .process(let activity):
                AgentDirectTaskProcessSheet(activity: activity, loadTask: loadTask)
            case .report(let task):
                AgentDirectReportSheet(task: task, owner: owner, agentID: agentID)
            case .source(let task, let source):
                AgentTaskSourceSheet(owner: owner, task: task, source: source)
            }
        }
        .onChange(of: [owner, agentID]) { selection = nil }
    }
}

private struct AgentDirectTaskProcessSheet: View {
    @Environment(\.dismiss) private var dismiss
    let activity: PetActivity
    let loadTask: (PetActivity) async throws -> MessageTask

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Spacer()
                Button("关闭") { dismiss() }
                    .keyboardShortcut(.cancelAction)
            }
            .padding(12)
            Divider()
            PetTaskProcessInlineView(activity: activity, onLoadTask: loadTask)
        }
        .frame(width: 680, height: 520)
    }
}

private struct AgentTaskSourceSheet: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss
    let owner: String
    let task: LocalAgentDirectTaskActivity
    let source: String
    @State private var message: ProjectAgentMessage?
    @State private var unavailable = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(source).font(.headline)
                Spacer()
                Button(model.localized("关闭", english: "Close")) { dismiss() }
                    .keyboardShortcut(.cancelAction)
            }
            Text(task.projectName + " · " + task.title).foregroundStyle(.secondary)
            Divider()
            if let message, model.authenticatedUserID == owner {
                let sender = message.senderKind == .human ? model.localized("我", english: "Me") : "Agent"
                let date = Date(timeIntervalSince1970: Double(message.createdAtUnixMs) / 1000)
                Text(sender + " · " + date.formatted()).font(.caption).foregroundStyle(.secondary)
                ScrollView {
                    VStack(alignment: .leading, spacing: 10) {
                        Text(verbatim: message.content).textSelection(.enabled)
                        if !message.attachmentItems.isEmpty {
                            AgentMessageAttachmentChips(ownerUserID: owner, roomID: message.roomID, messageID: message.id,
                                creatorName: sender, isAgent: message.senderKind == .agent,
                                attachments: message.attachmentItems, thumbnailsByID: [:], service: model.agentGroupChatService)
                        }
                    }.frame(maxWidth: .infinity, alignment: .leading)
                }
            } else if unavailable || model.authenticatedUserID != owner {
                Text(model.localized("原消息不可用", english: "Original message unavailable"))
            } else {
                ProgressView()
            }
            Spacer(minLength: 0)
        }
        .padding(20)
        .frame(width: 520, height: 360)
        .task(id: task.id) {
            guard model.authenticatedUserID == owner else { return }
            message = try? await model.agentGroupChatService.store().message(
                ownerUserID: owner, roomID: task.roomID, messageID: task.sourceMessageID
            )
            unavailable = message == nil
        }
    }
}
