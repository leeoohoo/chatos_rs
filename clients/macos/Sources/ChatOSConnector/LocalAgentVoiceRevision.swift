import ChatOSCore
import Foundation

/// The first line of a revised voice reference is generated locally. It
/// contains no connection identifiers, credentials or model-supplied labels.
/// A queued delivery can still resolve its scope after the call closes.
package struct VoiceRevision: Sendable {
    static let prefix = "voice-revision-v1 "
    package let cancelled: [String: UInt64]
    package let remaining: Bool
    package let evidence: String

    func reference(_ body: String) throws -> String {
        guard !cancelled.isEmpty else { return body }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return Self.prefix + String(decoding: try encoder.encode(cancelled), as: UTF8.self) + "\n" + body
    }
}

extension LocalAgentVoiceSession {
    /// Resolve all selected attempts and check every version before the
    /// first cancellation. Never replace a partially cancelled group.
    package func withdrawForRevision(_ delivery: ProjectAgentDelivery, expected: [String: UInt64],
                                     projectSlot: Int?, targets: [String]? = nil,
                                     correction: String = "", evidenceBudget: Int = 6_000) async throws -> VoiceRevision {
        try await authorize()
        try await access?.verify()
        guard !closed else { throw CancellationError() }
        if let targets {
            guard !targets.isEmpty, targets.count <= 16, Set(targets).count == targets.count,
                  targets.allSatisfy({ (expected[$0] ?? 0) > 0 }) else { throw AgentGroupChatError.conflict }
        }
        var state = try await store.voiceTaskStatus(delivery, route: route, modelID: profile.draft.modelConfigID,
                                                     cancelPending: expected.isEmpty && targets == nil)
        if state == .cancelled {
            guard expected.isEmpty, let current = try await store.delivery(ownerUserID: route.owner, deliveryID: delivery.id),
                  current.status == .cancelled, current.attempt == 0,
                  try await store.voicePublications(delivery, route: route, activeOnly: false).isEmpty else {
                throw AgentGroupChatError.conflict
            }
            return VoiceRevision(cancelled: [:], remaining: false, evidence: "Unclaimed request withdrawn. No execution started.")
        }
        for _ in 0..<20 where state == .running {
            try await Task.sleep(for: .milliseconds(150))
            guard !closed else { throw CancellationError() }
            state = try await store.voiceTaskStatus(delivery, route: route, modelID: profile.draft.modelConfigID,
                                                     cancelPending: false)
        }
        let all = try await store.voicePublications(delivery, route: route, activeOnly: false)
        guard state == .completed, let directTasks, !all.isEmpty else { throw AgentGroupChatError.conflict }
        let selected = try Self.selectedAttempts(all, targets: targets, expected: expected)
        try await directTasks.verifyVoiceTargets(selected.map(\.request), correction: correction)
        var plan: [(LocalAgentDirectTaskRequest, UInt64, String)] = []
        var remainingBudget = evidenceBudget
        for item in selected {
            let request = item.request
            if let projectSlot {
                guard projectSlot > 0, projectSlot <= route.projects.count, request.project == route.projects[projectSlot - 1]
                else { throw AgentGroupChatError.conflict }
            }
            guard try await directTasks.canResume(request, store: store) else { throw AgentGroupChatError.permissionDenied }
            let graph = try await directTasks.ensureGraph(request, createIfMissing: false)
            let task = graph.tasks[0]
            guard task.version > 0, task.version < UInt64.max, ["pending", "ready", "running"].contains(task.status),
                  item.version == nil || item.version == task.version,
                  expected[request.graphID] == task.version else { throw AgentGroupChatError.conflict }
            let slot = request.project.flatMap { route.projects.firstIndex(of: $0) }.map { String($0 + 1) } ?? "none"
            let label = request.remoteLabel ?? "local"
            let scope = "Cancelled \(request.graphID) v\(task.version + 1), project_slot=\(slot), target=\(label). "
            guard !VoicePrivacy.sensitive(scope) else { throw AgentGroupChatError.permissionDenied }
            remainingBudget -= scope.count + 1
            plan.append((request, task.version, scope))
        }
        var cancelled = [String: UInt64]()
        var evidence = [String]()
        // Reserve space for every target and a tool summary before any
        // cancellation. Long logs from one attempt cannot hide the others.
        guard !plan.isEmpty, remainingBudget >= plan.count * 80 else { throw AgentGroupChatError.conflict }
        let allowance = remainingBudget / plan.count
        for (request, version, scope) in plan {
            try await authorize()
            try await access?.verify()
            guard !closed, try await directTasks.canResume(request, store: store),
                  try await directTasks.cancelVoiceProject(request, expectedVersion: version) == .cancelled
            else { throw AgentGroupChatError.conflict }
            let proof = try await directTasks.voiceHandoffEvidence(request, cancelledVersion: version + 1)
            cancelled[request.graphID] = version + 1
            evidence.append(scope + (proof.count > allowance ? String(proof.prefix(allowance - 1)) + "…" : proof))
        }
        return .init(cancelled: cancelled, remaining: all.contains { !$0.finished && cancelled[$0.request.graphID] == nil },
                     evidence: evidence.joined(separator: "\n"))
    }

    static func selectedAttempts(_ all: [LocalAgentDirectTaskPublication], targets: [String]?,
                                 expected: [String: UInt64]) throws -> [LocalAgentDirectTaskPublication] {
        guard let targets else {
            guard all.count == 1, expected.count <= 1, !all[0].finished else { throw AgentGroupChatError.conflict }
            return all
        }
        guard !targets.isEmpty, targets.count <= 16, Set(targets).count == targets.count else {
            throw AgentGroupChatError.conflict
        }
        return try targets.map { id in
            guard let item = all.first(where: { $0.request.graphID == id }), !item.finished,
                  let version = expected[id], version > 0, item.version == nil || item.version == version
            else { throw AgentGroupChatError.conflict }
            return item
        }
    }
}

extension NativeLocalAgentDirectProjectTasks {
    func verifyVoiceTargets(_ requests: [LocalAgentDirectTaskRequest], correction: String) async throws {
        guard let owner = requests.first?.source.ownerUserID, requests.allSatisfy({ $0.source.ownerUserID == owner })
        else { throw AgentGroupChatError.permissionDenied }
        let pinned = Set(requests.compactMap { $0.remoteTarget?.id })
        let connections = try await remoteClient.list(ownerUserID: owner).filter { $0.ownerUserID == owner }
        // Even if both the old and new names occur, a correction cannot
        // silently move work to another server or change local work to SSH.
        let named = DirectTaskRemoteTarget.namedConnections(in: correction, among: connections)
        guard named.allSatisfy({ pinned.contains($0.connectionID) }) else { throw AgentGroupChatError.conflict }
        for request in requests {
            guard let target = request.remoteTarget else { continue }
            guard let label = request.remoteLabel else { throw AgentGroupChatError.conflict }
            let binding = DirectTaskRemoteTarget.PriorTurn.Binding(target: target, projectID: request.project?.id, label: label)
            let resolved = try DirectTaskRemoteTarget.resolve(label, message: "", owner: owner,
                connections: connections, projectID: request.project?.id) { _ in
                    [.init(message: "", createdAtUnixMs: 0, bindings: [binding])]
                }
            guard resolved == target else { throw AgentGroupChatError.conflict }
        }
    }

    /// Recheck the persisted predecessor on actual manager dispatch, even
    /// after restart. A manager cannot redirect a correction to another
    /// project or silently fall back from the pinned server to local work.
    func voicePredecessor(context: LocalAgentChatRunContext, trigger: ProjectAgentMessage,
                          project: ProjectAgentMessageProject?, label: String?, requestedKinds: Set<String>,
                          store: PostgresAgentGroupChatStore) async throws -> LocalAgentDirectTaskRequest? {
        guard trigger.causationID?.hasPrefix("voice-task-") == true,
              let reference = try await store.voiceReference(context: context, trigger: trigger),
              reference.hasPrefix(VoiceRevision.prefix) else { return nil }
        let line = reference.dropFirst(VoiceRevision.prefix.count).prefix { $0 != "\n" }
        let pins = try JSONDecoder().decode([String: UInt64].self, from: Data(line.utf8))
        guard !pins.isEmpty, pins.count <= 16 else { throw AgentGroupChatError.conflict }
        var originals: [LocalAgentDirectTaskRequest] = []
        var matches: [LocalAgentDirectTaskRequest] = []
        for (id, version) in pins {
            guard let old = try await store.directTaskRequest(ownerUserID: context.ownerUserID, graphID: id),
                  old.graphID == id, old.source.ownerUserID == context.ownerUserID,
                  old.source.roomID == context.roomID, old.source.agentID == context.agentID,
                  old.source.selectedProjects == context.selectedProjects,
                  try await store.sameVoiceCall(owner: context.ownerUserID, room: context.roomID,
                                                previous: old.source.triggerMessageID, current: trigger.id)
            else { throw AgentGroupChatError.permissionDenied }
            guard try await canResume(old, store: store) else { throw AgentGroupChatError.permissionDenied }
            let graph = try await ensureGraph(old, createIfMissing: false)
            let task = graph.tasks[0]
            guard task.status == "cancelled", task.version == version, task.cancelReason == "user_cancelled_voice_task"
            else { throw AgentGroupChatError.conflict }
            originals.append(old)
            guard old.project == project else { continue }
            if let label, old.remoteLabel?.caseInsensitiveCompare(label) != .orderedSame { continue }
            guard case let .object(options)? = old.input?["tool_options"],
                  case let .array(kinds)? = options["enabled_builtin_kinds"],
                  requestedKinds.allSatisfy({ kinds.contains(.string($0)) })
            else { throw AgentGroupChatError.permissionDenied }
            matches.append(old)
        }
        try await verifyVoiceTargets(originals, correction: trigger.content)
        guard let first = matches.first, matches.allSatisfy({ $0.remoteTarget == first.remoteTarget })
        else { throw AgentGroupChatError.conflict }
        // Multiple attempts can share the same target. Keep the narrowest
        // file grant, independent of dictionary iteration order.
        return matches.first(where: { $0.computerFileReadWrite != true }) ?? first
    }
}

extension PostgresAgentGroupChatStore {
    func sameVoiceCall(owner: String, room: String, previous: String, current: String) throws -> Bool {
        try scalarInt64("""
            SELECT COUNT(*) FROM project_agent_messages a JOIN project_agent_messages b
              ON b.owner_user_id = a.owner_user_id AND b.room_id = a.room_id AND b.voice_call_id = a.voice_call_id
            WHERE a.owner_user_id = ? AND a.room_id = ? AND a.id = ? AND b.id = ?
              AND a.insertion_order < b.insertion_order AND a.voice_call_id IS NOT NULL
            """, [.text(owner), .text(room), .text(previous), .text(current)]) == 1
    }
}
