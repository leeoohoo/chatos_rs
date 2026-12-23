import ChatOSCore
import SwiftUI

/// Immutable card inputs isolate editor preparation and unrelated workspace updates.
struct AgentProfileDetails: View, Equatable {
    let agent: LocalAgentProfile
    let modelAvailability: AgentModelAvailability
    let isPreparingEditor: Bool
    let isDeleting: Bool
    let onEdit: @MainActor () -> Void
    let onDelete: @MainActor () -> Void

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.agent == rhs.agent && lhs.modelAvailability == rhs.modelAvailability
            && lhs.isPreparingEditor == rhs.isPreparingEditor && lhs.isDeleting == rhs.isDeleting
    }

    var body: some View {
        let canManageStaff = LocalAgentPermission.canManageStaff(agent.draft.permissionIDs)
        let canUseLocalTerminal = agent.draft.permissionIDs.contains(LocalAgentPermission.localTerminal)
        let canReadComputerFiles = agent.draft.permissionIDs.contains(LocalAgentPermission.computerFileRead)
        let canAccessLocalProjects = LocalAgentPermission.canAccessLocalProjects(
            agent.draft.permissionIDs
        )
        return VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 10) {
                AgentAvatarView(
                    name: agent.draft.name,
                    data: agent.draft.avatarData,
                    size: AgentAvatarMetrics.managementCard,
                    cornerRadius: 26
                )
                VStack(alignment: .leading, spacing: 3) {
                    Text(agent.draft.name)
                        .font(.headline)
                    Text(canManageStaff ? "可招募和解雇成员" : "无人员管理权限")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
            }
            if !agent.draft.description.isEmpty {
                Text(agent.draft.description)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
            }
            HStack(spacing: 10) {
                Spacer(minLength: 0)
                Button(role: .destructive) {
                    onDelete()
                } label: {
                    Label("删除", systemImage: "trash")
                        .opacity(isDeleting ? 0 : 1)
                        .overlay {
                            if isDeleting {
                                ProgressView().controlSize(.small)
                            }
                        }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .fixedSize()
                .disabled(isDeleting)
                Button {
                    onEdit()
                } label: {
                    Text("编辑")
                        .opacity(isPreparingEditor ? 0 : 1)
                        .overlay {
                            if isPreparingEditor {
                                ProgressView().controlSize(.small)
                            }
                        }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .fixedSize()
                .disabled(isPreparingEditor || isDeleting)
            }
            Divider()
            LabeledContent("模型") {
                AgentModelStatusLabel(availability: modelAvailability)
            }
            .font(.caption)
            LabeledContent("思考等级") {
                Text(agent.draft.thinkingLevel ?? "跟随模型默认")
            }
            .font(.caption)
            LabeledContent("主动巡检") {
                Text(
                    agent.draft.heartbeatEnabled
                        ? Self.heartbeatIntervalLabel(agent.draft.heartbeatIntervalSeconds)
                        : "关闭"
                )
            }
            .font(.caption)
            if !agent.draft.rolePrompt.isEmpty {
                VStack(alignment: .leading, spacing: 5) {
                    Text("角色 Prompt").font(.caption.weight(.semibold))
                    Text(agent.draft.rolePrompt)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                }
            }
            if canManageStaff || canAccessLocalProjects || canReadComputerFiles || canUseLocalTerminal {
                HStack(spacing: 6) {
                    if canManageStaff {
                        Label("人员管理", systemImage: "person.2.badge.gearshape")
                    }
                    if canAccessLocalProjects {
                        Label("项目与团队", systemImage: "folder.badge.gearshape")
                    }
                    if canUseLocalTerminal {
                        Label("本机终端", systemImage: "terminal")
                    } else if canReadComputerFiles {
                        Label("整机文件只读", systemImage: "externaldrive")
                    }
                }
                .font(.caption2)
                .foregroundStyle(.secondary)
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 12))
        .overlay {
            RoundedRectangle(cornerRadius: 12)
                .stroke(Color.primary.opacity(0.08))
        }
    }

    private static func heartbeatIntervalLabel(_ seconds: Int) -> String {
        switch seconds {
        case 60: "每分钟"
        case 300: "每 5 分钟"
        case 900: "每 15 分钟"
        case 1_800: "每 30 分钟"
        case 3_600: "每小时"
        default: "每 \(seconds / 60) 分钟"
        }
    }
}
