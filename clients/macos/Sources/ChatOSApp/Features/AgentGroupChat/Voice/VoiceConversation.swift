import ChatOSAgentRuntime
import ChatOSConnector
import ChatOSCore
import Foundation

/// Owns one call. Interrupting playback never cancels an admitted delivery.
@MainActor
final class VoiceConversation {
    enum Mode { case live, legacy }
    private let live: VoiceLiveDialogue?

    enum Event: Equatable {
        case speech(String)
        case caption(String)
        case thinking(Bool)
        case error(String)
    }

    private struct Segment {
        let text: String
        let caption: String
        let reply: UUID
        let work: VoiceWork?
        let notice: Bool
    }

    private let session: LocalAgentVoiceSession
    private let schedule: () -> Void
    private let emit: (Event) -> Void
    private var memory = VoiceCallMemory()
    private var gate: VoiceReplyGate
    private var listener: Task<Void, Never>?
    private var response: Task<Void, Never>?
    private var compression: Task<Void, Never>?
    private var generation = UUID()
    private var readout = VoiceReadout()
    private var closed = false
    private var userSpeaking = false
    private var playing: Segment?
    private var foreground = [Segment]()
    private var background = [Segment]()
    private var jobs = [VoiceWork]()
    private var turn = 0
    private var clarification: (VoiceWork.Control, [VoiceWork])?
    private var posting = 0
    private var earlyResults = [ProjectAgentMessage]()

    init(session: LocalAgentVoiceSession, owner: String, room: String, agent: String,
         mode: Mode = .live, prepare: @escaping (String) -> Void = { _ in },
         schedule: @escaping () -> Void, emit: @escaping (Event) -> Void) {
        self.session = session
        self.schedule = schedule
        self.emit = emit
        gate = VoiceReplyGate(owner: owner, room: room, agent: agent)
        live = mode == .live ? VoiceLiveDialogue(session: session, gate: gate, schedule: schedule,
                                                 prepare: prepare, emit: emit) : nil
        listener = Task { [weak self] in
            for await reply in session.replies {
                guard let self, !self.closed else { return }
                if let live = self.live { live.receive(reply) } else { self.receive(reply) }
            }
        }
    }

    func submit(_ text: String, id: UUID) {
        if let live { return live.submit(text, id: id) }
        guard !closed else { return }
        interrupt()
        userSpeaking = false
        turn += 1
        let recalled = memory.recall(text)
        memory.user(text)
        let token = generation
        if let recalled {
            clarification = nil
            say(recalled)
            compressIfNeeded()
            return
        }
        emit(.thinking(true))
        response = Task { [weak self] in
            guard let self, self.generation == token else { return }
            defer {
                if self.generation == token {
                    self.response = nil
                    self.emit(.thinking(false))
                    self.pump()
                    self.compressIfNeeded()
                }
            }
            do {
                try await self.respond(text, id: id, token: token)
            } catch {
                guard !self.closed, self.generation == token, !Task.isCancelled else { return }
                self.emit(.error(error.localizedDescription))
            }
        }
    }

    private func respond(_ text: String, id: UUID, token: UUID) async throws {
        let line = VoicePolicy.compact(text)
        let active = jobs.filter(\.active)
        let last = jobs.last { !$0.suppressed }
        let pending = clarification
        clarification = nil
        if let (action, choices) = pending, let job = VoiceWork.selection(line, from: choices) {
            try await control(action, job: job, token: token)
            return
        }
        if let action = VoiceWork.control(line) {
            if active.isEmpty && action == .cancel {
                say("好，先不说这个了。")
                return
            }
            let explicit = line.contains("刚才") || line.contains("上一个")
            if active.count > 1 && !explicit {
                clarification = (action, active)
                say("有几件事在处理，你指的是哪一个？")
                return
            }
            if let job = explicit ? last : (active.last ?? last) {
                try await control(action, job: job, token: token)
                return
            }
            if action != .progress {
                say("这次通话里没有可取消的请求。")
                return
            }
        }

        let previous = last.flatMap { turn - $0.turn <= 3 || $0.active ? $0 : nil }
        let continuation = previous?.isQueryContinuation(line) == true
        let isCorrection = VoiceWork.isCorrection(line)
        let currentTurn = turn
        if !continuation && !VoicePolicy.requiresAgent(text) {
            let state = active.suffix(3).map(\.context).joined(separator: "\n")
            if let answer = try await session.answer(memory.recent, digest: memory.digest, work: state,
                                                      onText: { [weak self] delta in
                await self?.receive(delta, token: token)
            }) {
                guard !closed, generation == token else { return }
                if !userSpeaking { emit(.caption(answer)) }
                if let tail = readout.finish(answer) { enqueue(tail, caption: answer) }
                return
            }
        }
        try Task.checkCancellation()
        guard !closed, generation == token else { return }
        let (reference, liveContext) = taskReference(line, previous: previous, continuation: continuation)
        if continuation && isCorrection, let previous {
            // Suppress even a late reply from a query that is already running.
            previous.status = try await session.taskStatus(previous.delivery, cancelPending: true)
            previous.stop()
        }
        try Task.checkCancellation()
        posting += 1
        defer {
            posting -= 1
            if posting == 0 { earlyResults.removeAll() }
        }
        let post = try await session.submitTask(text, utterance: id, reference: reference, liveContext: liveContext)
        guard let delivery = post.deliveries.first else { return }
        // After commit, always wake the scheduler, even during interruption.
        defer { schedule() }
        guard !closed else { return }
        gate.admit(post.message.id)
        let work = VoiceWork(delivery: delivery, question: text, reference: reference, turn: currentTurn)
        jobs.append(work)
        observe(work)
        // A scheduler already draining the queue may reply before submitTask
        // returns to the main actor. Recheck the same authorization gate.
        for reply in earlyResults where reply.rootMessageID == delivery.messageID {
            receive(reply)
        }
    }

    private func control(_ action: VoiceWork.Control, job: VoiceWork, token: UUID) async throws {
        let status: VoiceTaskStatus
        do {
            status = try await session.taskStatus(
                job.delivery, cancelPending: action != .progress, cancelProject: action == .cancelProject
            )
        } catch AgentGroupChatError.storage where action == .progress {
            guard generation == token, !closed else { return }
            job.statusUnavailable = true
            say("暂时查不到最新状态，请稍后再问我。")
            return
        }
        let resume = job.statusUnavailable
        job.statusUnavailable = false
        job.status = status
        if action != .progress { job.stop() }
        else if resume && job.active && !closed { observe(job) }
        guard generation == token else { return }
        job.notified = true
        if action != .progress {
            switch status {
            case .cancelled: say("已经取消了。")
            case .completed: say("请求已经处理过了，我会停止播报，已经执行的操作没法撤回。")
            case .failed: say("这个请求之前已经失败了。")
            case .needsReview: say("这个请求还需要检查，我会停止播报。")
            case .pending, .running: say("已经开始处理了，我会停止播报，但不能保证撤销。")
            }
        } else {
            let waiting = background.first { $0.work === job && !$0.notice }
            background.removeAll { $0.work === job }
            if let waiting, status != .failed && status != .needsReview {
                enqueue(waiting.text, caption: waiting.caption)
            } else {
                say(job.update)
            }
        }
    }

    private func taskReference(
        _ line: String, previous: VoiceWork?, continuation: Bool
    ) -> (task: String?, live: String?) {
        // Only an earlier task can contribute to the durable reference. Never
        // chain excerpts from ordinary conversation into a later task.
        let deictic = ["刚才", "那边", "那里", "那个", "这个", "上面", "当地", "它", "换成", "改成", "上一个", "第二个"]
            .contains(where: line.contains) || line.hasSuffix("呢")
        if continuation || (deictic && previous?.turn == turn - 1), let previous {
            return (previous.followUpContext, nil)
        }
        guard deictic else { return (nil, nil) }
        let live = memory.turns.dropLast().suffix(2).compactMap { turn -> String? in
            guard !VoicePolicy.sensitive(turn.content) else { return nil }
            return turn.role.rawValue + " " + String(turn.content.prefix(150))
        }.joined(separator: "\n")
        return (nil, live)
    }

    private func compressIfNeeded() {
        guard !closed, compression == nil, let batch = memory.batch else { return }
        compression = Task(priority: .utility) { [weak self, session] in
            defer { self?.compression = nil }
            guard let digest = try? await session.remember(batch.messages, previous: batch.previous),
                  !Task.isCancelled, self?.closed == false else { return }
            self?.memory.apply(digest, for: batch)
        }
    }

    private func receive(_ delta: String, token: UUID) {
        guard generation == token, !closed, let sentence = readout.receive(delta) else { return }
        enqueue(sentence, caption: sentence)
    }

    private func say(_ text: String) {
        enqueue(VoicePolicy.spoken(text), caption: text)
    }

    private func enqueue(_ text: String, caption: String) {
        foreground.append(.init(text: text, caption: caption, reply: generation, work: nil, notice: false))
        pump()
    }

    private func report(_ job: VoiceWork, text: String, caption: String, notice: Bool = false) {
        guard !closed, !job.suppressed else { return }
        background.append(.init(text: text, caption: caption, reply: UUID(), work: job, notice: notice))
        pump()
    }

    private func pump() {
        guard !closed, playing == nil, !userSpeaking else { return }
        let item: Segment
        if !foreground.isEmpty {
            item = foreground.removeFirst()
        } else {
            guard response == nil else { return }
            background.removeAll { $0.work?.suppressed == true || ($0.notice && $0.work?.received == true) }
            guard !background.isEmpty else { return }
            item = background.removeFirst()
        }
        playing = item
        emit(.caption(item.caption))
        emit(.speech(item.text))
    }

    /// Called only by the audio device's dataPlayedBack completion, not when
    /// text arrives or a speech synthesizer finishes producing samples.
    func didPlay(completed: Bool = true) {
        if let live { return live.didPlay(completed: completed) }
        guard let item = playing, !closed else { return }
        playing = nil
        if completed, !item.notice { memory.played(item.text, reply: item.reply) }
        pump()
    }

    func beginInput() { if let live { live.beginInput() } else { userSpeaking = true } }

    func endInput() {
        if let live { return live.endInput() }
        userSpeaking = false
        pump()
    }

    func interrupt(invalidateActions: Bool = true) {
        if let live { return live.interrupt(invalidateActions: invalidateActions) }
        generation = UUID()
        if let response {
            response.cancel()
            self.response = nil
            emit(.thinking(false))
        }
        playing = nil
        foreground.removeAll()
        background.removeAll(where: \.notice)
        readout = VoiceReadout()
    }

    private func observe(_ job: VoiceWork) {
        job.monitor?.cancel()
        job.monitor = Task { [weak self, weak job, session] in
            var first = true
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(first ? 1_200 : 2_500))
                guard !Task.isCancelled, let job, self?.closed == false, job.active else { return }
                let state: VoiceTaskStatus
                do {
                    state = try await job.pollStatus(read: { try await session.taskStatus(job.delivery) })
                } catch is CancellationError {
                    return
                } catch {
                    guard let self, !self.closed, !Task.isCancelled, job.active else { return }
                    job.statusUnavailable = true
                    if !job.received {
                        let message = "暂时查不到最新状态，请稍后再问我。"
                        self.report(job, text: message, caption: message, notice: true)
                    }
                    return
                }
                guard let self, !self.closed, !Task.isCancelled, !job.suppressed else { return }
                switch state {
                case .pending, .running:
                    if first, !job.received, !job.notified, self.turn == job.turn, !self.userSpeaking, self.playing == nil {
                        self.report(job, text: job.notice, caption: job.notice, notice: true)
                    }
                case .failed, .needsReview, .cancelled:
                    self.report(job, text: job.update, caption: job.update)
                    return
                case .completed:
                    if !job.received {
                        // A message posted in the same cycle can still be on
                        // its way from the store to the main actor.
                        try? await Task.sleep(for: .milliseconds(250))
                        if !job.received && !Task.isCancelled && !job.notified {
                            self.report(job, text: job.update, caption: job.update)
                        }
                    }
                    return
                }
                first = false
            }
        }
    }

    private func receive(_ reply: ProjectAgentMessage) {
        if posting > 0, !gate.roots.contains(reply.rootMessageID),
           reply.replyToMessageID.map(gate.roots.contains) != true {
            earlyResults.append(reply)
            return
        }
        guard let direct = gate.replies([reply]).first,
              let job = jobs.first(where: { $0.delivery.messageID == reply.rootMessageID || $0.delivery.messageID == reply.replyToMessageID }),
              !job.suppressed else { return }
        // Direct task event logs are useful on screen, but reading every
        // command, file and progress event aloud interrupts the conversation.
        if let key = reply.causationID, key.hasPrefix("agent-direct-graph-"),
           key.contains("-progress-") || key.contains("-running-v") { return }
        job.received = true
        job.rendering?.cancel()
        background.removeAll { $0.work === job }
        let raw = reply.content.trimmingCharacters(in: .whitespacesAndNewlines)
        guard direct != raw || raw.count > 74,
              reply.causationID?.hasPrefix("agent-direct-graph-") != true,
              !VoicePolicy.sensitive(job.question), let source = VoicePolicy.resultForSpeech(raw),
              !VoicePolicy.requiresVerbatimResult(raw) else {
            job.lastResult = direct
            report(job, text: direct, caption: reply.content)
            return
        }
        job.rendering = Task { [weak self, weak job, session] in
            guard let job else { return }
            let result = try? await session.describeResult(source, question: String(job.question.prefix(200)))
            guard !Task.isCancelled, !job.suppressed else { return }
            let spoken: String
            if let result, VoicePolicy.validParaphrase(result, source: source) {
                spoken = result
            } else {
                spoken = direct
            }
            job.lastResult = spoken
            self?.report(job, text: spoken, caption: reply.content)
        }
    }

    var hasTurns: Bool { !(live?.memory.turns ?? memory.turns).isEmpty }
    var hasSavedSummary: Bool { get async { await session.hasSavedSummary } }

    func finish() async throws {
        if let live {
            closed = true
            defer { listener?.cancel(); listener = nil }
            return try await live.finish()
        }
        if !closed {
            closed = true
            interrupt()
            compression?.cancel()
            jobs.forEach { $0.stop() }
            background.removeAll()
            await session.close()
            await listener?.value
            listener = nil
        }
        guard hasTurns else { return }
        _ = try await session.summarize(memory.turns, title: String(localized: "语音通话摘要"))
        memory = VoiceCallMemory()
        jobs.removeAll()
    }
}
