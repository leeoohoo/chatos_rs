import AppKit
import ChatOSCore
import SwiftUI
import UniformTypeIdentifiers

struct AgentVoicePanel: View {
    @ObservedObject private var chat: AgentDirectChatViewModel
    @StateObject private var call: AgentVoiceCall
    @State private var installedASR = VoiceModels.installed("asr")
    @State private var installedTTS = VoiceModels.installed("tts")
    @State private var consent = false
    @State private var showSettings = false
    @State private var confirmDeletion = false
    @State private var download: Task<Void, Never>?
    @State private var progress = 0.0
    @State private var deletingPack: String?
    private let dismiss: () -> Void

    init(chat: AgentDirectChatViewModel, agent: String, dismiss: @escaping () -> Void) {
        self.chat = chat
        self.dismiss = dismiss
        _call = StateObject(wrappedValue: AgentVoiceCall(chat: chat, agent: agent))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                Image(systemName: call.muted ? "mic.slash.fill" : "waveform")
                    .font(.title3)
                    .foregroundStyle(call.muted ? Color.secondary : Color.accentColor)
                    .frame(width: 32, height: 32)
                    .background(Color.accentColor.opacity(0.1), in: Circle())
                VStack(alignment: .leading, spacing: 2) {
                    Text(status).font(.headline)
                    Text("AI 合成语音 · 本机收音与识别").font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                controls
            }
            if let error = call.error {
                Text(error).font(.callout).foregroundStyle(.red).textSelection(.enabled)
            }
            if call.phase == .idle { setup }
            if call.phase == .listening || call.phase == .recording {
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
                    Text(call.caption).font(.callout).lineLimit(3).textSelection(.enabled)
                }
            }
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 12)
        .background(Color.accentColor.opacity(0.045))
        .onAppear { call.refreshProfile(); refresh() }
        .onReceive(chat.$messages) { call.observe($0) }
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.willSleepNotification)) { _ in stop() }
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.sessionDidResignActiveNotification)) { _ in stop() }
        .onReceive(DistributedNotificationCenter.default().publisher(for: Notification.Name("com.apple.screenIsLocked"))) { _ in stop() }
        .onDisappear { stop() }
        .alert("删除此 Agent 的本地音色？", isPresented: $confirmDeletion) {
            Button("取消", role: .cancel) {}
            Button("删除", role: .destructive) { call.deleteVoice() }
        }
        .alert("移除本机语音模型？", isPresented: Binding(get: { deletingPack != nil }, set: { if !$0 { deletingPack = nil } })) {
            Button("取消", role: .cancel) {}
            Button("移除", role: .destructive) {
                guard let pack = deletingPack else { return }
                do { try VoiceModels.remove(pack) } catch { call.error = error.localizedDescription }
                refresh()
            }
        } message: {
            Text("此设备的所有账号共用模型文件。保存的个人音色不会删除。")
        }
    }

    private var status: LocalizedStringKey {
        switch call.phase {
        case .idle: "语音通话"
        case .recording: "正在录制 · \(call.recordedSeconds) / 12 秒"
        case .preview: "试听音色"
        case .preparing: "正在准备本地语音…"
        case .listening:
            if call.submitting { "正在发送…" }
            else if call.awaitingConfirmation { "请核对" }
            else if call.speaking { "正在播报" }
            else if call.muted { "麦克风已静音" }
            else { "正在听你说话…" }
        }
    }

    @ViewBuilder private var controls: some View {
        if call.phase == .idle {
            Button("音色与模型", systemImage: "slider.horizontal.3") { showSettings.toggle() }
                .disabled(download != nil || call.hasCandidate)
            if installedASR {
                Button("开始通话", systemImage: "phone.fill") {
                    showSettings = false
                    call.start()
                }
                .buttonStyle(.borderedProminent)
                .disabled(download != nil || call.hasCandidate || (call.useClone && !installedTTS))
            }
            Button { dismiss() } label: { Image(systemName: "xmark") }
                .buttonStyle(.plain).help("关闭语音面板")
        } else if call.phase == .listening {
            if call.speaking {
                Button("停止朗读") { call.interrupt() }
            } else if !call.muted && !call.awaitingConfirmation && !call.submitting {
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
            if call.phase == .recording {
                Button("结束并试听") { call.finishRecording() }.disabled(call.recordedSeconds < 3)
            }
            Button("取消") { call.end() }
        }
    }

    @ViewBuilder private var setup: some View {
        Text("接通后，停顿会自动发送文字给当前 Agent，沿用私聊的模型和项目权限。挂断不停止后台任务。")
            .font(.caption).foregroundStyle(.secondary)
        Toggle("每句话发送前都确认", isOn: $call.confirmEveryTime).toggleStyle(.checkbox)
        Toggle("播报时暂停识别，避免外放回声", isOn: $call.pauseDuringPlayback).toggleStyle(.checkbox)
        if let download {
            HStack {
                ProgressView(value: progress).progressViewStyle(.linear)
                Button("取消安装") { download.cancel() }
            }
            Text("正在下载并校验本地模型，进度按已完成的文件计算。").font(.caption)
        } else if call.hasCandidate {
            HStack {
                Text("保存刚才试听的音色？")
                Spacer()
                Button("放弃") { call.cancelCandidate() }
                Button("保存到当前 Agent") { call.saveVoice(); consent = false }
                    .buttonStyle(.borderedProminent)
            }
        } else {
            if (!installedASR || !installedTTS), let folder = VoiceModels.offlinePack {
                Button("安装应用旁的离线包（识别与克隆）", systemImage: "shippingbox") {
                    install(nil, folder: folder)
                }
                .buttonStyle(.borderedProminent)
            }
            if !installedASR || showSettings { modelRow("asr", installed: installedASR) }
            if showSettings {
                modelRow("tts", installed: installedTTS)
                if call.hasVoice {
                    HStack {
                        Toggle("使用本机克隆音色", isOn: $call.useClone).disabled(!installedTTS)
                        Spacer()
                        Button("试听") { call.preview() }.disabled(!installedTTS)
                        Button("删除音色", role: .destructive) { confirmDeletion = true }
                    }
                }
                if installedTTS {
                    Text("录制或导入 3 至 15 秒清晰人声。原录音不保存，声音特征存入本机钥匙串，仅供当前 Agent 使用。")
                        .font(.caption).foregroundStyle(.secondary)
                    Toggle("这是我本人的声音，或我已取得对方的明确授权。", isOn: $consent)
                    HStack {
                        Button("录制音色", systemImage: "mic") { call.start(record: true) }
                        Button("导入录音", systemImage: "waveform") {
                            let panel = NSOpenPanel()
                            panel.allowedContentTypes = [.audio]
                            panel.allowsMultipleSelection = false
                            if panel.runModal() == .OK, let url = panel.url { call.importVoice(url) }
                        }
                    }.disabled(!consent)
                }
            } else if installedASR {
                Text(call.useClone ? String(localized: "当前使用本机克隆音色") : String(localized: "当前使用系统中文语音"))
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private func modelRow(_ pack: String, installed: Bool) -> some View {
        HStack {
            Text(pack == "asr" ? String(localized: "中英识别 · 72 MB") : String(localized: "本地音色克隆 · 762 MB"))
            Spacer()
            if installed {
                Button("移除") { deletingPack = pack }
            }
            Button(installed ? String(localized: "校验与修复") : String(localized: "下载安装")) { install(pack) }
            Button("从文件夹导入") {
                let panel = NSOpenPanel()
                panel.canChooseDirectories = true
                panel.canChooseFiles = false
                if panel.runModal() == .OK, let url = panel.url { install(pack, folder: url) }
            }
        }
        .font(.callout)
    }

    private func install(_ pack: String?, folder: URL? = nil) {
        call.error = nil
        progress = 0
        download = Task {
            defer { download = nil; refresh() }
            do {
                try await VoiceModels.install(pack, from: folder) { progress = $0 }
            } catch {
                if !Task.isCancelled { call.error = error.localizedDescription }
            }
        }
    }

    private func refresh() {
        installedASR = VoiceModels.installed("asr")
        installedTTS = VoiceModels.installed("tts")
        if !installedTTS { call.useClone = false }
    }

    private func stop() {
        download?.cancel()
        call.end()
        consent = false
    }
}
