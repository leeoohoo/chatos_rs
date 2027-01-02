import ChatOSCore
import Foundation

/// Frozen presentation and reasoning preferences. Grants always come from live membership.
struct AgentIdentitySnapshot: Codable, Equatable, Sendable {
    let agentID: String
    let revision: Int64
    let name: String
    let role: String
    let thinkingLevel: String?

    init(_ profile: LocalAgentProfile) {
        agentID = profile.id
        revision = profile.updatedAtUnixMs
        name = profile.draft.name
        role = LocalAgentRoleContext.current(profile.draft.rolePrompt)
        thinkingLevel = profile.draft.thinkingLevel
    }

    var promptValues: [String: String] { ["agent_name": name, "role_prompt": role] }

    func taskIdentity(_ context: LocalAgentChatRunContext) -> LocalAgentJSONValue {
        var fields: [String: LocalAgentJSONValue] = [
            "agent_id": .string(agentID), "agent_name": .string(name),
            "role_prompt": .string(role), "revision": .number(Double(revision))
        ]
        if let thinkingLevel { fields["thinking_level"] = .string(thinkingLevel) }
        if let partition = context.groupMemoryPartition { fields["group_memory_id"] = .string(partition) }
        return .object(fields)
    }
}

extension LocalAgentChatRunContext {
    var groupMemoryPartition: String? {
        guard isGroupChat else { return nil }
        let keys = [roomID, agentID] + (selectedProjects ?? []).map(\.id).sorted()
        return "group-" + NativePluginManifestLoader.sha256(keys.map { "\($0.utf8.count):\($0)" }.joined())
    }
}
