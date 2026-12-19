import AppKit
import ChatOSConnector
import ChatOSCore
import SwiftUI
import UniformTypeIdentifiers

struct AgentVoiceSettingsView: View {
    @EnvironmentObject private var model: AppModel
    let owner: String
    @State private var agents: [LocalAgentProfile] = []
    @State private var agentID: String?
    @State private var loadError: String?

    var body: some View {
        SettingsGroupedPage {
            LocalConnectorCard(
                model.localized("通话音色", english: "Call voice"),
                subtitle: model.localized("下次通话时生效。", english: "Changes apply to your next call."),
                systemImage: "waveform"
            ) {
                VStack(alignment: .leading, spacing: 14) {
                    if !agents.isEmpty {
                        HStack {
                            Text(model.localized("应用于", english: "Apply to"))
                            Spacer()
                            Picker(model.localized("应用于", english: "Apply to"), selection: $agentID) {
                                Text(model.localized("账号默认", english: "Account default")).tag(String?.none)
                                Divider()
                                ForEach(agents) { agent in
                                    Text(agent.draft.name).tag(Optional(agent.id))
                                }
                            }
                            .labelsHidden()
                            .frame(maxWidth: 260)
                        }
                        Divider()
                    }
                    if let loadError { Text(loadError).foregroundStyle(.secondary).appFont(.caption) }
                    VoicePicker(profile: AgentVoiceProfile(owner: owner, agent: agentID))
                        .id(agentID)
                }
            }
        }
        .task {
            do {
                let store = try await model.agentGroupChatService.store()
                let list = try await store.listAgents(ownerUserID: owner, includeArchived: false)
                guard !Task.isCancelled else { return }
                agents = list
                if let agentID, !list.contains(where: { $0.id == agentID }) { self.agentID = nil }
                loadError = nil
            } catch {
                if !Task.isCancelled { loadError = error.localizedDescription }
            }
        }
    }
}

private struct VoicePicker: View {
    @EnvironmentObject private var model: AppModel
    @StateObject private var preview: AgentVoiceCall
    @State private var confirmDeletion = false
    let profile: AgentVoiceProfile

    init(profile: AgentVoiceProfile) {
        self.profile = profile
        _preview = StateObject(wrappedValue: AgentVoiceCall(profile: profile))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 12) {
                Picker(model.localized("音色", english: "Voice"), selection: Binding(
                    get: { preview.selection }, set: { preview.select($0) }
                )) {
                    if profile.agent != nil {
                        Text(model.localized("跟随默认", english: "Default")).tag(VoiceChoice.followDefault)
                    }
                    Text(model.localized("女声", english: "Female")).tag(VoiceChoice.female)
                    Text(model.localized("男声", english: "Male")).tag(VoiceChoice.male)
                    if preview.hasVoice {
                        Text(model.localized("自定义", english: "Custom")).tag(VoiceChoice.custom)
                    }
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                .disabled(preview.phase != .idle || preview.hasCandidate)
                if preview.phase == .idle {
                    Button("试听", systemImage: "play.fill") { preview.preview() }
                        .disabled(preview.hasCandidate)
                } else {
                    Button("取消") { preview.end() }
                }
            }
            if let progress = preview.progress {
                ProgressView(value: progress).controlSize(.small)
            } else if preview.phase == .preparing {
                ProgressView("正在准备本地语音…").controlSize(.small)
            }
            Divider()
            if preview.hasCandidate {
                HStack {
                    Text(model.localized("使用刚才试听的音色？", english: "Use the voice you just heard?"))
                    Spacer()
                    Button("放弃", action: preview.cancelCandidate)
                    Button(model.localized("保存并使用", english: "Save and use"), action: preview.saveVoice)
                        .buttonStyle(.borderedProminent)
                }
            } else {
                HStack(spacing: 12) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(model.localized("克隆音色", english: "Clone a voice")).appFont(.headline)
                        Text(model.localized("导入 3 至 15 秒的清晰单人录音，仅在本机处理。",
                                             english: "Import 3–15 seconds of clear speech from one person. Processed on this Mac."))
                            .appFont(.caption).foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer()
                    if preview.hasVoice {
                        Button(role: .destructive) { confirmDeletion = true } label: {
                            Image(systemName: "trash")
                        }
                        .help("删除音色")
                    }
                    Button(model.localized("导入音频…", english: "Import audio…"),
                           systemImage: "square.and.arrow.down", action: importAudio)
                }
                .disabled(preview.phase != .idle)
            }
            if let error = preview.error {
                Text(error).foregroundStyle(.red).appFont(.callout).textSelection(.enabled)
            }
        }
        .onAppear { preview.refreshProfile() }
        .onDisappear { preview.end() }
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.willSleepNotification)) { _ in preview.end() }
        .onReceive(DistributedNotificationCenter.default().publisher(for: Notification.Name("com.apple.screenIsLocked"))) { _ in preview.end() }
        .alert(model.localized("删除已导入的音色？", english: "Delete the imported voice?"), isPresented: $confirmDeletion) {
            Button("取消", role: .cancel) {}
            Button("删除", role: .destructive, action: preview.deleteVoice)
        }
    }

    private func importAudio() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.audio]
        panel.allowsMultipleSelection = false
        panel.message = model.localized(
            "仅导入你本人的声音或已获得明确授权的录音。试听后可选择保存，原录音不会另存。",
            english: "Only import your own voice or a recording you have explicit permission to use. Preview before saving. The original audio is not stored."
        )
        panel.prompt = model.localized("确认有权使用并导入", english: "Confirm permission and import")
        if panel.runModal() == .OK, let url = panel.url { preview.preview(file: url) }
    }
}
