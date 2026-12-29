import Foundation

extension AgentMessage {
    package func withoutTemporaryCompaction() throws -> Self? {
        guard let bytes = responseOutputJSON, bytes.range(of: Data("compact".utf8)) != nil else { return nil }
        guard let items = try JSONSerialization.jsonObject(with: bytes) as? [[String: Any]] else {
            throw AgentRuntimeError.invalidResponse
        }
        let safe = items.filter { item in
            let type = item["type"] as? String
            return type != "chatos_compacted_input" && type != "compaction"
        }
        guard safe.count != items.count else { return nil }
        var copy = self
        copy.responseOutputJSON = try safe.isEmpty ? nil : JSONSerialization.data(withJSONObject: safe, options: [.sortedKeys])
        return copy
    }
}

/// A delivery owns exactly one model loop. Stop only model I/O and retry sleeps.
/// Tool callbacks retain their own receipt channel, including after a new user message.
package final class AgentReplyControl: @unchecked Sendable {
    @TaskLocal package static var current: AgentReplyControl?
    private let lock = NSLock()
    private var stopped = false
    private var callbacks: [UUID: @Sendable () -> Void] = [:]
    private var attempt = UUID()
    private var text = ""
    private var calls: [Int: (name: String, arguments: String)] = [:]
    private var transferred: AgentReplyDraft?
    package let proxyInWorker: Bool

    package init(proxyInWorker: Bool = false) { self.proxyInWorker = proxyInWorker }
    package var isInterrupted: Bool { lock.withLock { stopped } }

    package func interrupt() {
        let work = lock.withLock {
            stopped = true
            defer { callbacks.removeAll() }
            return Array(callbacks.values)
        }
        for action in work { action() }
    }

    package func onInterrupt(_ action: @escaping @Sendable () -> Void) -> UUID {
        let id = UUID()
        let immediate = lock.withLock {
            if stopped { return true }
            callbacks[id] = action
            return false
        }
        if immediate { action() }
        return id
    }

    package func remove(_ token: UUID) {
        _ = lock.withLock { callbacks.removeValue(forKey: token) }
    }

    package func beginAttempt() throws -> UUID {
        try lock.withLock {
            guard !stopped else { throw CancellationError() }
            attempt = UUID()
            text = ""
            calls.removeAll()
            return attempt
        }
    }

    @discardableResult
    package func receive(_ event: AgentModelStreamEvent, attempt id: UUID) -> Bool {
        lock.withLock {
            guard !stopped, attempt == id else { return false }
            switch event {
            case .textDelta(let delta):
                Self.append(delta, to: &text)
            case let .toolCallDelta(index, _, name, delta):
                guard (0..<32).contains(index) else { return false }
                var call = calls.removeValue(forKey: index) ?? ("", "")
                if let name, !name.isEmpty { call.name = String(name.prefix(128)) }
                // Never retain arbitrary tool arguments (credentials, commands, etc.).
                if AgentReplyDraft.contentFields[call.name] != nil {
                    Self.append(delta, to: &call.arguments)
                }
                calls[index] = call
            default: break
            }
            return true
        }
    }

    private static func append(_ delta: String, to value: inout String) {
        let room = 8192 - value.utf8.count
        if room > 0 { value += String(decoding: delta.utf8.prefix(room), as: UTF8.self) }
    }

    package func closeAttempt() {
        lock.withLock {
            guard !stopped else { return }
            attempt = UUID()
            text = ""
            calls.removeAll()
        }
    }

    package func accept(_ draft: AgentReplyDraft) {
        lock.withLock { transferred = draft }
    }

    package var draft: AgentReplyDraft {
        lock.withLock {
            if let transferred { return transferred }
            var pieces = [String(text.prefix(1600))]
            for i in calls.keys.sorted() {
                let call = calls[i]!
                guard let field = AgentReplyDraft.contentFields[call.name],
                      let part = AgentReplyDraft.fragment(call.arguments, field: field) else { continue }
                pieces.append(String(part.prefix(1600)))
            }
            return AgentReplyDraft(text: String(pieces.filter { !$0.isEmpty }.joined(separator: "\n").prefix(2000)),
                                   generatedCalls: calls.count)
        }
    }
}

/// Data only. Neither partial JSON nor executable tool IDs cross the delivery boundary.
package struct AgentReplyDraft: Codable, Equatable, Sendable {
    package let text: String
    package let generatedCalls: Int
    static let contentFields = ["chat_send_message": "content", "chat_document_create": "markdown"]

    // Walk complete top-level string keys and string values. Never repair or execute a call.
    // Only expose a valid JSON string prefix of a declared text field.
    static func fragment(_ input: String, field: String) -> String? {
        var rest = input.utf8[...]
        func skip() {
            while let c = rest.first, [9, 10, 13, 32].contains(c) { rest = rest.dropFirst() }
        }
        func consume(_ c: UInt8) -> Bool {
            skip()
            guard rest.first == c else { return false }
            rest = rest.dropFirst()
            return true
        }
        func string(partial: Bool) -> String? {
            guard consume(34) else { return nil }
            var bytes: [UInt8] = [34]
            var escaped = false
            while let c = rest.popFirst() {
                if c == 34 && !escaped {
                    bytes.append(c)
                    return try? JSONDecoder().decode(String.self, from: Data(bytes))
                }
                bytes.append(c)
                escaped = !escaped && c == 92
            }
            guard partial else { return nil }
            // A delta may end inside a Unicode escape, including a surrogate pair.
            for _ in 0..<13 where bytes.count > 1 {
                if let value = try? JSONDecoder().decode(String.self, from: Data(bytes + [34])) { return value }
                bytes.removeLast()
            }
            return nil
        }
        guard consume(123) else { return nil }
        repeat {
            guard let key = string(partial: false), consume(58) else { return nil }
            if key == field { return string(partial: true) }
            guard string(partial: false) != nil else { return nil }
        } while consume(44)
        return nil
    }
}
