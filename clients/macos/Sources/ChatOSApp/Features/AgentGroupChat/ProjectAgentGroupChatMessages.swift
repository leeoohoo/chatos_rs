import ChatOSAgentRuntime
import ChatOSConnector
import ChatOSCore
import Foundation
import SwiftUI

extension ProjectAgentGroupChatView {
    var transcript: some View {
        AgentChatTimelineView(
            items: viewModel.messages,
            hasOlderItems: viewModel.hasOlderMessages,
            isLoadingOlderItems: viewModel.isLoadingHistory,
            scrollToLatestRequest: viewModel.scrollToLatestRequest,
            rowState: .init(
                profiles: viewModel.agents,
                attachmentThumbnails: viewModel.attachmentThumbnailsByID
            ),
            loadOlderItems: { await viewModel.loadOlderMessages() },
            hasNewerItems: viewModel.hasNewerMessages,
            loadNewerItems: { await viewModel.loadNewerMessages() },
            returnToLatest: { await viewModel.returnToLatest() },
            readingHistoryChanged: { viewModel.readingHistory = $0 },
            rowContent: { message in messageRow(message) },
            emptyContent: {
                ContentUnavailableView(
                    "还没有消息",
                    systemImage: "bubble.left.and.bubble.right",
                    description: Text("直接发送给全群，或用 @ 指定回复的成员。")
                )
            }
        )
        .id(viewModel.room?.id)
        .background(AppPalette.canvas)
    }

    private func messageRow(_ message: ProjectAgentMessage) -> some View {
        let isHuman = message.senderKind == .human
        let displayName = viewModel.displayName(senderID: message.senderID, kind: message.senderKind)
        return HStack(alignment: .top, spacing: 10) {
            if isHuman { Spacer(minLength: 100) }
            if !isHuman {
                messageAvatar(
                    name: displayName,
                    avatarData: viewModel.profilesByID[message.senderID]?.draft.avatarData,
                    isHuman: false
                )
            }

            VStack(alignment: isHuman ? .trailing : .leading, spacing: 7) {
                HStack(spacing: 7) {
                    Text(displayName)
                        .appFont(.caption.weight(.semibold))
                        .foregroundStyle(.primary)
                    Text(formattedMessageTime(message.createdAtUnixMs))
                        .appFont(.caption2)
                        .foregroundStyle(.tertiary)
                }

                VStack(alignment: .leading, spacing: 9) {
                    if let projects = message.selectedProjects, !projects.isEmpty {
                        Label(projects.map { $0.label(in: projects) }.joined(separator: "、"), systemImage: "folder")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    if !message.content.isEmpty {
                        MarkdownDocumentView(
                            markdown: message.content,
                            allowsTextSelection: true,
                            widthBehavior: .fitContent
                        )
                        .projectFileLinks(projectIDs: message.selectedProjects?.map(\.id) ?? [])
                    }
                    if !message.attachmentItems.isEmpty {
                        AgentMessageAttachmentChips(
                            ownerUserID: message.ownerUserID,
                            roomID: message.roomID,
                            messageID: message.id,
                            creatorName: displayName, isAgent: message.senderKind == .agent,
                            attachments: message.attachmentItems,
                            thumbnailsByID: viewModel.attachmentThumbnailsByID,
                            service: model.agentGroupChatService
                        )
                    }
                    if !message.mentionedAgentIDs.isEmpty {
                        Text(message.mentionedAgentIDs.compactMap { id in
                            guard let name = viewModel.profilesByID[id]?.draft.name else { return nil }
                            return "@\(name)"
                        }.joined(separator: "  "))
                        .appFont(.caption.weight(.medium))
                        .foregroundStyle(AppPalette.ai)
                    }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 12)
                .background(
                    isHuman ? AppPalette.aiSoft : AppPalette.surface,
                    in: RoundedRectangle(cornerRadius: 14)
                )
                .overlay {
                    RoundedRectangle(cornerRadius: 14)
                        .stroke(
                            isHuman ? AppPalette.ai.opacity(0.20) : AppPalette.border.opacity(0.70),
                            lineWidth: 1
                        )
                }
            }
            .frame(maxWidth: isHuman ? 720 : 820, alignment: isHuman ? .trailing : .leading)

            if isHuman { messageAvatar(name: displayName, avatarData: nil, isHuman: true) }
            if !isHuman { Spacer(minLength: 64) }
        }
        .frame(maxWidth: 980)
        .frame(maxWidth: .infinity, alignment: isHuman ? .trailing : .leading)
    }

    @ViewBuilder
    private func messageAvatar(name: String, avatarData: Data?, isHuman: Bool) -> some View {
        if isHuman {
            Text("你")
                .appFont(.caption.weight(.semibold))
                .foregroundStyle(AppPalette.ai)
                .frame(width: AgentAvatarMetrics.message, height: AgentAvatarMetrics.message)
                .background(AppPalette.aiSoft, in: RoundedRectangle(cornerRadius: 20))
                .overlay {
                    RoundedRectangle(cornerRadius: 20)
                        .stroke(AppPalette.ai.opacity(0.20), lineWidth: 1)
                }
        } else {
            AgentAvatarView(
                name: name,
                data: avatarData,
                size: AgentAvatarMetrics.message,
                cornerRadius: 20
            )
        }
    }

    private func formattedMessageTime(_ unixMs: Int64) -> String {
        Date(timeIntervalSince1970: TimeInterval(unixMs) / 1_000)
            .formatted(date: .omitted, time: .shortened)
    }

    var composer: some View {
        AgentGroupChatComposerSection(
            state: viewModel.composerState,
            isSending: viewModel.isSending,
            viewModel: viewModel,
            mentionCandidates: mentionCandidates,
            onToggleMention: { viewModel.toggleMention(agentID: $0) },
            onMentionSelected: { viewModel.selectMention(agentID: $0) },
            onSend: { Task { await viewModel.sendMessage() } }
        )
    }

    private var mentionCandidates: [AgentChatMentionCandidate] {
        viewModel.activeMembers.compactMap { item in
            guard let profile = item.profile else { return nil }
            return AgentChatMentionCandidate(
                id: item.member.agentID,
                name: profile.draft.name,
                subtitle: item.member.draft.role
            )
        }
    }
}

private struct AgentGroupChatComposerSection: View {
    @ObservedObject var state: AgentChatComposerState
    let isSending: Bool
    @ObservedObject var viewModel: AgentGroupChatViewModel
    let mentionCandidates: [AgentChatMentionCandidate]
    let onToggleMention: (String) -> Void
    let onMentionSelected: (String) -> Void
    let onSend: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if viewModel.activity.hasActivity {
                HStack(spacing: 6) {
                    if viewModel.isRunningAgents { ProgressView().controlSize(.small) }
                    Text(activityDescription)
                        .appFont(.caption)
                        .foregroundStyle(.secondary)
                    if viewModel.room?.isGroupChat == true, !viewModel.activity.replies.isEmpty {
                        Menu("中断回复") {
                            ForEach(viewModel.activity.replies) { reply in
                                Button("中断 \(name(for: reply.agentID)) 的本次回复") {
                                    Task { await viewModel.interruptReply(reply) }
                                }
                                .disabled(viewModel.interruptingReplies.contains(reply.id))
                            }
                        }
                        .fixedSize()
                        .controlSize(.small)
                        .help("仅中断所选成员当前的回复，后台任务和其他消息会继续处理。")
                    }
                }
            }
            if !state.selectedMentionAgentIDs.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(state.selectedMentionAgentIDs.sorted(), id: \.self) { id in
                            selectedMentionChip(id: id)
                        }
                    }
                }
            }
            AgentChatComposerView(
                state: state,
                isSending: isSending,
                onRestoreProjects: viewModel.restoreDraftProjects,
                placeholder: "发给全群，或 @ 指定成员…",
                mentionCandidates: availableMentionCandidates,
                onMentionSelected: onMentionSelected,
                onSend: onSend
            ) {
                AgentMessageProjectPicker(viewModel: viewModel, isGroup: true)
                Menu {
                    if mentionCandidates.isEmpty {
                        Text("先创建 Agent")
                    }
                    ForEach(mentionCandidates) { candidate in
                        Button {
                            onToggleMention(candidate.id)
                        } label: {
                            Label(
                                candidate.name,
                                systemImage: state.selectedMentionAgentIDs.contains(candidate.id)
                                    ? "checkmark.circle.fill" : "circle"
                            )
                        }
                    }
                } label: {
                    Image(systemName: "at")
                }
                .menuStyle(.borderlessButton)
                .disabled(mentionCandidates.isEmpty)
                .help("选择要 @ 的成员")
            }
        }
        .padding(.horizontal, 18)
        .padding(.top, 8)
        .padding(.bottom, 14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.bar)
    }

    private var availableMentionCandidates: [AgentChatMentionCandidate] {
        mentionCandidates.filter { !state.selectedMentionAgentIDs.contains($0.id) }
    }

    private var activityDescription: String {
        let activity = viewModel.activity
        if activity.executing > 0 { return "Agent 正在处理群聊…" }
        if activity.paused > 0 { return "Agent 已暂停" }
        if activity.awaitingRecovery > 0 { return "Agent 等待恢复" }
        return "回复已排队…"
    }

    private func selectedMentionChip(id: String) -> some View {
        let agentName = name(for: id)
        return HStack(spacing: 4) {
            Text("@\(agentName)")
                .appFont(.caption)
                .foregroundStyle(AppPalette.ai)
            Button {
                onToggleMention(id)
            } label: {
                Image(systemName: "xmark")
                    .appFont(.caption2.weight(.semibold))
                    .frame(width: 18, height: 18)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .foregroundStyle(AppPalette.ai)
            .help("移除 @\(agentName)")
            .accessibilityLabel("移除 @\(agentName)")
        }
        .padding(.leading, 9)
        .padding(.trailing, 4)
        .padding(.vertical, 3)
        .background(AppPalette.aiSoft, in: Capsule())
        .overlay {
            Capsule().stroke(AppPalette.ai.opacity(0.18), lineWidth: 1)
        }
    }

    private func name(for id: String) -> String {
        mentionCandidates.first { $0.id == id }?.name ?? "已离群，请移除"
    }
}
