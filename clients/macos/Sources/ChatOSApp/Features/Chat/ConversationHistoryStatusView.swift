import ChatOSCore
import SwiftUI

struct ConversationHistoryStatusView: View {
    @ObservedObject var conversation: ConversationSessionViewModel
    @Environment(\.chatLanguage) private var language

    var body: some View {
        if conversation.historySource == .localPreview || (conversation.pendingTurnCount ?? 0) > 0 {
            HStack(spacing: 8) {
                if conversation.historySource == .localPreview {
                    Label(
                        language.localized("仅显示本机最近记录", english: "Recent local history only"),
                        systemImage: "internaldrive"
                    )
                }
                if let count = conversation.pendingTurnCount, count > 0 {
                    Text(language.localized("有 \(count) 轮待同步", english: "Turns pending sync: \(count)"))
                }
                Spacer()
                Button(language.localized("重新同步", english: "Sync again"), action: conversation.refreshLatest)
                    .disabled(conversation.isRefreshing)
                    .controlSize(.small)
            }
            .appFont(.caption)
            .padding(.horizontal, 20)
            .padding(.vertical, 7)
            .background(Color.accentColor.opacity(0.06))
        }
        if conversation.isRefreshing {
            Label(
                language.localized("正在同步最新消息…", english: "Syncing latest messages…"),
                systemImage: "arrow.triangle.2.circlepath"
            )
                .appFont(.caption)
                .foregroundStyle(.secondary)
                .padding(.horizontal, 20)
                .padding(.vertical, 7)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.accentColor.opacity(0.05))
        } else if let error = conversation.sendError {
            HStack(spacing: 8) {
                Label(
                    language.localized("消息发送失败", english: "Message failed to send"),
                    systemImage: "exclamationmark.triangle"
                )
                    .appFont(.caption.weight(.medium))
                Text(error)
                    .appFont(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Spacer()
                Button(language.localized("重试", english: "Retry"), action: conversation.sendDraft)
                    .controlSize(.small)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 7)
            .background(Color.orange.opacity(0.08))
        } else if let error = conversation.runtimeSettingsError {
            HStack(spacing: 8) {
                Label(
                    language.localized("会话设置更新失败", english: "Conversation settings update failed"),
                    systemImage: "exclamationmark.triangle"
                )
                    .appFont(.caption.weight(.medium))
                Text(error)
                    .appFont(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Spacer()
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 7)
            .background(Color.orange.opacity(0.08))
        }
        if !conversation.isRefreshing, let error = conversation.historyError {
            HStack(spacing: 8) {
                Label(
                    language.localized("历史同步失败", english: "History sync failed"),
                    systemImage: "exclamationmark.triangle"
                )
                    .appFont(.caption.weight(.medium))
                Text(error)
                    .appFont(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Spacer()
                if conversation.historySource == .initial && conversation.initialHistoryReadFailed {
                    Button(language.localized("查看本地记录", english: "View local history"), action: conversation.showLocalPreview)
                        .disabled(conversation.isLoadingLocalPreview)
                        .controlSize(.small)
                }
                if conversation.historySource != .localPreview {
                    Button(language.localized("重试", english: "Retry"), action: conversation.refreshLatest)
                        .controlSize(.small)
                }
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 7)
            .background(Color.orange.opacity(0.08))
        } else if conversation.unavailableTurnCount > 0 {
            Label(
                language.localized(
                    "有 \(conversation.unavailableTurnCount) 轮对话未能完整加载。",
                    english: "Some conversation turns could not be loaded in full (\(conversation.unavailableTurnCount))."
                ),
                systemImage: "exclamationmark.triangle"
            )
            .appFont(.caption)
            .foregroundStyle(.secondary)
            .padding(.horizontal, 20)
            .padding(.vertical, 7)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.orange.opacity(0.08))
        }
    }
}
