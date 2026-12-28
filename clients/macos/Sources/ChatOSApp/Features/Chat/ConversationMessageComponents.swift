import ChatOSCore
import SwiftUI

struct UserTurnMessageView: View {
    let turn: ConversationTurn
    let showsTaskGraph: Bool
    let onOpenProcess: () -> Void
    let onOpenTaskGraph: () -> Void
    var messageOverride: ChatMessage? = nil

    private var message: ChatMessage { messageOverride ?? turn.userMessage }

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "person.crop.circle.fill")
                .foregroundStyle(.secondary)
                .appFont(.title3)
            VStack(alignment: .leading, spacing: 9) {
                HStack {
                    Text("你").appFont(.caption.weight(.semibold))
                    Text(message.createdAt, style: .time)
                        .appFont(.caption2)
                        .foregroundStyle(.tertiary)
                }
                if !message.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    Text(message.text)
                        .textSelection(.enabled)
                }
                if !message.attachments.isEmpty {
                    MessageAttachmentChips(attachments: message.attachments)
                }
                if showsProcess || showsTaskGraph {
                    HStack(spacing: 8) {
                        if showsProcess {
                            Button("查看过程", systemImage: "waveform.path.ecg", action: onOpenProcess)
                                .help("查看这一轮对话的推理、工具调用和中间结果")
                        }
                        if showsTaskGraph {
                            Button("任务图", systemImage: "point.3.connected.trianglepath.dotted", action: onOpenTaskGraph)
                                .help("查看这条用户消息创建的任务图")
                        }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
            }
            .padding(13)
            .background(AppPalette.ai.opacity(0.07), in: RoundedRectangle(cornerRadius: 12))
            .overlay {
                RoundedRectangle(cornerRadius: 12)
                    .stroke(AppPalette.ai.opacity(0.16), lineWidth: 1)
            }
        }
    }

    private var showsProcess: Bool {
        messageOverride == nil && !turn.processEvents.isEmpty
    }

}

struct AssistantReplyView: View {
    let reply: ConversationAssistantReply
    var projectRootPath: String? = nil

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            agentIcon
            VStack(alignment: .leading, spacing: 5) {
                replyHeader
                if let surveyID = reply.requirementActionID ?? reply.planReviewSurveyID {
                    PlanReviewReply(surveyID: surveyID, text: reply.message.text, review: reply.planReviewSurveyID != nil)
                } else {
                    MarkdownDocumentView(
                        markdown: reply.message.text,
                        allowsTextSelection: true
                    )
                }
            }
        }
    }

    var agentIcon: some View {
        Image(systemName: "sparkles")
            .foregroundStyle(AppPalette.ai)
            .appFont(.title3)
    }

    var replyHeader: some View {
        HStack {
            Text("叽咕狸").appFont(.caption.weight(.semibold))
            Text(reply.message.createdAt, style: .time)
                .appFont(.caption2)
                .foregroundStyle(.tertiary)
        }
    }
}

private struct PlanReviewReply: View {
    @EnvironmentObject private var model: AppModel
    let surveyID: String
    let text: String
    let review: Bool

    var body: some View {
        if model.localProjectOwnerUserID != nil {
            VStack(alignment: .leading, spacing: 9) {
                Text(text).appFont(.callout.weight(.medium))
                Button {
                    model.showRequirements(.survey(surveyID))
                } label: {
                    Label(review ? model.localized("审阅方案", english: "Review plan") : model.localized("打开需求与方案", english: "Open requirements"), systemImage: "doc.text.magnifyingglass")
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
            }
            .padding(12)
            .background(AppPalette.ai.opacity(0.08), in: RoundedRectangle(cornerRadius: 10))
        } else {
            MarkdownDocumentView(markdown: text, allowsTextSelection: true)
        }
    }
}

struct TaskGraphDeliveryReplyView: View {
    @Environment(\.chatLanguage) private var language
    let reply: ConversationAssistantReply
    @State private var isExpanded = false

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "shippingbox.fill")
                .foregroundStyle(AppPalette.ai)
                .appFont(.title3)
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text(language.localized("任务组最终交付", english: "Task Group Delivery"))
                        .appFont(.caption.weight(.semibold))
                    Text(reply.message.createdAt, style: .time)
                        .appFont(.caption2)
                        .foregroundStyle(.tertiary)
                    Spacer()
                    StatusCapsule(
                        title: language.localized("已汇总", english: "Delivered"),
                        color: AppPalette.ai
                    )
                }

                if isExpanded || !TaskGraphDeliveryPresentation.shouldCollapse(reply.message.text) {
                    MarkdownDocumentView(
                        markdown: reply.message.text,
                        allowsTextSelection: true
                    )
                } else {
                    Text(TaskGraphDeliveryPresentation.preview(reply.message.text))
                        .appFont(.callout)
                        .foregroundStyle(.primary)
                        .lineLimit(8)
                        .textSelection(.enabled)
                }

                if TaskGraphDeliveryPresentation.shouldCollapse(reply.message.text) {
                    Button {
                        withAnimation(.easeInOut(duration: 0.18)) {
                            isExpanded.toggle()
                        }
                    } label: {
                        Label(
                            isExpanded
                                ? language.localized("收起完整交付", english: "Collapse Full Delivery")
                                : language.localized("展开完整交付", english: "Show Full Delivery"),
                            systemImage: isExpanded ? "chevron.up" : "chevron.down"
                        )
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
            }
            .padding(13)
            .background(AppPalette.ai.opacity(0.055), in: RoundedRectangle(cornerRadius: 12))
            .overlay {
                RoundedRectangle(cornerRadius: 12)
                    .stroke(AppPalette.ai.opacity(0.18), lineWidth: 1)
            }
        }
    }
}

enum TaskGraphDeliveryPresentation {
    static let collapsedCharacterLimit = 1_200
    static let previewCharacterLimit = 800

    static func shouldCollapse(_ text: String) -> Bool {
        text.count > collapsedCharacterLimit || text.split(separator: "\n").count > 14
    }

    static func preview(_ text: String) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count > previewCharacterLimit else { return trimmed }
        return String(trimmed.prefix(previewCharacterLimit))
            .trimmingCharacters(in: .whitespacesAndNewlines) + "…"
    }
}

struct TaskAgentReplyView: View {
    @Environment(\.chatLanguage) private var language
    let reply: ConversationAssistantReply
    var live: ConversationLiveCard? = nil
    let expandedSection: TaskReplyInspectorSection?
    var projectRootPath: String? = nil
    let onToggleInspector: (TaskReplyInspectorSection) -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "sparkles")
                .foregroundStyle(AppPalette.ai)
                .appFont(.title3)
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text("叽咕狸").appFont(.caption.weight(.semibold))
                    Text(reply.message.createdAt, style: .time)
                        .appFont(.caption2)
                        .foregroundStyle(.tertiary)
                    if let live {
                        let title = MessageTaskRunActivityPresentation.title(
                            forTaskStatus: live.status, fallback: live.activity?.kind,
                            localized: { language.localized($0, english: $1) }
                        ) ?? statusTitle(live.status)
                        StatusCapsule(title: title, color: statusColor(live.status))
                        if let start = live.startedAt {
                            Text(start, style: .timer).appFont(.caption.monospacedDigit()).foregroundStyle(.secondary)
                        }
                    } else if let callback = reply.taskCallback {
                        StatusCapsule(title: statusTitle(callback.status), color: statusColor(callback.status))
                    }
                    Spacer()
                }
                if let live {
                    Text(live.title).appFont(.callout.weight(.semibold)).textSelection(.enabled)
                    if let detail = live.activity?.detail
                        ?? MessageTaskRunActivityPresentation.operationLabel(live.activity?.operation) {
                        Text(detail).appFont(.callout).foregroundStyle(.secondary).textSelection(.enabled)
                    }
                } else {
                    MarkdownDocumentView(
                        markdown: reply.message.text,
                        allowsTextSelection: true
                    )
                }
                HStack(spacing: 14) {
                    inspectorButton(
                        title: "执行过程",
                        icon: "waveform.path.ecg",
                        section: .process
                    )
                    inspectorButton(
                        title: "任务详情",
                        icon: "doc.text.magnifyingglass",
                        section: .detail
                    )
                }
            }
        }
    }

    private func inspectorButton(
        title: String,
        icon: String,
        section: TaskReplyInspectorSection
    ) -> some View {
        let isSelected = expandedSection == section
        return Button {
            onToggleInspector(section)
        } label: {
            Label(LocalizedStringKey(title), systemImage: icon)
                .appFont(.caption.weight(.medium))
                .padding(.horizontal, 9)
                .padding(.vertical, 5)
                .foregroundStyle(isSelected ? Color.white : AppPalette.ai)
                .background(
                    isSelected ? AppPalette.ai : AppPalette.ai.opacity(0.07),
                    in: Capsule()
                )
        }
        .buttonStyle(.plain)
        .help(isSelected
              ? language.localized("再次点击收起", english: "Click again to collapse")
              : language.localized("在当前消息下方展开", english: "Expand below the current message"))
    }

    private func statusTitle(_ status: String?) -> String {
        MessageTaskStatusPresentation.title(
            forRawStatus: status,
            localized: { language.localized($0, english: $1) }
        )
    }

    private func statusColor(_ status: String?) -> Color {
        MessageTaskStatusPresentation.color(
            for: MessageTaskPresentationStatus(taskStatus: status)
        )
    }
}
