import AppKit
import ChatOSConnector
import Foundation
import OSLog
import SwiftUI
import UniformTypeIdentifiers

@MainActor
final class ScreenRecordingCoordinator {
    private static let logger = Logger(subsystem: "com.chatos.swift-client", category: "ScreenRecording")
    private enum State {
        case idle
        case selecting
        case preparing
        case recording
        case finishing
    }

    private weak var context: (any GlobalUtilityContext)?
    private let service = NativeScreenRecordingService()
    private lazy var pickerViewModel = RecordingTargetPickerViewModel(service: service)
    private let pickerPanel = GlobalCommandPanelController(size: NSSize(width: 620, height: 500))
    private let controlPanel = RecordingControlPanelController()
    private let resultToast = RecordingResultToastController()
    private var state: State = .idle
    private var overlay: ScreenSelectionOverlayController?
    private var interruption: String?
    private var shutdown: (() -> Void)?
    private var temporaryOutputURL: URL?

    init(context: any GlobalUtilityContext) {
        self.context = context
        pickerViewModel.onRegion = { [weak self] in self?.selectRegion() }
        controlPanel.onPause = { [service] paused in Task { await service.setPaused(paused) } }
        pickerViewModel.onStart = { [weak self] target, capturesAudio in
            self?.beginRecording(target: target, capturesSystemAudio: capturesAudio)
        }
        pickerViewModel.onCancel = { [weak self] in
            self?.pickerViewModel.cancelLoading()
            self?.pickerPanel.closeAndRestorePreviousApplication()
            self?.state = .idle
        }
        pickerPanel.onPanelDismiss = { [weak self] in
            guard self?.state == .selecting else { return }
            self?.pickerViewModel.cancelLoading()
            self?.state = .idle
        }
        controlPanel.onStop = { [weak self] in
            self?.stopRecording()
        }
    }

    func toggle() {
        switch state {
        case .idle:
            presentTargetPicker()
        case .selecting:
            pickerViewModel.cancelLoading()
            pickerPanel.closeAndRestorePreviousApplication()
            state = .idle
        case .recording:
            stopRecording()
        case .preparing, .finishing:
            break
        }
    }

    @discardableResult
    func dismissPickerIfPresented() -> Bool {
        guard state == .selecting else { return false }
        pickerViewModel.cancelLoading()
        pickerPanel.closeAndRestorePreviousApplication()
        state = .idle
        return true
    }

    private func presentTargetPicker() {
        guard ensureScreenCapturePermission() else { return }
        state = .selecting
        pickerViewModel.load()
        pickerPanel.setRootView(RecordingTargetPickerView(
            viewModel: pickerViewModel,
            isEnglish: context?.globalUtilityIsEnglish == true
        ))
        pickerPanel.present()
    }

    func finishBeforeExit(_ completion: @escaping () -> Void) -> Bool {
        guard state == .recording || state == .finishing || (state == .preparing && temporaryOutputURL != nil)
        else { return false }
        shutdown = completion
        if state == .recording { stopRecording() }
        return true
    }

    private func selectRegion() {
        guard state == .selecting else { return }
        state = .preparing
        pickerPanel.closeAndRestorePreviousApplication()
        Task { [weak self] in
            guard let self else { return }
            do {
                try await Task.sleep(for: .milliseconds(200))
                let images = try await NativeScreenCaptureService().capture(regions: ScreenshotCoordinator.screenRegions())
                let overlay = ScreenSelectionOverlayController(
                    isEnglish: context?.globalUtilityIsEnglish == true, frozenCaptures: images
                )
                overlay.onCancel = { [weak self] in
                    self?.overlay = nil
                    self?.state = .idle
                }
                overlay.onComplete = { [weak self] selection in
                    guard let self else { return }
                    self.overlay = nil
                    let region = selection.captureRegion
                    guard let target = pickerViewModel.targets.first(where: {
                        $0.kind == .display && $0.nativeID == region.displayID
                    }) else { state = .idle; return }
                    state = .selecting
                    beginRecording(target: target, capturesSystemAudio: pickerViewModel.capturesSystemAudio, region: region)
                }
                self.overlay = overlay
                overlay.present()
            } catch {
                state = .idle
                presentError(localized("无法框选区域", "Region unavailable"), detail: error.localizedDescription)
            }
        }
    }

    private func beginRecording(
        target: NativeScreenRecordingTarget,
        capturesSystemAudio: Bool,
        region: NativeScreenCaptureRegion? = nil
    ) {
        guard state == .selecting else { return }
        pickerViewModel.cancelLoading()
        state = .preparing
        let isEnglish = context?.globalUtilityIsEnglish == true
        interruption = nil
        pickerPanel.closeAndRestorePreviousApplication()
        let temporaryURL = Self.recordingTemporaryDirectory
            .appendingPathComponent(UUID().uuidString)
            .appendingPathExtension("mov")
        temporaryOutputURL = temporaryURL
        Task { [weak self, service] in
            try? await Task.sleep(for: .milliseconds(300))
            guard let self else { return }
            do {
                try await service.start(
                    target: target,
                    outputURL: temporaryURL,
                    capturesSystemAudio: capturesSystemAudio,
                    microphone: pickerViewModel.microphone,
                    region: region,
                    quality: pickerViewModel.quality
                ) { [weak self] reason in
                    Task { @MainActor in
                        guard let self, self.temporaryOutputURL == temporaryURL,
                              self.state == .preparing || self.state == .recording else { return }
                        self.interruption = reason
                        self.stopRecording()
                    }
                }
                state = .recording
                if interruption != nil || shutdown != nil { stopRecording(); return }
                controlPanel.present(isEnglish: isEnglish, menuOnly: pickerViewModel.hideControls)
            } catch {
                state = .idle
                defer { shutdown?() }
                temporaryOutputURL = nil
                controlPanel.dismiss()
                recover(temporaryURL, error: error)
            }
        }
    }

    private func stopRecording() {
        guard state == .recording else { return }
        state = .finishing
        controlPanel.dismiss()
        Task { [weak self, service] in
            guard let self else { return }
            defer { shutdown?() }
            do {
                let temporaryURL = try await service.stop()
                let finalURL = try await AppCancellableDetachedWork.run {
                    try Self.moveToRecordingDirectory(temporaryURL)
                }
                state = .idle
                temporaryOutputURL = nil
                resultToast.present(
                    url: finalURL,
                    isEnglish: context?.globalUtilityIsEnglish == true
                )
                if let interruption, shutdown == nil {
                    presentError(localized("录屏已中断，已保存收到的画面", "Recording interrupted. Available frames saved."),
                                 detail: interruption + "\n" + finalURL.path)
                }
            } catch {
                let source = temporaryOutputURL
                temporaryOutputURL = nil
                if let source { recover(source, error: error) }
                state = .idle
            }
        }
    }

    private func recover(_ source: URL, error: Error) {
        Self.logger.error("Recording failed: \(error.localizedDescription, privacy: .public)")
        let title = localized("录屏失败", "Recording failed")
        // Missing metadata does not imply that the file is empty.
        let size = try? source.resourceValues(forKeys: [.fileSizeKey]).fileSize
        guard size != 0, FileManager.default.fileExists(atPath: source.path) else {
            if size == 0 { try? FileManager.default.removeItem(at: source) }
            if shutdown == nil { presentError(title, detail: error.localizedDescription) }
            return
        }
        guard shutdown == nil else { return }
        let alert = NSAlert()
        alert.messageText = localized("录屏未能保存到目标目录", "Recording could not be saved to the destination")
        alert.informativeText = error.localizedDescription + "\n" +
            localized("已保留原文件，可能不完整。", "Original retained. It may be incomplete.") + "\n" + source.path
        alert.addButton(withTitle: localized("另存为…", "Save As…"))
        alert.addButton(withTitle: localized("在访达显示", "Show in Finder"))
        NSApp.activate(ignoringOtherApps: true)
        if alert.runModal() == .alertFirstButtonReturn {
            let panel = NSSavePanel()
            panel.nameFieldStringValue = Self.recordingFilename()
            panel.allowedContentTypes = [.quickTimeMovie]
            if panel.runModal() == .OK, let url = panel.url {
                do {
                    let saved = try CaptureFile.install(source, as: url)
                    resultToast.present(url: saved, isEnglish: context?.globalUtilityIsEnglish == true)
                    return
                } catch { presentError(title, detail: error.localizedDescription) }
            }
        }
        NSWorkspace.shared.activateFileViewerSelecting([source])
    }

    nonisolated private static func moveToRecordingDirectory(_ temporaryURL: URL) throws -> URL {
        let directory = FileManager.default.urls(for: .moviesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("ChatOS", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return try CaptureFile.install(temporaryURL, as: directory.appendingPathComponent(Self.recordingFilename()))
    }

    private func ensureScreenCapturePermission() -> Bool {
        if NativeSystemPermissionService.hasScreenCaptureAccess
            || NativeSystemPermissionService.requestScreenCaptureAccess() {
            return true
        }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = localized(
            "需要屏幕录制权限",
            "Screen Recording Permission Required"
        )
        alert.informativeText = localized(
            "ChatOS 需要屏幕录制权限才能录制显示器或窗口。授权后可能需要重新启动客户端。",
            "ChatOS needs Screen Recording access to record a display or window. You may need to restart the app after granting access."
        )
        alert.addButton(withTitle: localized("打开系统设置", "Open System Settings"))
        alert.addButton(withTitle: localized("取消", "Cancel"))
        NSApp.activate(ignoringOtherApps: true)
        if alert.runModal() == .alertFirstButtonReturn {
            NativeSystemPermissionService.openScreenCapturePrivacySettings()
        }
        return false
    }

    private func presentError(_ title: String, detail: String) {
        let alert = NSAlert()
        alert.alertStyle = .critical
        alert.messageText = title
        alert.informativeText = detail
        alert.addButton(withTitle: localized("好", "OK"))
        NSApp.activate(ignoringOtherApps: true)
        alert.runModal()
    }

    private func localized(_ chinese: String, _ english: String) -> String {
        context?.globalUtilityIsEnglish == true ? english : chinese
    }

    private static var recordingTemporaryDirectory: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("ChatOS", isDirectory: true)
            .appendingPathComponent("RecordingTemp", isDirectory: true)
    }

    nonisolated private static func recordingFilename() -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd 'at' HH.mm.ss"
        return "ChatOS Recording \(formatter.string(from: Date())).mov"
    }
}
