import ChatOSCore
import ChatOSConnector
import ChatOSMediaWorkerClient
import Foundation

extension ConversationSessionViewModel {
    func startRealtime(activation: ConversationSessionActivation) {
        guard activationState.accepts(activation),
              let realtimeUseCase,
              realtimeTask == nil else { return }
        let sessionID = sessionID

        realtimeTask = Task { [weak self] in
            var retryDelay: Duration = .seconds(1)
            var streamError: String?
            while !Task.isCancelled, self?.acceptsRealtime(activation) == true {
                let stream = await realtimeUseCase.events(sessionID: sessionID)
                do {
                    for try await signal in stream {
                        guard !Task.isCancelled,
                              let self, self.acceptsRealtime(activation) else { return }
                        retryDelay = .seconds(1)
                        if let streamError, self.historyError == streamError {
                            self.historyError = nil
                        }
                        streamError = nil
                        switch realtimeUseCase.action(for: signal) {
                        case .refreshAskUserPrompts:
                            self.scheduleRealtimePromptRefresh(activation: activation)
                        case let .failure(message):
                            self.sendError = message
                            self.refreshLatestSilently()
                        case let .refreshTaskGraphs(turnIDs):
                            // A task can start without a conversation writeback. Only recheck
                            // loaded candidates whose last page had no local graph.
                            let missing = turnIDs.intersection(self.missingTaskGraphTurnIDs)
                            self.liveTasks.observe(turnIDs.subtracting(missing), in: self)
                            if !missing.isEmpty {
                                self.enqueueLiveHistoryRefresh(missing, activation: activation)
                            }
                        case .refreshHistory:
                            if let turnIDs = signal.localHistoryTurnIDs {
                                self.enqueueLiveHistoryRefresh(turnIDs, activation: activation)
                                if signal.eventName == "local_conversation_reconcile" {
                                    if self.historySource == .localPreview { self.refreshLatestSilently() }
                                    if self.askUserPromptActivationTask == nil {
                                        self.scheduleRealtimePromptRefresh(activation: activation)
                                    }
                                }
                            } else {
                                self.refreshLatestSilently()
                            }
                        case .ignore:
                            break
                        }
                    }
                } catch {
                    guard !Task.isCancelled, self?.acceptsRealtime(activation) == true else { return }
                    streamError = error.localizedDescription
                    self?.historyError = streamError
                }
                do {
                    try await Task.sleep(for: retryDelay)
                } catch {
                    return
                }
                retryDelay = min(retryDelay * 2, .seconds(8))
            }
        }
    }

    private func acceptsRealtime(_ activation: ConversationSessionActivation) -> Bool {
        activationState.accepts(activation) && isLocalAgentRuntimeReady
    }

    func scheduleRealtimePromptRefresh(activation: ConversationSessionActivation) {
        askUserPromptActivationTask?.cancel()
        guard let request = beginAskUserPromptRefresh() else { return }
        askUserPromptActivationTask = Task { [weak self] in
            let result = await awaitAskUserPromptRefresh(request.task)
            guard !Task.isCancelled, let self, self.acceptsRealtime(activation) else { return }
            self.finishAskUserPromptRefresh(result, token: request.token)
            self.askUserPromptActivationTask = nil
        }
    }

    private func enqueueLiveHistoryRefresh(
        _ turnIDs: Set<String>,
        activation: ConversationSessionActivation
    ) {
        liveHistoryNeedsReconcile = liveHistoryNeedsReconcile || turnIDs.isEmpty
        liveHistoryTurnIDs.formUnion(turnIDs)
        guard liveHistoryTask == nil, let historyUseCase else { return }
        let sessionID = sessionID
        liveHistoryTask = Task { [weak self] in
            var delay: Duration = .milliseconds(35)
            while !Task.isCancelled {
                do {
                    // Fix the coalescing window when the first event arrives.
                    try await Task.sleep(for: delay)
                } catch {
                    return
                }
                guard self?.acceptsRealtime(activation) == true,
                      let batches = self?.takeLiveHistoryBatches(),
                      !batches.isEmpty else { break }
                do {
                    for turnIDs in batches {
                        guard !Task.isCancelled,
                              let generation = self?.nextHistoryRequestGeneration() else { return }
                        let snapshot = try await historyUseCase.loadLive(
                            sessionID: sessionID,
                            turnIDs: turnIDs,
                            requestGeneration: generation
                        )
                        guard !Task.isCancelled, let self,
                              self.acceptsRealtime(activation) else { return }
                        self.applyHistorySnapshot(snapshot)
                    }
                    delay = .milliseconds(35)
                } catch ConversationHistoryRefreshError.notFound {
                    // The normal initial-history request owns conversation creation.
                } catch {
                    guard !Task.isCancelled, let self,
                          self.acceptsRealtime(activation) else { return }
                    self.liveHistoryNeedsReconcile = self.liveHistoryNeedsReconcile
                        || batches.contains(where: \.isEmpty)
                    self.liveHistoryTurnIDs.formUnion(batches.joined())
                    delay = max(.seconds(1), min(delay * 2, .seconds(8)))
                }
                guard self?.hasPendingLiveHistory == true else { break }
            }
            guard !Task.isCancelled, self?.acceptsRealtime(activation) == true else { return }
            self?.liveHistoryTask = nil
        }
    }

    private var hasPendingLiveHistory: Bool {
        liveHistoryNeedsReconcile || !liveHistoryTurnIDs.isEmpty
    }

    private func takeLiveHistoryBatches() -> [[String]] {
        var turnIDs = liveHistoryTurnIDs
        var batches: [[String]] = []
        if liveHistoryNeedsReconcile {
            batches.append([])
            turnIDs.formUnion(turns.filter { $0.revision > 0 }.map(\.id))
        }
        cancelPendingLiveHistory()
        let sortedTurnIDs = turnIDs.sorted()
        let maximumBatchSize = 100
        for start in stride(from: 0, to: sortedTurnIDs.count, by: maximumBatchSize) {
            batches.append(Array(sortedTurnIDs[start..<min(start + maximumBatchSize, sortedTurnIDs.count)]))
        }
        return batches
    }

    func cancelLiveHistoryRefresh() {
        liveHistoryTask?.cancel()
        liveHistoryTask = nil
        cancelPendingLiveHistory()
    }

    private func cancelPendingLiveHistory() {
        liveHistoryNeedsReconcile = false
        liveHistoryTurnIDs.removeAll()
    }
}
