import ChatOSConnector
import ChatOSCore
import SwiftUI

struct AgentDirectReportSheet: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss
    let task: LocalAgentDirectTaskActivity
    let owner: String
    let agentID: String
    @State private var report: AgentTaskUpdates?
    @State private var issue: String?

    var body: some View {
        VStack {
            HStack {
                Text("任务报告").font(.headline)
                Spacer()
                Button("关闭") { dismiss() }
                    .keyboardShortcut(.cancelAction)
            }.padding()
            Divider()
            ScrollView {
                if let report { AgentDirectTaskUpdatesView(updates: report).padding() }
                else if let issue { Text(issue).padding().foregroundStyle(.secondary) }
                else { ProgressView().padding() }
            }
        }
        .frame(width: 680, height: 520)
        .task(id: task.id) {
            do {
                let store = try await model.agentGroupChatService.store()
                var notices = try await store.directTaskReport(ownerUserID: owner, agentID: agentID,
                                                               roomID: task.roomID, graphID: task.id)
                if let latest = notices.popLast() {
                    report = .init(latest: latest, earlier: notices)
                } else { issue = model.localized("这次执行没有保存报告。", english: "No report was saved for this run.") }
            } catch { issue = error.localizedDescription }
        }
    }
}

struct AgentDirectTaskUpdatesView: View {
    @Environment(\.chatLanguage) private var language
    @State private var expanded = false
    let updates: AgentTaskUpdates
    private var latest: DirectTaskNotice { updates.latest }

    var body: some View {
        let steps = updates.history
        return VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 8) {
                Image(systemName: icon).foregroundStyle(tint).accessibilityHidden(true)
                Text(statusLabel(latest))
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
        case .succeeded: language.localized("执行已结束", english: "Execution ended")
        case .failed: language.localized("执行失败", english: "Failed")
        case .cancelled: language.localized("已取消", english: "Cancelled")
        case .blocked: language.localized("执行受阻", english: "Blocked")
        }
    }

    private var icon: String {
        switch latest.stateHint {
        case .userInput: return "bubble.left.fill"
        case .review: return "eye.circle"
        case .retrying: return "arrow.clockwise.circle"
        case nil: break
        }
        return switch latest.kind {
        case .running: "play.circle"
        case .progress: "chart.line.uptrend.xyaxis"
        case .succeeded: "doc.text"
        case .failed, .blocked: "exclamationmark.triangle.fill"
        case .cancelled: "minus.circle"
        }
    }

    private var tint: Color {
        switch latest.stateHint {
        case .userInput: return .blue
        case .review: return .purple
        case .retrying: return .accentColor
        case nil: break
        }
        return switch latest.kind {
        case .succeeded: .secondary
        case .failed: .red
        case .blocked: .orange
        case .cancelled: .secondary
        default: .accentColor
        }
    }
}
