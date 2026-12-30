import ChatOSAgentRuntime
import ChatOSConnector
import ChatOSCore
import Foundation

/// One speaker, independent work lanes. All state transitions are synchronous
/// on the main actor. No tool or model I/O holds the floor.
@MainActor
final class VoiceLiveDialogue {
    typealias Event = VoiceConversation.Event
    typealias Work = VoiceLiveWork
    struct Segment {
        var text: String
        var reply: UUID
    }
    let session: LocalAgentVoiceSession
    let emit: (Event) -> Void
    let schedule: () -> Void
    let prepare: (String) -> Void
    var memory = VoiceCallMemory()
    var jobs = [Work]()
    var gate: VoiceReplyGate
    var journal = [AgentMessage]()
    var lastBatch = [AgentMessage]()
    var early = [ProjectAgentMessage]()
    var turn = 0
    var question = ""
    var seen = Set<UUID>()
    var closed = false
    var speaking = false
    var noteDataVisible = false
    var checkDelays: [Duration] = [.seconds(20), .seconds(45)]
    var decisionVersions = [String: Int]()
    var decisionSequences = [String: Int]()
    var lastReceipts: [String] = []
    var authorizationVersions = [String: Int]()
    var pending = Set<String>()
    var wake: Task<Void, Never>?
    var response: Task<Void, Never>?
    var compression: Task<Void, Never>?
    var generation = UUID()
    var remaining = 0
    var active: [UUID: Work.Lane] = [:]
    var speech = [Segment]()
    var playing: Segment?
    var readout = LiveReadout()
    var coverage = [UUID: [(String, Int)]]()
    var heard = Set<UUID>()
    var interrupted = ""
    private var rejoining: UUID?
    private var incompleteReply: UUID?
    private var unheard = ""

    init(session: LocalAgentVoiceSession, gate: VoiceReplyGate, schedule: @escaping () -> Void,
         prepare: @escaping (String) -> Void, emit: @escaping (Event) -> Void) {
        self.session = session
        self.gate = gate
        self.schedule = schedule
        self.emit = emit
        self.prepare = prepare
    }

    func submit(_ text: String, id: UUID) {
        guard !closed, seen.insert(id).inserted else { return }
        interrupt()
        speaking = false
        turn += 1
        question = text
        lastReceipts = []
        remaining = 12
        memory.user(text)
        journal.append(.init(role: .user, content: text))
        pending.insert("user")
        decide()
    }

    func beginInput() { speaking = true }
    func endInput() {
        speaking = false
        pump()
        drain()
        scheduleWake()
    }

    func interrupt(invalidateActions: Bool = true) {
        let draft = (playing?.text ?? "") + speech.map(\.text).joined() + unheard + readout.draft
        unheard = ""
        rejoining = nil
        if !draft.isEmpty {
            interrupted = String(draft.prefix(500))
            if let message = try? VoiceSnapshot.facts(["interrupted": interrupted]) { journal.append(message) }
        }
        generation = UUID()
        wake?.cancel()
        wake = nil
        pending.removeAll()
        response?.cancel()
        response = nil
        emit(.thinking(false))
        speech.removeAll()
        playing = nil
        coverage.removeAll()
        heard.removeAll()
        readout = LiveReadout()
        // Invalidate uncommitted writes, never undo a delivery already
        // accepted by the store. Its receipt still belongs to this call.
        guard invalidateActions else { return }
        for job in jobs where job.lane == .write && job.active {
            if job.delivery == nil {
                if job.fact.state == "queued" { update(job, "cancelled") }
                job.task?.cancel()
            } else if job.fact.state == "stopping" && job.revisionTurn != nil {
                // In particular, stop waiting for an active manager if the
                // correction itself is superseded before a Host cancellation.
                job.task?.cancel()
            }
        }
    }

    func finish() async throws {
        if !closed {
            closed = true
            interrupt()
            compression?.cancel()
            for job in jobs {
                job.monitor?.cancel()
                job.check?.cancel()
                job.task?.cancel()
            }
            await session.close()
            journal.removeAll()
            jobs.removeAll()
            early.removeAll()
            lastBatch.removeAll()
        }
        guard !memory.turns.isEmpty else { return }
        _ = try await session.summarize(memory.turns, title: String(localized: "语音通话摘要"))
        memory = VoiceCallMemory()
    }

    func notify(_ cause: String) {
        guard !closed else { return }
        if cause == "task_result" || cause == "private_reply" || cause == "delivery_status" { remaining = max(remaining, 1) }
        pending.insert(cause)
        scheduleWake()
    }

    private func scheduleWake() {
        guard !closed, !speaking, !pending.isEmpty, wake == nil, response == nil,
              remaining > 0, playing == nil, speech.isEmpty else { return }
        wake = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(100))
            guard !Task.isCancelled, let self else { return }
            self.wake = nil
            self.decide()
        }
    }

    func snapshot(trigger: String) throws -> VoiceSnapshot {
        guard !closed else { throw CancellationError() }
        var compact = lastBatch
        for (index, job) in jobs.enumerated() where job.active || !job.fact.reported || index >= jobs.count - 5 {
            compact.append(try job.message(compact: true))
        }
        if !interrupted.isEmpty { compact.append(try VoiceSnapshot.facts(["interrupted": interrupted])) }
        return VoiceSnapshot(journal: journal, compact: compact, recent: memory.recent, digest: memory.digest,
                             trigger: trigger, draft: ([playing?.text ?? ""] + speech.map(\.text)).joined() + unheard,
                             speaking: speaking)
    }

    private func decide() {
        guard !closed, !speaking, response == nil, !pending.isEmpty, remaining > 0 else { return }
        pending = pending.filter { cause in
            guard cause.hasPrefix("progress_check:") else { return true }
            return jobs.contains { $0.fact.watching && $0.active && "progress_check:" + $0.fact.ref == cause }
        }
        guard !pending.isEmpty else { return }
        remaining -= 1
        let token = UUID()
        generation = token
        rejoining = nil
        let cause = pending.sorted().joined(separator: ",")
        pending.removeAll()
        readout = LiveReadout()
        emit(.thinking(true))
        response = Task { [weak self, session, question] in
            guard let self, self.generation == token else { return }
            defer {
                if self.generation == token {
                    self.response = nil
                    self.emit(.thinking(false))
                    self.markHeard(token)
                    if self.playing == nil && self.speech.isEmpty { self.coverage[token] = nil }
                    self.compress()
                    self.scheduleWake()
                }
            }
            do {
                let tools = await session.liveTools
                let answer = try await session.decide(query: question, snapshot: { [weak self] in
                    guard let self, self.generation == token else { throw CancellationError() }
                    self.decisionVersions = Dictionary(uniqueKeysWithValues: self.jobs.map { ($0.fact.ref, $0.fact.version) })
                    self.decisionSequences = Dictionary(uniqueKeysWithValues: self.jobs.map { ($0.fact.ref, $0.fact.sequence) })
                    let snapshot = try self.snapshot(trigger: cause)
                    self.journal = try snapshot.recordingWake()
                    self.unheard = ""
                    return snapshot
                }) { [weak self] text in
                    await self?.stream(text, token: token)
                }
                // Onset pauses admission too. A backchannel releases the
                // pending decision, a confirmed interruption invalidates it.
                while self.speaking, self.generation == token { try await Task.sleep(for: .milliseconds(25)) }
                guard !self.closed, self.generation == token, !Task.isCancelled else { return }
                if !answer.toolCalls.isEmpty {
                    let isolated = await self.isolateOutgoing(answer.toolCalls, tools: tools, token: token)
                    while self.speaking, self.generation == token { try await Task.sleep(for: .milliseconds(25)) }
                    guard !self.closed, self.generation == token, !Task.isCancelled else { return }
                    self.admit(answer, tools: tools, token: token, isolated: isolated)
                }
                let tail = self.readout.finish(answer.content)
                self.enqueue(tail, token: token)
                self.readout = LiveReadout()
                if self.rejoining != token, answer.content.isEmpty == false, tail.isEmpty, self.playing == nil,
                   !self.heard.contains(token), !VoicePolicy.sensitive(answer.content),
                   !answer.content.contains(AgentMessage.voiceFactsMarker.trimmingCharacters(in: .whitespacesAndNewlines)),
                   !answer.content.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("{") {
                    self.emit(.caption(answer.content))
                }
            } catch {
                guard !self.closed, self.generation == token, !Task.isCancelled else { return }
                self.emit(.error(error.localizedDescription))
            }
        }
    }

    private func stream(_ text: String, token: UUID) {
        guard !closed, token == generation else { return }
        let sentences = readout.append(text)
        enqueue(sentences, token: token)
    }

    private func enqueue(_ texts: [String], token: UUID) {
        guard !texts.isEmpty else { return }
        if token == rejoining {
            unheard = String((unheard + texts.joined()).prefix(1000))
            return
        }
        speech += texts.map { Segment(text: $0, reply: token) }
        pump()
    }

    func pump() {
        guard !closed, !speaking else { return }
        if playing == nil, !speech.isEmpty {
            let item = speech.removeFirst()
            playing = item
            emit(.caption(item.text))
            emit(.speech(item.text))
        }
        if playing != nil, let next = speech.first { prepare(next.text) }
    }

    func didPlay(completed: Bool = true) {
        guard let item = playing, !closed else { return }
        playing = nil
        if completed {
            heard.insert(item.reply)
            memory.played(item.text, reply: item.reply)
            journal.append(.init(role: .assistant, content: item.text))
        } else {
            incompleteReply = item.reply
            interrupted = String(item.text.prefix(500))
            coverage[item.reply] = nil
            if let fact = try? VoiceSnapshot.facts(["interrupted": interrupted]) { journal.append(fact) }
        }
        // Let the audible sentence finish. Keep the rest as context for
        // the same speaker. A still-streaming response can finish pairing
        // its tools but cannot put any more stale sentences on the device.
        if remaining > 0, !pending.isDisjoint(with: ["result", "task_result", "private_reply", "failure", "delivery_status"]),
           !speech.isEmpty || response != nil {
            rejoining = item.reply
            unheard = String(speech.map(\.text).joined().prefix(1000))
            speech.removeAll()
        }
        pump()
        markHeard(item.reply)
        scheduleWake()
    }

    private func markHeard(_ token: UUID) {
        guard response == nil, playing == nil, speech.isEmpty, heard.remove(token) != nil else { return }
        let reported = coverage.removeValue(forKey: token) ?? []
        guard token != incompleteReply, token != rejoining || unheard.isEmpty else { return }
        for (ref, sequence) in reported {
            guard let job = jobs.first(where: { $0.fact.ref == ref }), job.fact.sequence == sequence else { continue }
            job.fact.reported = true
            record(job, progress: false)
        }
    }

    private func compress() {
        guard !closed, compression == nil, let batch = memory.batch else { return }
        compression = Task(priority: .utility) { [weak self, session] in
            defer { self?.compression = nil }
            guard let digest = try? await session.remember(batch.messages, previous: batch.previous),
                  let self, !self.closed, !Task.isCancelled else { return }
            self.memory.apply(digest, for: batch)
            // Rebase from actual played turns, never from generated drafts.
            if let snapshot = try? self.snapshot(trigger: "compact"),
               let earlier = try? VoiceSnapshot.facts(["earlier": digest]) {
                self.journal = [earlier] + snapshot.recent + snapshot.compact
            }
        }
    }
}
