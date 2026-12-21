import ChatOSCore
import Combine
import Foundation

@MainActor
final class GlobalUtilityCoordinator {
    let preferences: GlobalUtilityPreferencesStore
    let hotKeys: GlobalHotKeyService

    private weak var context: (any GlobalUtilityContext)?
    private var screenshotCoordinator: ScreenshotCoordinator?
    private var quickSearchCoordinator: QuickSearchCoordinator?
    private var clipboardCoordinator: ClipboardHistoryCoordinator?
    private var screenRecordingCoordinator: ScreenRecordingCoordinator?
    private var cancellables = Set<AnyCancellable>()
    private var hasStarted = false

    init(context: any GlobalUtilityContext, preferences: GlobalUtilityPreferencesStore) {
        self.preferences = preferences
        self.hotKeys = GlobalHotKeyService()
        self.context = context
    }

    private func search(_ context: any GlobalUtilityContext) -> QuickSearchCoordinator {
        if let quickSearchCoordinator { return quickSearchCoordinator }
        let quickSearchCoordinator = QuickSearchCoordinator(context: context)
        self.quickSearchCoordinator = quickSearchCoordinator
        quickSearchCoordinator.shortcutLabelProvider = { [weak self] in
            guard let self else { return "⌘ Space" }
            if case let .registered(activeHotKey, _) = self.hotKeys.states[.quickSearch] {
                return activeHotKey.displayName
            }
            return self.preferences.hotKey(for: .quickSearch).displayName
        }
        quickSearchCoordinator.onBuiltInAction = { [weak self, weak context] action in
            guard let self else { return }
            switch action {
            case .screenshot:
                self.startScreenshotAfterDismissingCommandPanels()
            case .screenRecording:
                self.perform(.screenRecording)
            case .clipboardHistory:
                self.perform(.clipboardHistory)
            case .openSettings:
                context?.globalUtilityOpenSettings(runtimePermissions: false)
            case .openRuntimePermissions:
                context?.globalUtilityOpenSettings(runtimePermissions: true)
            }
        }
        return quickSearchCoordinator
    }

    private func reconfigure() {
        hotKeys.reconfigure(preferences: preferences)
        if preferences.isEnabled, preferences.clipboardEnabled, let context {
            if clipboardCoordinator == nil { clipboardCoordinator = ClipboardHistoryCoordinator(context: context) }
            clipboardCoordinator?.configure(preferences)
        } else {
            clipboardCoordinator?.setMonitoringEnabled(false)
            _ = clipboardCoordinator?.dismissIfPresented()
            clipboardCoordinator = nil
        }
        if !preferences.isEnabled || !preferences.quickSearchEnabled {
            _ = quickSearchCoordinator?.dismissIfPresented()
            quickSearchCoordinator = nil
        }
    }

    func finishBeforeExit(_ completion: @escaping () -> Void) -> Bool {
        screenRecordingCoordinator?.finishBeforeExit(completion) == true
    }

    func start() {
        guard !hasStarted else { return }
        hasStarted = true
        hotKeys.onAction = { [weak self] action in
            self?.perform(action)
        }
        preferences.$configurationRevision
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                guard let self else { return }
                self.reconfigure()
            }
            .store(in: &cancellables)
        reconfigure()
    }

    func stop() {
        hotKeys.stop()
        clipboardCoordinator?.setMonitoringEnabled(false)
        cancellables.removeAll()
        hasStarted = false
    }

    func trigger(_ action: GlobalUtilityAction) {
        perform(action)
    }

    private func perform(_ action: GlobalUtilityAction) {
        guard let context else { return }
        switch action {
        case .screenshot:
            startScreenshotAfterDismissingCommandPanels()
        case .quickSearch:
            search(context).toggle()
        case .clipboardHistory:
            if clipboardCoordinator == nil {
                clipboardCoordinator = ClipboardHistoryCoordinator(context: context)
                clipboardCoordinator?.configure(preferences)
            }
            clipboardCoordinator?.toggle()
        case .screenRecording:
            if screenRecordingCoordinator == nil { screenRecordingCoordinator = ScreenRecordingCoordinator(context: context) }
            screenRecordingCoordinator?.toggle()
        }
    }

    private func startScreenshotAfterDismissingCommandPanels() {
        guard let context else { return }
        if screenshotCoordinator == nil { screenshotCoordinator = ScreenshotCoordinator(context: context) }
        let dismissedQuickSearch = quickSearchCoordinator?.dismissIfPresented() == true
        let dismissedClipboard = clipboardCoordinator?.dismissIfPresented() == true
        let dismissedRecordingPicker = screenRecordingCoordinator?.dismissPickerIfPresented() == true
        let dismissedPanel = dismissedQuickSearch || dismissedClipboard || dismissedRecordingPicker

        guard dismissedPanel else {
            screenshotCoordinator?.start()
            return
        }

        // Restoring the previously active application is asynchronous at the
        // WindowServer boundary. Let it become frontmost before creating the
        // screen-selection windows so no command panel can remain above them.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
            self?.screenshotCoordinator?.start()
        }
    }
}
