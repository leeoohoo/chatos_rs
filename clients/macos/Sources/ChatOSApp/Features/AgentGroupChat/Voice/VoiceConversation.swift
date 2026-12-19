import ChatOSAgentRuntime
import ChatOSConnector
import ChatOSCore
import Foundation

/// Owns a single call. Playback may be interrupted independently of an Agent
/// task that has already entered the durable queue.
@MainActor
final class VoiceConversation {
    enum Event: Equatable {
        case speech(String)
        case caption(String)
        case thinking(Bool)
        case error(String)
    }

    private let session: LocalAgentVoiceSession
    private let schedule: () -> Void
    private let emit: (Event) -> Void
    private var turns: [AgentMessage] = []
    private var gate: VoiceReplyGate
    private var listener: Task<Void, Never>?
    private var response: Task<Void, Never>?
    private var generation = UUID()
    private var readout = VoiceReadout()
    private var closed = false
    private var earlyReply: String?

    init(session: LocalAgentVoiceSession, owner: String, room: String, agent: String,
         schedule: @escaping () -> Void, emit: @escaping (Event) -> Void) {
        self.session = session
        self.schedule = schedule
        self.emit = emit
        gate = VoiceReplyGate(owner: owner, room: room, agent: agent)
        listener = Task { [weak self] in
            for await reply in session.replies {
                guard let self else { return }
                guard let spoken = self.gate.replies([reply]).first else { continue }
                self.turns.append(.init(role: .assistant, content: reply.content))
                if !self.closed {
                    self.emit(.caption(reply.content))
                    self.emit(.speech(spoken))
                }
            }
        }
    }

    func submit(_ text: String, id: UUID) {
        guard !closed else { return }
        interrupt()
        turns.append(.init(role: .user, content: text))
        let token = generation
        let history = turns
        emit(.thinking(true))
        response = Task { [weak self, session] in
            guard let self else { return }
            defer {
                if self.generation == token {
                    self.response = nil
                    self.emit(.thinking(false))
                }
            }
            do {
                if !VoicePolicy.requiresAgent(text),
                   let answer = try await session.answer(history, onText: { [weak self] delta in
                       await self?.receive(delta, token: token)
                   }) {
                    guard !self.closed, self.generation == token else { return }
                    self.earlyReply = nil
                    self.turns.append(.init(role: .assistant, content: answer))
                    self.emit(.caption(answer))
                    if let tail = self.readout.finish(answer) { self.emit(.speech(tail)) }
                    return
                }
                try Task.checkCancellation()
                guard !self.closed, self.generation == token else { return }
                let post = try await session.submitTask(text, utterance: id)
                self.gate.admit(post.message.id)
                if !post.deliveries.isEmpty { self.schedule() }
                guard !self.closed, self.generation == token else { return }
                self.emit(.speech(String(localized: "收到，我来看看。")))
            } catch {
                guard !self.closed, self.generation == token, !Task.isCancelled else { return }
                self.emit(.error(error.localizedDescription))
            }
        }
    }

    private func receive(_ delta: String, token: UUID) {
        guard generation == token, !closed, let sentence = readout.receive(delta) else { return }
        earlyReply = sentence
        emit(.caption(sentence))
        emit(.speech(sentence))
    }

    func interrupt() {
        generation = UUID()
        if let response {
            response.cancel()
            self.response = nil
            emit(.thinking(false))
        }
        if let earlyReply { turns.append(.init(role: .assistant, content: earlyReply)) }
        earlyReply = nil
        readout = VoiceReadout()
    }

    var hasTurns: Bool { !turns.isEmpty }

    func finish() async throws {
        if !closed {
            closed = true
            interrupt()
            await session.close()
            await listener?.value
            listener = nil
        }
        guard hasTurns else { return }
        _ = try await session.summarize(turns, title: String(localized: "语音通话摘要"))
        turns.removeAll()
    }
}
