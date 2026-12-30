import ChatOSCore
import ChatOSConnector
import Foundation

extension VoiceLiveDialogue {
    /// A commitment buys a bounded opportunity to speak. Progress alone
    /// never starts a model loop. No second check without new facts.
    func watch(_ job: Work, enabled: Bool) {
        let eligible = enabled && job.active && !["stopping", "unknown"].contains(job.fact.state)
        if !eligible {
            job.check?.cancel()
            job.check = nil
            pending.remove("progress_check:" + job.fact.ref)
        }
        guard eligible != job.fact.watching else { return }
        job.fact.watching = eligible
        record(job, progress: false)
    }

    func scheduleCheck(_ job: Work) {
        guard !closed, job.fact.watching, job.active, job.fact.state != "stopping", job.check == nil,
              job.checksLeft > 0, !checkDelays.isEmpty, job.lastCheckSequence != job.fact.sequence else { return }
        let delay = checkDelays[min(2 - job.checksLeft, checkDelays.count - 1)]
        job.check = Task { [weak self, weak job] in
            do { try await Task.sleep(for: delay) } catch { return }
            guard let self, let job, !self.closed, job.fact.watching, job.active else { return }
            job.check = nil
            job.checksLeft -= 1
            job.lastCheckSequence = job.fact.sequence
            self.remaining = max(self.remaining, 1)
            self.notify("progress_check:" + job.fact.ref)
        }
    }

    func receive(_ reply: ProjectAgentMessage) {
        guard !closed else { return }
        guard let job = jobs.first(where: {
            guard let root = $0.delivery?.messageID else { return false }
            return reply.rootMessageID == root || reply.replyToMessageID == root
        }) else {
            if jobs.contains(where: { $0.isFormal && $0.delivery == nil && $0.active }) {
                early = Array((early + [reply]).suffix(64))
            }
            return
        }
        guard !gate.replies([reply]).isEmpty, job.fact.state != "cancelled" else { return }
        if let notice = DirectTaskNotice(reply), let key = reply.causationID {
            guard job.apply(notice, key: key) else { return }
            record(job)
            if notice.kind.isFinal, job.fact.state != "stopping" { notify("task_result") }
        } else {
            guard job.fact.state != "cancelled" else { return }
            let delivered = reply.attachmentItems.isEmpty ? "private_chat" : "private_chat_with_attachment"
            update(job, job.fact.state, detail: "\(delivered): \(reply.content)")
            notify("private_reply")
        }
    }

    /// Store observation recovers lost wakeups. Ordinary activity never
    /// starts a model loop or interrupts speech.
    func observe(_ job: Work, delivery: ProjectAgentDelivery) {
        job.monitor?.cancel()
        job.monitor = Task { [weak self, weak job, session] in
            var failures = 0
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(failures == 0 ? 1500 : 5000))
                guard !Task.isCancelled, let job, self?.closed == false else { return }
                do {
                    let progress = try await session.progress(delivery)
                    let executing = progress.attempts.contains { !$0.finished }
                    let status = executing ? VoiceTaskStatus.running : progress.manager
                    guard let self, !Task.isCancelled, !self.closed else { return }
                    failures = 0
                    for attempt in progress.attempts {
                        let prior = job.fact.graphs[attempt.graph]
                        guard job.reconcile(attempt) else { continue }
                        let newResult = attempt.finished && (prior?.terminal != true || prior?.version != attempt.version)
                        self.record(job, progress: !attempt.finished || newResult)
                        if newResult { self.notify("task_result") }
                    }
                    let state: String = switch status {
                    case .completed: "manager_finished"
                    case .running where !executing: "manager_running"
                    default: status.rawValue
                    }
                    if job.fact.state != state {
                        self.update(job, state)
                        if status == .needsReview || status == .failed || status == .cancelled {
                            self.notify("delivery_status")
                        }
                    }
                    if status != .running && status != .pending { return }
                } catch {
                    guard !Task.isCancelled, let self, !self.closed else { return }
                    failures += 1
                    if failures == 3 {
                        self.update(job, "unknown", detail: "Last status could not be verified.")
                        self.notify("status_unavailable")
                    }
                    if failures >= 6 || error as? AgentGroupChatError == .permissionDenied { return }
                }
            }
        }
    }
}
