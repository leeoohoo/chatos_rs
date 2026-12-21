import ChatOSCore
import Foundation

struct ConversationLiveCard: Equatable {
    let taskID: String
    let runID: String?
    let title: String
    let status: String
    let startedAt: Date?
    let activity: MessageTaskRunActivity?

    init(_ task: MessageTask) {
        taskID = task.id
        runID = task.lastRunID
        title = task.title
        status = task.normalizedStatus
        startedAt = task.lastRun?.startedAt ?? task.createdAt
        activity = task.currentDisplayActivity
    }

    func matches(_ callback: TaskExecutionCallbackReference?) -> Bool {
        guard let callback, callback.taskID == taskID else { return false }
        return callback.runID == runID
    }

    func reply(for turn: ConversationTurn) -> ConversationAssistantReply {
        let id = "task_runner_callback::\(turn.userMessage.id)::\(taskID)::\(runID ?? "pending")"
        return .init(
            message: .init(id: id, role: .assistant, text: title, createdAt: startedAt ?? turn.startedAt),
            taskCallback: .init(
                taskID: taskID, runID: runID, status: status,
                sourceSessionID: turn.sessionID, sourceTurnID: turn.id,
                sourceUserMessageID: turn.userMessage.id
            )
        )
    }
}

/// One shared graph read per active turn, independent of its notification policy.
/// Never insert a synthetic reply in the history store, model context or Memory.
@MainActor
final class ConversationLiveTasks {
    private(set) var cards: [String: [ConversationLiveCard]] = [:]
    private var workers: [String: Task<Void, Never>] = [:]
    private var activeHints: Set<String> = []

    func sync(_ turns: [ConversationTurn], in model: ConversationSessionViewModel) {
        let active = Set(turns.lazy.filter { $0.hasActiveTaskGraph == true }.map(\.id))
        let removed = Set(workers.keys).union(cards.keys).subtracting(turns.lazy.map(\.id))
        let ended = activeHints.subtracting(active).union(removed)
        for id in ended {
            workers.removeValue(forKey: id)?.cancel()
            cards[id] = nil
        }
        if !ended.isEmpty { publish(in: model) }
        let added = active.subtracting(activeHints)
        activeHints = active
        observe(added, in: model)
    }

    func observe(_ turnIDs: Set<String>, in model: ConversationSessionViewModel) {
        guard let useCase = model.messageTaskGraphUseCase,
              let activation = model.activationState.activeSession else { return }
        let needed = turnIDs.filter { workers[$0] == nil }
        guard !needed.isEmpty else { return }
        for turn in model.turns where needed.contains(turn.id) && turn.hasStoredTaskGraph == true {
            guard turn.isTaskGraphAvailable else { continue }
            let lookup = turn.resolvedMessageTaskLookup
            let id = turn.id
            let messageID = turn.userMessage.id
            workers[id] = Task { [weak model, weak self] in
                var failures = 0
                while !Task.isCancelled {
                    do {
                        let graph = try await useCase.loadGraph(
                            messageID: messageID, lookup: lookup, preservingStable: nil
                        )
                        guard !Task.isCancelled, let self, let model,
                              model.activationState.accepts(activation), model.isLocalAgentRuntimeReady else { return }
                        let next = graph.nodes.compactMap { node -> ConversationLiveCard? in
                            guard node.isCurrentMessage, node.task.isActive,
                                  node.task.sourceTurnID.map({ $0 == id }) ?? true,
                                  node.task.sourceSessionID.map({ $0 == model.sessionID }) ?? true else { return nil }
                            return ConversationLiveCard(node.task)
                        }
                        if (self.cards[id] ?? []) != next {
                            let changedRows = self.cards[id]?.map(\.taskID) != next.map(\.taskID)
                                || self.cards[id]?.map(\.runID) != next.map(\.runID)
                            self.cards[id] = next.isEmpty ? nil : next
                            if changedRows { model.rebuildTimelineItems() }
                            model.timelineObservationState.invalidate()
                        }
                        if next.isEmpty { break }
                        failures = 0
                    } catch {
                        guard !Task.isCancelled else { return }
                        failures += 1
                        if failures >= 3 && self?.cards[id] == nil { break }
                    }
                    guard model != nil, self != nil else { return }
                    do { try await Task.sleep(for: .seconds(failures == 0 ? 2 : 5)) }
                    catch { return }
                }
                if !Task.isCancelled { self?.workers[id] = nil }
            }
        }
    }

    func card(for reply: ConversationAssistantReply, turnID: String) -> ConversationLiveCard? {
        guard let callback = reply.taskCallback,
              callback.event.map({ ["task.run.started", "task.started"].contains($0) }) ?? true else {
            return nil
        }
        return cards[turnID]?.first { $0.matches(callback) }
    }

    func stop(in model: ConversationSessionViewModel) {
        workers.values.forEach { $0.cancel() }
        workers.removeAll()
        activeHints.removeAll()
        guard !cards.isEmpty else { return }
        cards.removeAll()
        publish(in: model)
    }

    private func publish(in model: ConversationSessionViewModel) {
        model.rebuildTimelineItems()
        model.timelineObservationState.invalidate()
    }
}
