import Foundation

@MainActor
final class AgentChangeRefreshCoalescer {
    private let delay: Duration
    private let immediate: Bool
    private let refresh: @MainActor () async -> Void
    private var refreshTask: Task<Void, Never>?
    private var receivedChangeDuringRefresh = false

    init(
        delay: Duration = .milliseconds(120),
        immediate: Bool = false,
        refresh: @escaping @MainActor () async -> Void
    ) {
        self.delay = delay
        self.immediate = immediate
        self.refresh = refresh
    }

    func signal() {
        if refreshTask != nil {
            receivedChangeDuringRefresh = true
            return
        }
        refreshTask = Task { [weak self] in
            await self?.runRefreshLoop()
        }
    }

    func cancel() {
        refreshTask?.cancel()
        refreshTask = nil
        receivedChangeDuringRefresh = false
    }

    private func runRefreshLoop() async {
        // A newly claimed delivery should expose pause immediately. After
        // that first read, sample the latest state once per busy interval.
        if immediate, !Task.isCancelled {
            receivedChangeDuringRefresh = false
            await refresh()
        }
        while !Task.isCancelled {
            do {
                try await Task.sleep(for: delay)
            } catch {
                return
            }
            guard !Task.isCancelled else { return }
            if immediate && !receivedChangeDuringRefresh { break }
            receivedChangeDuringRefresh = false
            await refresh()
            if !immediate && !receivedChangeDuringRefresh { break }
        }
        // cancel() already cleared this task. A new signal may now own the slot.
        guard !Task.isCancelled else { return }
        refreshTask = nil
        receivedChangeDuringRefresh = false
    }
}
