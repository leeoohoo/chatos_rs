import ChatOSAgentRuntime
import ChatOSConnector
import ChatOSCore
import Foundation

/// Call-local identifiers are never used as Host task identities.
@MainActor
final class VoiceLiveWork {
    enum Lane: String { case read, analysis, write }
    struct Fact: Encodable {
        let ref: String
        var version: Int
        let sourceTurn: Int
        let tool: String
        var purpose: String
        var state: String
        var sequence = 0
        var confirmedAt: Int64 = 0
        var detail = ""
        var reported = false
        var watching = false
        var delivery: String?
        var replaces: String?
        var replacement: String?
        var graphs: [String: Graph] = [:]
    }
    struct Graph: Encodable {
        var version: UInt64 = 0
        var cursor: UInt64 = 0
        var status = ""
        var steps: [String] = []
        var result = ""
        var terminal = false
        var projectSlot: Int?
        var remoteLabel: String?
        var objective: String?
        var replacement: String?
    }

    var fact: Fact
    let lane: Lane
    let operation = UUID()
    let user: String
    var fingerprint: String
    var handoff: String?
    var revision: VoiceRevision?
    var revisionTurn: Int?
    var revisionQuote: String?
    let call: AgentToolCall
    var task: Task<Void, Never>?
    var monitor: Task<Void, Never>?
    var check: Task<Void, Never>?
    var checksLeft = 2
    var lastCheckSequence: Int?
    var delivery: ProjectAgentDelivery?
    var isFormal: Bool { call.name == "agent_project_start_task" || call.name == "agent_project_retry_task" }
    var active: Bool {
        guard fact.state != "cancelled" else { return false }
        return ["queued", "submitting", "running", "manager_running", "pending", "stopping", "unknown"].contains(fact.state)
            || fact.graphs.values.contains { !$0.terminal }
    }

    init(ref: String, turn: Int, user: String, call: AgentToolCall, lane: Lane, purpose: String, fingerprint: String) {
        self.call = call
        self.lane = lane
        self.user = user
        self.fingerprint = fingerprint
        fact = Fact(ref: ref, version: 1, sourceTurn: turn, tool: call.name, purpose: purpose, state: "queued")
    }

    func selectedGraphs(_ targets: [String]?) -> [String]? {
        if let targets {
            guard !targets.isEmpty, Set(targets).count == targets.count,
                  targets.allSatisfy({ key in
                      guard let graph = fact.graphs[key] else { return false }
                      return !graph.terminal && graph.version > 0
                  }) else { return nil }
            return targets
        }
        guard fact.graphs.count <= 1, fact.graphs.values.allSatisfy({ !$0.terminal && $0.version > 0 }) else { return nil }
        return Array(fact.graphs.keys)
    }

    func message(compact: Bool = false, isolated: Bool = false) throws -> AgentMessage {
        var copy = fact
        if isolated && isFormal {
            // The private manager may have replied with personal material.
            // Only the scope and state are needed to identify this delegation.
            copy.detail = ""
            for id in copy.graphs.keys {
                copy.graphs[id]?.steps = []
                copy.graphs[id]?.result = ""
            }
        }
        if compact {
            copy.detail = String(copy.detail.prefix(600))
            copy.purpose = String(copy.purpose.prefix(280))
        }
        return try VoiceSnapshot.facts(["work": copy])
    }

    func reconcile(_ attempt: VoiceTaskProgress.Attempt) -> Bool {
        var graph = fact.graphs[attempt.graph] ?? Graph()
        guard graph.replacement == nil, attempt.version >= graph.version else { return false }
        if attempt.version == graph.version, graph.terminal || graph.status == attempt.state || (!attempt.finished && graph.status == "progress") {
            guard graph.projectSlot != attempt.projectSlot || graph.remoteLabel != attempt.remoteLabel ||
                graph.objective != attempt.objective else { return false }
            graph.projectSlot = attempt.projectSlot
            graph.remoteLabel = attempt.remoteLabel
            graph.objective = attempt.objective
            fact.graphs[attempt.graph] = graph
            return true
        }
        if attempt.version > graph.version {
            fact.version += 1
            if graph.terminal { graph = Graph() }
        }
        graph.projectSlot = attempt.projectSlot
        graph.remoteLabel = attempt.remoteLabel
        graph.objective = attempt.objective
        graph.version = attempt.version
        graph.status = attempt.state
        graph.terminal = attempt.finished
        if let result = attempt.result, !VoicePrivacy.sensitive(result) { graph.result = String(result.prefix(1500)) }
        fact.graphs[attempt.graph] = graph
        return true
    }

    /// Graph versions and event cursors are different sequences. A late
    /// progress batch cannot resurrect a terminal attempt.
    func apply(_ notice: DirectTaskNotice, key: String) -> Bool {
        guard let index = key.split(separator: "-").last, let value = UInt64(index.drop(while: { $0 == "v" })) else { return false }
        var graph = fact.graphs[notice.graphID] ?? Graph()
        guard graph.replacement == nil else { return false }
        let text = VoicePrivacy.sensitive(notice.text) ? "" : notice.text
        if notice.kind == .progress {
            guard !graph.terminal, value > graph.cursor else { return false }
            graph.cursor = value
            graph.steps = Array((graph.steps + [String(text.prefix(400))]).suffix(3))
        } else {
            guard value >= graph.version, value != graph.version || !graph.terminal else { return false }
            if value > graph.version {
                fact.version += 1
                if graph.terminal { graph = Graph() }
            }
            graph.version = value
            graph.terminal = notice.kind.isFinal
            graph.result = String(text.prefix(1500))
        }
        graph.status = notice.kind.rawValue
        fact.graphs[notice.graphID] = graph
        return true
    }
}

/// Only complete, plain sentences can enter the audio pipeline. A truncated
/// delta is never a tool call and is never treated as completed speech.
struct LiveReadout {
    private var raw = ""
    private var consumed = ""
    private var blocked = false

    var draft: String {
        let text = String(raw.dropFirst(consumed.count).prefix(240))
        return safe(text) ? text : ""
    }

    mutating func append(_ delta: String) -> [String] {
        guard !blocked else { return [] }
        raw += delta
        return split(final: false)
    }

    mutating func finish(_ text: String) -> [String] {
        guard text.hasPrefix(consumed) else { return [] }
        raw = text
        return split(final: true)
    }

    private func safe(_ text: String) -> Bool {
        !text.isEmpty && !text.contains(where: { "<>{}[]\u{0060}_/\\|".contains($0) })
            && VoicePolicy.spoken(text, allowExcerpt: false) == text
    }

    private mutating func split(final: Bool) -> [String] {
        var ready = [String]()
        while !blocked && consumed.count < raw.count {
            let remaining = raw.dropFirst(consumed.count)
            let boundary = remaining.indices.first { i in
                if "。？！!?".contains(remaining[i]) { return true }
                let next = remaining.index(after: i)
                return remaining[i] == "." && next < remaining.endIndex && remaining[next].isWhitespace
            }
            guard final || boundary != nil else { break }
            let part = boundary.map { String(remaining[...$0]) } ?? String(remaining)
            let sentence = part.trimmingCharacters(in: .whitespacesAndNewlines)
            consumed += part
            if sentence.isEmpty { continue }
            guard safe(sentence) else { blocked = true; break }
            ready.append(sentence)
        }
        return ready
    }
}
