import ChatOSConnector
import ChatOSCore
import SwiftUI

enum AgentComposerAction: Equatable {
    case send, pause, pausing, resume, retry

    var symbol: String {
        switch self {
        case .send: "arrow.up"
        case .pause: "pause.fill"
        case .pausing: "hourglass"
        case .resume: "play.fill"
        case .retry: "arrow.clockwise"
        }
    }

    func title(_ language: ChatOSLanguage) -> String {
        switch self {
        case .send: language.localized("发送", english: "Send")
        case .pause: language.localized("暂停", english: "Pause")
        case .pausing: language.localized("等待当前操作结束", english: "Waiting for the current operation")
        case .resume: language.localized("按原计划继续", english: "Resume original plan")
        case .retry: language.localized("刷新状态", english: "Refresh status")
        }
    }

    func help(_ language: ChatOSLanguage) -> String {
        switch self {
        case .pause: language.localized("暂停此私聊和全部后台任务，回车仍可发送消息",
                                        english: "Pause this chat and its tasks. Return still sends a message.")
        case .resume: language.localized("继续此私聊和全部后台任务，不发送草稿",
                                         english: "Resume this chat and its tasks. Keep the draft unsent.")
        default: title(language)
        }
    }
}

extension AgentDirectChatViewModel {
    var isRunningAgents: Bool { roomWork?.hasDelivery == true && executionState == .active && !changingPause }
    var checkingPause: Bool { executionState == .pausing && !changingPause && !pauseCheckFailed }

    var composerAction: AgentComposerAction {
        guard pauseService != nil else { return .send }
        if pauseCheckFailed { return .retry }
        if changingPause || executionState == .pausing { return .pausing }
        guard let roomWork, roomWork.hasWork else { return .send }
        return executionState == .paused || roomWork.isPaused ? .resume : .pause
    }

    var canSubmit: Bool {
        guard let roomWork, !changingPause, !pauseCheckFailed else { return false }
        if roomWork.isPaused { return executionState == .paused && !roomWork.hasWork && pauseService != nil }
        return executionState == .active
    }

    func prepareDirectSend() async throws {
        guard canSubmit else { throw DirectRoomPausedError() }
        if roomWork?.isPaused == true, let pauseService {
            try await pauseService.resumeIdleRoomForSend(ownerUserID: ownerUserID, roomID: conversationID)
            await refreshRoomWork()
            guard executionState == .active else { throw DirectRoomPausedError() }
        }
    }

    func refreshRoomWork() async {
        guard isHumanDirect else { return }
        let snapshot: DirectRoomWork
        do {
            let store = try await resolveStore()
            snapshot = try await store.directRoomWork(ownerUserID: ownerUserID, roomID: conversationID)
        } catch {
            guard !Task.isCancelled else { return }
            errorMessage = error.localizedDescription
            pauseCheckFailed = true
            return
        }
        guard !Task.isCancelled else { return }
        if roomWork != snapshot { roomWork = snapshot }
        guard !changingPause else { return }
        if snapshot.isPaused && executionState == .active { executionState = .pausing }
        if !snapshot.isPaused && executionState != .active { executionState = .active }
    }

    @discardableResult
    func performComposerControl() -> Task<Void, Never>? {
        let action = composerAction
        guard !changingPause, let pauseService, !isSending else { return nil }
        if action == .retry {
            pauseCheckFailed = false
            executionState = .pausing
            return nil
        }
        guard action == .pause || action == .resume else { return nil }
        changingPause = true
        return Task {
            defer { changingPause = false }
            do {
                try await pauseService.setPaused(action == .pause, ownerUserID: ownerUserID, roomID: conversationID)
                await refreshRoomWork()
                executionState = roomWork?.isPaused == true ? .pausing : .active
                if action == .resume { resumeAfterPause() }
            } catch {
                await refreshRoomWork()
                if roomWork?.isPaused == true { executionState = .pausing }
                errorMessage = error.localizedDescription
            }
        }
    }

    func waitForPause() async {
        guard let pauseService else { return }
        do {
            while checkingPause {
                let state = try await pauseService.executionState(ownerUserID: ownerUserID, roomID: conversationID)
                guard !Task.isCancelled, checkingPause else { return }
                if state != .pausing {
                    await refreshRoomWork()
                    guard !Task.isCancelled, !changingPause, !pauseCheckFailed,
                          roomWork?.isPaused == (state == .paused) else { return }
                    executionState = state
                    if state == .paused { await didPause() }
                    return
                }
                try await Task.sleep(for: .milliseconds(500))
            }
        } catch {
            guard !Task.isCancelled else { return }
            errorMessage = error.localizedDescription
            pauseCheckFailed = true
        }
    }
}
