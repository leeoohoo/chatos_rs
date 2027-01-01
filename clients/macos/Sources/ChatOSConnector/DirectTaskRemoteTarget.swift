import ChatOSCore
import Foundation

/// The manager can quote a label, never supply a connection ID or credentials.
/// Only the user's own messages can establish a target. A task still has to request it explicitly.
struct DirectTaskRemoteTarget: Codable, Equatable, Sendable {
    let id: String
    let version: UInt64

    struct PriorTurn {
        struct Binding: Decodable {
            let target: DirectTaskRemoteTarget
            let projectID: String?
            var label: String? = nil
        }
        let message: String
        let createdAtUnixMs: Int64
        let bindings: [Binding]
        var order: Int64? = nil
    }

    static func namedConnections(in text: String, among connections: [LocalRemoteConnectionRecord]) -> [LocalRemoteConnectionRecord] {
        connections.filter { record in
            [record.name, record.host].contains {
                mentions($0.trimmingCharacters(in: .whitespacesAndNewlines), in: text)
            }
        }
    }

    static func resolve(
        _ label: String, message: String, owner: String, connections: [LocalRemoteConnectionRecord],
        projectID: String? = nil, history: (Int64?) throws -> [PriorTurn] = { _ in [] }
    ) throws -> Self {
        let target = label.trimmingCharacters(in: .whitespacesAndNewlines)
        guard isValidLabel(target) else { throw ResolutionError.notNamed }
        let owned = connections.filter { $0.ownerUserID == owner }
        // Never disclose whether an arbitrary model-supplied label exists.
        func resolveQuotedLabel() throws -> LocalRemoteConnectionRecord {
            let matches = owned.filter { record in
                [record.name, record.host].contains {
                    $0.trimmingCharacters(in: .whitespacesAndNewlines).caseInsensitiveCompare(target) == .orderedSame
                }
            }
            guard let match = matches.first else { throw ResolutionError.unknown }
            guard matches.count == 1 else { throw ResolutionError.ambiguous }
            return match
        }
        if mentions(target, in: message) {
            let match = try resolveQuotedLabel()
            return Self(id: match.connectionID, version: match.version)
        }

        // A newer choice is a boundary, even if the manager still proposes the old label.
        guard namedConnections(in: message, among: owned).isEmpty else { throw ResolutionError.superseded }
        var before: Int64?
        repeat {
            let turns = try history(before)
            for turn in turns {
                let named = namedConnections(in: turn.message, among: owned)
                guard named.count <= 1 else { throw ResolutionError.ambiguous }
                let scoped = turn.bindings.filter { $0.projectID == projectID }
                if let first = scoped.first {
                    guard scoped.allSatisfy({ $0.target == first.target }) else { throw ResolutionError.ambiguous }
                    // New receipts carry the validated label even when the user just
                    // said "continue". Legacy receipts still require the actual quote.
                    let validated = scoped.contains { $0.label?.caseInsensitiveCompare(target) == .orderedSame }
                    guard validated || mentions(target, in: turn.message) else { throw ResolutionError.superseded }
                    let match = try resolveQuotedLabel()
                    guard first.target.id == match.connectionID, first.target.version == match.version else {
                        throw ResolutionError.changed
                    }
                    return first.target
                }
                guard turn.bindings.isEmpty else { throw ResolutionError.notNamed }
                guard mentions(target, in: turn.message) else {
                    if named.isEmpty { continue }
                    throw ResolutionError.superseded
                }
                let match = try resolveQuotedLabel()
                // A missed dispatch has no receipt. A new or edited connection
                // with the same name must not silently inherit that earlier request.
                guard let updated = match.updatedAtUnixMs, updated <= turn.createdAtUnixMs else {
                    throw ResolutionError.changed
                }
                return Self(id: match.connectionID, version: match.version)
            }
            before = turns.last?.order
        } while before != nil
        throw ResolutionError.notNamed
    }

    private static func isValidLabel(_ value: String) -> Bool {
        !value.isEmpty && value.count <= 256 && !value.contains(where: \.isNewline)
    }

    static func mentions(_ target: String, in message: String) -> Bool {
        guard isValidLabel(target), message.range(of: target, options: .caseInsensitive) != nil else { return false }
        // Allow adjacent Chinese text, but not a partial hostname, address or path.
        let token = "[a-zA-Z0-9_/@-]"
        let pattern = "(?<![a-zA-Z0-9_./@-])" + NSRegularExpression.escapedPattern(for: target)
            + "(?!\(token)|\\.\(token))"
        return message.range(of: pattern, options: [.regularExpression, .caseInsensitive]) != nil
    }

    enum ResolutionError: LocalizedError {
        case notNamed, unknown, ambiguous, superseded, changed
        var errorDescription: String? {
            switch self {
            case .notNamed: "请核对用户在当前私聊和项目范围内点名的连接名或地址。接续同一操作时可沿用最近的明确目标。"
            case .superseded: "请按用户最近指定的连接名或地址修正目标，不能跳过新选择沿用旧连接。"
            case .changed: "之前的连接已变更，请先核对用户要使用的目标，不要索要凭据。"
            case .unknown: "当前账号没有匹配的已保存连接。请核对用户原话中的名称或地址，不要索要凭据。"
            case .ambiguous: "有多个已保存连接匹配。请用户明确唯一的连接名或地址，不要猜测或索要凭据。"
            }
        }
    }

    func validate(_ record: LocalRemoteConnectionRecord?, owner: String) throws {
        guard let record, record.ownerUserID == owner, record.connectionID == id, record.version == version else {
            throw NativeLocalAgentPlatformToolError.projectToolRejected("原远程连接已变更或删除，未执行远程操作。")
        }
    }
}

extension LocalAgentDirectTaskRequest {
    func matchesRemoteScope(_ input: [String: LocalAgentJSONValue]) -> Bool {
        input["remote_connection_id"] == remoteTarget.map { .string($0.id) }
    }
}

extension PostgresAgentGroupChatStore {
    func resolveDirectRemoteTarget(
        _ label: String, context: LocalAgentChatRunContext, trigger: ProjectAgentMessage,
        project: ProjectAgentMessageProject?, connections: [LocalRemoteConnectionRecord]
    ) throws -> DirectTaskRemoteTarget {
        try DirectTaskRemoteTarget.resolve(
            label, message: trigger.content, owner: context.ownerUserID, connections: connections, projectID: project?.id
        ) { before in
            try remoteHistory(context, before: before)
        }
    }

    /// Resolve only the last explicit choice for this exact scope. Never send
    /// the account's connection directory or a guessed alias to the model.
    func previousRemoteTarget(context: LocalAgentChatRunContext, trigger: ProjectAgentMessage,
                              project: ProjectAgentMessageProject?, connections: [LocalRemoteConnectionRecord])
        throws -> (String, DirectTaskRemoteTarget) {
        typealias Target = DirectTaskRemoteTarget
        let owned = connections.filter { $0.ownerUserID == context.ownerUserID }
        guard trigger.id == context.triggerMessageID, trigger.causationID?.hasPrefix("voice-task-") != true,
              Target.namedConnections(in: trigger.content, among: owned).isEmpty
        else { throw Target.ResolutionError.superseded }
        var before: Int64?
        repeat {
            let turns = try remoteHistory(context, before: before)
            for turn in turns {
                let matches = Target.namedConnections(in: turn.message, among: owned)
                guard matches.count <= 1 else { throw Target.ResolutionError.ambiguous }
                let bound = turn.bindings.filter { $0.projectID == project?.id }
                let quoted = matches.first.flatMap { record in
                    [record.name, record.host].first { Target.mentions($0, in: turn.message) }
                }
                guard let label = bound.first?.label ?? quoted else {
                    if turn.bindings.isEmpty { continue }
                    throw Target.ResolutionError.notNamed
                }
                // Reuse the exact same scope, version, ambiguity and edit checks
                // as an explicit label. A failed match cannot skip to an older one.
                return (label, try resolveDirectRemoteTarget(label, context: context, trigger: trigger,
                    project: project, connections: owned))
            }
            before = turns.last?.order
        } while before != nil
        throw Target.ResolutionError.notNamed
    }

    private func remoteHistory(_ context: LocalAgentChatRunContext, before: Int64?) throws -> [DirectTaskRemoteTarget.PriorTurn] {
        try Task.checkCancellation()
        _ = try activeDirectProfile(owner: context.ownerUserID, room: context.roomID, agent: context.agentID)
        guard let selected = context.selectedProjects else { return [] }
        // Only look backwards from the actual delivery. Stop at the first change
        // of scope, including switching away and back. Page size bounds each
        // read, not the age of a valid target. Never read voice transcripts.
        let turns: [DirectTaskRemoteTarget.PriorTurn?] = try query("""
            WITH recent AS (
              SELECT m.id, m.insertion_order, m.created_at_unix_ms, m.content, m.project_selection_json
              FROM project_agent_messages m
              JOIN project_agent_messages t ON t.owner_user_id = m.owner_user_id AND t.room_id = m.room_id
              WHERE m.owner_user_id = ?1 AND m.room_id = ?2 AND t.id = ?3
                AND t.voice_call_id IS NULL AND m.voice_call_id IS NULL
                AND m.insertion_order < LEAST(t.insertion_order, ?5::bigint) AND m.sender_kind = 'human' AND m.sender_id = ?1
              ORDER BY m.insertion_order DESC LIMIT 24
            ), targets AS (
              SELECT d.request_json::json #>> '{source,triggerMessageID}' AS message_id,
                     json_agg(json_build_object('target', d.request_json::json->'remoteTarget',
                                               'projectID', d.request_json::json #>> '{project,id}',
                                               'label', d.request_json::json->>'remoteLabel')) AS bindings
              FROM local_agent_direct_task_dispatches d
              WHERE d.owner_user_id = ?1 AND d.request_json::json #>> '{source,roomID}' = ?2
                AND d.request_json::json #>> '{source,agentID}' = ?4
                AND d.request_json::json #>> '{source,triggerMessageID}' IN (SELECT id FROM recent)
                AND d.request_json::json #>> '{remoteTarget,id}' IS NOT NULL
              GROUP BY 1
            )
            SELECT r.project_selection_json, r.content, r.created_at_unix_ms, targets.bindings, r.insertion_order
            FROM recent r LEFT JOIN targets ON targets.message_id = r.id
            ORDER BY r.insertion_order DESC
            """, [.text(context.ownerUserID), .text(context.roomID), .text(context.triggerMessageID),
                  .text(context.agentID), .integer(before ?? .max)]) { row in
            let decoder = JSONDecoder()
            guard let json = Self.optionalString(row, 0),
                  let projects = try? decoder.decode([ProjectAgentMessageProject].self, from: Data(json.utf8)),
                  projects.count == selected.count, Set(projects.map(\.id)) == Set(selected.map(\.id)) else { return nil }
            let bindings = try decoder.decode([DirectTaskRemoteTarget.PriorTurn.Binding].self,
                from: Data((Self.optionalString(row, 3) ?? "[]").utf8))
            return .init(message: Self.string(row, 1), createdAtUnixMs: row.integer(2), bindings: bindings, order: row.integer(4))
        }
        var page = turns.prefix { $0 != nil }.compactMap { $0 }
        if page.count < 24, !page.isEmpty { page[page.count - 1].order = nil }
        return page
    }
}
