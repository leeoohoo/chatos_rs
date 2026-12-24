import ChatOSConnector
import ChatOSCore
import SwiftUI

/// Automatic receipts sit on the Agent side without impersonating a new chat reply.
struct AgentDirectTaskUpdatesView: View {
    @Environment(\.chatLanguage) private var language
    @State private var expanded = false
    let updates: AgentTaskUpdates
    let sender: LocalAgentProfile?
    var liveTask: LocalAgentDirectTaskActivity? = nil
    var inspect: (() -> Void)? = nil

    private var latest: DirectTaskNotice { updates.latest }
    private var runStatus: String? { liveTask?.isTerminal == false ? liveTask?.runStatus : nil }
    var isExecuting: Bool { !latest.kind.isFinal && liveTask?.isExecuting == true }

    var body: some View {
        let name = sender?.draft.name ?? "Agent"
        HStack(alignment: .top, spacing: 12) {
            AgentAvatarView(
                name: name,
                data: sender?.draft.avatarData,
                size: AgentAvatarMetrics.message,
                cornerRadius: 20
            )
            VStack(alignment: .leading, spacing: 6) {
                Text(verbatim: name)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                card
            }
        }
    }

    private var card: some View {
        let steps = updates.history
        return VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 8) {
                if isExecuting {
                    AgentDirectTaskSpinner()
                } else {
                    Image(systemName: icon)
                        .foregroundStyle(tint)
                        .accessibilityHidden(true)
                }
                Text(status)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(tint)
                    .fixedSize()
                if let project = latest.project {
                    Text(verbatim: project.name)
                        .lineLimit(1)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Text(time(latest)).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                Spacer(minLength: 4)
                if let inspect {
                    Button(language.localized("执行详情", english: "Task details"), action: inspect)
                        .buttonStyle(.plain)
                        .font(.caption)
                        .foregroundStyle(Color.accentColor)
                }
                if !steps.isEmpty {
                    Button {
                        expanded.toggle()
                    } label: {
                        HStack(spacing: 5) {
                            Text(expanded ? language.localized("收起", english: "Collapse")
                                : language.localized("展开（\(steps.count)）", english: "Updates (\(steps.count))"))
                            Image(systemName: expanded ? "chevron.up" : "chevron.down")
                                .font(.caption2)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(Color.accentColor)
                    .font(.caption)
                    .accessibilityValue(expanded ? language.localized("已展开", english: "Expanded")
                        : language.localized("已收起", english: "Collapsed"))
                }
            }
            Text(verbatim: expanded ? latest.title : updates.headline)
                .font(.callout.weight(.medium))
                .lineLimit(expanded || latest.kind.isFinal ? nil : 2)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
                .help(latest.title)
            if expanded {
                Divider()
                ForEach(steps) { step in
                    HStack(alignment: .top, spacing: 12) {
                        Text(time(step)).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                        VStack(alignment: .leading, spacing: 4) {
                            if step.kind != .progress {
                                Text(statusLabel(step)).font(.caption.weight(.medium)).foregroundStyle(.secondary)
                            }
                            if !step.text.isEmpty { document(step) }
                        }
                    }
                }
            }
            if latest.kind.isFinal && !latest.text.isEmpty {
                Divider()
                document(latest)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 11)
        .frame(maxWidth: latest.kind.isFinal ? 900 : 680, alignment: .leading)
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(Color.primary.opacity(0.08)))
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func document(_ notice: DirectTaskNotice) -> some View {
        MarkdownDocumentView(markdown: notice.text)
            .projectFileLinks(projectIDs: notice.project.map { [$0.id] } ?? [])
    }

    private func time(_ notice: DirectTaskNotice) -> String {
        Date(timeIntervalSince1970: Double(notice.createdAtUnixMs) / 1000)
            .formatted(date: .omitted, time: .shortened)
    }

    private var attention: DirectTaskNotice.StateHint? {
        if isExecuting { return nil }
        return switch runStatus {
        case "waiting_user": .userInput
        case "needs_review": .review
        case "retry_scheduled": .retrying
        case "paused": nil
        default: latest.stateHint
        }
    }

    private var status: String {
        if isExecuting { return language.localized("执行中", english: "Running") }
        switch runStatus {
        case "queued": return language.localized("排队中", english: "Queued")
        case "waiting_user": return language.localized("等你回复", english: "Waiting for you")
        case "paused": return language.localized("已暂停", english: "Paused")
        case "needs_review": return language.localized("需要确认", english: "Needs review")
        case "retry_scheduled": return language.localized("准备重试", english: "Retry scheduled")
        default: break
        }
        return statusLabel(latest)
    }

    private func statusLabel(_ notice: DirectTaskNotice) -> String {
        switch notice.stateHint {
        case .retrying: return language.localized("准备重试", english: "Retry scheduled")
        case .userInput: return language.localized("等你回复", english: "Waiting for you")
        case .review: return language.localized("需要复核", english: "Needs review")
        case nil: break
        }
        return switch notice.kind {
        case .running: language.localized("已开始", english: "Started")
        case .progress: language.localized("任务进展", english: "Progress")
        case .succeeded: language.localized("已完成", english: "Completed")
        case .failed: language.localized("执行失败", english: "Failed")
        case .cancelled: language.localized("已取消", english: "Cancelled")
        case .blocked: language.localized("执行受阻", english: "Blocked")
        }
    }

    private var icon: String {
        if runStatus == "queued" { return "clock" }
        if runStatus == "paused" { return "pause.circle" }
        switch attention {
        case .userInput: return "bubble.left.fill"
        case .review: return "eye.circle"
        case .retrying: return "arrow.clockwise.circle"
        case nil: break
        }
        return switch latest.kind {
        case .running: "play.circle"
        case .progress: "chart.line.uptrend.xyaxis"
        case .succeeded: "checkmark.circle.fill"
        case .failed, .blocked: "exclamationmark.triangle.fill"
        case .cancelled: "minus.circle"
        }
    }

    private var tint: Color {
        if runStatus == "paused" { return .secondary }
        switch attention {
        case .userInput: return .blue
        case .review: return .purple
        case .retrying: return .accentColor
        case nil: break
        }
        return switch latest.kind {
        case .succeeded: .green
        case .failed: .red
        case .blocked: .orange
        case .cancelled: .secondary
        default: .accentColor
        }
    }
}
