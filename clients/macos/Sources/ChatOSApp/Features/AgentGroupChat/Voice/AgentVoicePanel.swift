import AppKit
import ChatOSCore
import SwiftUI

struct AgentVoicePanel: View {
    @ObservedObject private var chat: AgentDirectChatViewModel
    @StateObject private var call: AgentVoiceCall
    private let dismiss: () -> Void

    init(chat: AgentDirectChatViewModel, agent: String, dismiss: @escaping () -> Void) {
        self.chat = chat
        self.dismiss = dismiss
        let profile = AgentVoiceProfile(owner: chat.ownerUserID, agent: agent)
        _call = StateObject(wrappedValue: AgentVoiceCall(profile: profile, chat: chat))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                Image(systemName: call.muted ? "mic.slash.fill" : "waveform")
                    .font(.title3)
                    .foregroundStyle(call.muted ? Color.secondary : Color.accentColor)
                    .frame(width: 32, height: 32)
                    .background(Color.accentColor.opacity(0.1), in: Circle())
                Text(status).font(.headline)
                if let progress = call.progress {
                    ProgressView(value: progress).frame(width: 100).controlSize(.small)
                }
                Spacer()
                controls
            }
            if let error = call.error {
                Text(error).font(.callout).foregroundStyle(.red).textSelection(.enabled)
            }
            if call.phase == .idle && !call.summarizing && !call.canRetrySummary {
                Text("当前模型会收到所选项目范围内的相关记忆。挂断后只保存通话摘要。")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if call.phase == .listening {
                ProgressView(value: call.level, total: 1).progressViewStyle(.linear)
                    .accessibilityLabel("麦克风音量")
                if call.alternatesTurns && call.speaking {
                    Text("播报时已暂停识别，点击停止朗读后可继续说话。").font(.caption)
                }
                if call.awaitingConfirmation {
                    Text("麦克风已暂停，请核对识别结果和所选项目。").font(.caption)
                    HStack {
                        TextField("语音文字", text: $call.review, axis: .vertical)
                            .lineLimit(1...3).textFieldStyle(.roundedBorder)
                        Button("放弃") { call.discard() }
                        Button("确认发送") { call.submit() }
                            .disabled(call.review.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                } else if !call.caption.isEmpty {
                    ViewThatFits(in: .vertical) {
                        Text(call.caption).fixedSize(horizontal: false, vertical: true)
                        ScrollView {
                            Text(call.caption).frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                    .font(.callout).textSelection(.enabled).frame(maxHeight: 82, alignment: .topLeading)
                } else if !call.muted {
                    Group {
                        if call.initialMemoryCount == 0 {
                            Text("当前项目范围内暂无可接续的记录。")
                        } else {
                            Text("已载入 \(call.initialMemoryCount) 条记忆")
                        }
                    }
                    .font(.caption).foregroundStyle(.secondary)
                }
            }
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 8)
        .background(Color.accentColor.opacity(0.045))
        .onChange(of: chat.selectedProjectIDs) { _, _ in
            if call.phase != .idle { call.end() }
        }
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.willSleepNotification)) { _ in call.end() }
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.sessionDidResignActiveNotification)) { _ in call.end() }
        .onReceive(DistributedNotificationCenter.default().publisher(for: Notification.Name("com.apple.screenIsLocked"))) { _ in call.end() }
        .onDisappear { call.end() }
    }

    private var status: LocalizedStringKey {
        switch call.phase {
        case .idle: call.summarizing ? "正在整理通话摘要…" : "语音通话"
        case .preview: "试听音色"
        case .preparing: "正在准备本地语音…"
        case .listening:
            if call.awaitingConfirmation { "请核对" }
            else if call.speaking { "正在播报" }
            else if call.thinking { "正在思考…" }
            else if call.muted { "麦克风已静音" }
            else { "正在听你说话…" }
        }
    }

    @ViewBuilder private var controls: some View {
        if call.phase == .idle {
            if call.canRetrySummary {
                Button("放弃", action: call.discardSummary)
                Button("重试保存", action: call.saveSummary)
            } else if !call.summarizing {
                Button("开始通话", systemImage: "phone.fill", action: call.start)
                    .buttonStyle(.borderedProminent)
            }
            Button { dismiss() } label: { Image(systemName: "xmark") }
                .buttonStyle(.plain).help("关闭语音面板")
        } else if call.phase == .listening {
            if call.speaking || call.thinking {
                Button("停止朗读") { call.interrupt() }
            } else if !call.muted && !call.awaitingConfirmation {
                Button("说完了") { call.finishUtterance() }
            }
            Button {
                call.toggleMute()
            } label: {
                Image(systemName: call.muted ? "mic.slash.fill" : "mic.fill")
            }
            .help(call.muted ? String(localized: "恢复麦克风") : String(localized: "静音"))
            Button("挂断", systemImage: "phone.down.fill", role: .destructive) { call.end() }
                .buttonStyle(.borderedProminent).tint(.red)
        } else {
            Button("取消") { call.end() }
        }
    }
}
