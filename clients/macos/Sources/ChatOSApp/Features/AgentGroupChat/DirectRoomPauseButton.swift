import ChatOSConnector
import ChatOSCore
import SwiftUI

struct DirectRoomPauseButton: View {
    @Environment(\.chatLanguage) private var language
    @ObservedObject var chat: AgentDirectChatViewModel
    let service: NativeLocalAgentDirectProjectTasks
    @State private var changing = false
    @State private var loaded = false
    @State private var needsRetry = false
    @State private var refresh = 0

    private var paused: Bool { chat.executionState == .paused }
    private var draining: Bool { chat.executionState == .pausing }

    var body: some View {
        if paused && !needsRetry {
            Text(language.localized("已暂停", english: "Paused"))
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        Button {
            guard !changing else { return }
            if needsRetry {
                loaded = false
                refresh += 1
                return
            }
            changing = true
            let requested = !paused
            Task {
                defer { changing = false; refresh += 1 }
                do {
                    try await service.setPaused(requested, ownerUserID: chat.ownerUserID, roomID: chat.conversationID)
                    chat.executionState = requested ? .pausing : .active
                    if !requested { chat.resumeAfterPause() }
                } catch {
                    chat.errorMessage = error.localizedDescription
                }
            }
        } label: {
            if needsRetry {
                Label(language.localized("刷新状态", english: "Refresh status"), systemImage: "arrow.clockwise")
            } else if draining {
                HStack(spacing: 5) {
                    ProgressView().controlSize(.mini)
                    Text(language.localized("正在暂停", english: "Pausing"))
                }
            } else {
                Label(paused ? language.localized("继续", english: "Resume") : language.localized("暂停", english: "Pause"),
                      systemImage: paused ? "play.fill" : "pause.fill")
            }
        }
        .fixedSize()
        .tint(.accentColor)
        .disabled(changing || (draining && !needsRetry) || !loaded)
        .accessibilityIdentifier("agent.direct.pause")
        .help(paused ? language.localized("继续此私聊和后台任务", english: "Resume this chat and its tasks")
                     : language.localized("暂停此私聊和后台任务，保留进度", english: "Pause this chat and its tasks, keeping progress"))
        .task(id: refresh) {
            do {
                repeat {
                    let state = try await service.executionState(ownerUserID: chat.ownerUserID, roomID: chat.conversationID)
                    guard !Task.isCancelled, !changing else { return }
                    loaded = true
                    needsRetry = false
                    let justPaused = state == .paused && chat.executionState != .paused
                    chat.executionState = state
                    if justPaused { await chat.didPause() }
                    if state != .pausing { break }
                    try await Task.sleep(for: .milliseconds(500))
                } while !Task.isCancelled
            } catch {
                guard !Task.isCancelled else { return }
                chat.errorMessage = error.localizedDescription
                loaded = true
                needsRetry = true
            }
        }
    }
}
