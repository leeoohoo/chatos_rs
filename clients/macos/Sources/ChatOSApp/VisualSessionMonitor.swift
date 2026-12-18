import ChatOSConnector
import Foundation

@MainActor
final class VisualSessionMonitor {
    private var monitorTask: Task<Void, Never>?
    private var changeTask: Task<Void, Never>?
    private var sleepTask: Task<Void, Never>?
    private var monitorGeneration: UInt64 = 0
    private var needsRefresh = false

    func start(
        service: NativeLocalConnectorService,
        store: VisualSessionPresentationStore,
        hasSelection: @escaping @MainActor () -> Bool,
        publish: @escaping @MainActor ([PreparedVisualSession]) -> Void
    ) {
        guard monitorTask == nil else { return }
        monitorGeneration &+= 1
        let generation = monitorGeneration
        monitorTask = Task { [weak self] in
            // Register the invalidation observer before the first snapshot so a session created
            // during startup cannot fall into the consistency-polling window.
            let changes = await service.pluginVisualSessionChanges()
            guard !Task.isCancelled,
                  self?.monitorGeneration == generation else { return }
            let changeTask = Task { [weak self] in
                for await _ in changes {
                    guard !Task.isCancelled else { return }
                    self?.wake(generation: generation)
                }
            }
            self?.setChangeTask(changeTask, generation: generation)
            defer {
                changeTask.cancel()
                self?.clearChangeTask(generation: generation)
            }
            while !Task.isCancelled {
                let hasSelectedConversation = hasSelection()
                let selectedPresentation = hasSelectedConversation
                    ? store.selectedPresentation
                    : nil
                let isSelectedSessionExpanded = selectedPresentation?.isExpanded == true
                let selectedAdapterSessionID = VisualSessionPollingPolicy.shouldLoadFrameData(
                    hasSelectedConversation: hasSelectedConversation,
                    isSelectedSessionExpanded: isSelectedSessionExpanded
                ) ? selectedPresentation?.session.adapterSessionID : nil
                let preferredAdapterSessionIDs = selectedAdapterSessionID.map { Set([$0]) } ?? []
                let existingFrames = Dictionary(uniqueKeysWithValues:
                    store.presentations.compactMap { presentation in
                        presentation.frameImage.map {
                            (VisualSessionFrameIdentity(
                                adapterSessionID: presentation.session.adapterSessionID,
                                frameSequence: presentation.session.frameSequence
                            ), $0)
                        }
                    }
                )
                let knownFrameSequences = Dictionary(uniqueKeysWithValues:
                    existingFrames.keys.map { ($0.adapterSessionID, $0.frameSequence) }
                )
                let sessions = await service.fetchPluginVisualSessions(
                    loadFrameDataForAdapterSessionIDs: preferredAdapterSessionIDs,
                    knownFrameSequencesByAdapterSessionID: knownFrameSequences
                )
                guard !Task.isCancelled else { return }
                let preparedSessions = await VisualSessionFrameDecoder.prepare(
                    sessions,
                    reusing: existingFrames
                )
                guard !Task.isCancelled else { return }
                publish(preparedSessions)
                let nextHasSelectedConversation = hasSelection()
                let nextIsSelectedSessionExpanded = nextHasSelectedConversation
                    && store.selectedPresentation?.isExpanded == true
                let interval = VisualSessionPollingPolicy.interval(
                    hasSessions: !sessions.isEmpty,
                    hasSelectedConversation: nextHasSelectedConversation,
                    isSelectedSessionExpanded: nextIsSelectedSessionExpanded
                )
                if self?.needsRefresh == true {
                    self?.needsRefresh = false
                    continue
                }
                let sleepTask = Task {
                    do {
                        try await Task.sleep(for: interval)
                    } catch {}
                }
                self?.setSleepTask(sleepTask, generation: generation)
                await withTaskCancellationHandler {
                    await sleepTask.value
                } onCancel: {
                    sleepTask.cancel()
                }
                self?.clearSleepTask(generation: generation)
                guard !Task.isCancelled else { return }
            }
        }
    }

    func stop() {
        monitorGeneration &+= 1
        needsRefresh = false
        monitorTask?.cancel()
        monitorTask = nil
        changeTask?.cancel()
        changeTask = nil
        sleepTask?.cancel()
        sleepTask = nil
    }

    private func setSleepTask(
        _ task: Task<Void, Never>,
        generation: UInt64
    ) {
        guard monitorGeneration == generation else {
            task.cancel()
            return
        }
        sleepTask = task
    }

    private func setChangeTask(
        _ task: Task<Void, Never>,
        generation: UInt64
    ) {
        guard monitorGeneration == generation else {
            task.cancel()
            return
        }
        changeTask = task
    }

    private func clearChangeTask(generation: UInt64) {
        guard monitorGeneration == generation else { return }
        changeTask = nil
    }

    private func clearSleepTask(generation: UInt64) {
        guard monitorGeneration == generation else { return }
        sleepTask = nil
    }

    private func wake(generation: UInt64) {
        guard monitorGeneration == generation else { return }
        // A change during fetch/decode must not be lost before the long idle sleep starts.
        if let sleepTask { sleepTask.cancel() } else { needsRefresh = true }
    }
}
