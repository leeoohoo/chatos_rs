import ChatOSAgentRuntime
import ChatOSCore
import Foundation

/// A call owns a reference vault, never a scheduler run or a delivery. Only the
/// listed read methods see this scope. Durable requests enter via submitVoiceTask.
struct VoiceToolAccess: Sendable {
    private typealias Chat = LocalAgentChatToolProvider
    private let chat: Chat
    private let projects: LocalAgentDirectProjectTools?
    private let notes: LocalAgentDirectNotepadTools?
    private let connector: NativeLocalConnectorService?
    private let broker: NativeAgentCapabilityToolProvider?
    private let member: ProjectAgentRoomMember?
    private let profile: LocalAgentProfile
    private let store: PostgresAgentGroupChatStore
    let instructions: String
    let definitions: [AgentToolDefinition]

    init(owner: String, room: String, profile: LocalAgentProfile, projects selection: [ProjectAgentMessageProject],
         store: PostgresAgentGroupChatStore, connector: NativeLocalConnectorService?,
         projectService: NativeLocalProjectsService?, notepad: NativeLocalAgentNotepadService?,
         plugins: [LocalAgentTodoPluginOption]) async throws {
        self.store = store
        self.profile = profile
        self.connector = connector
        let language = ChatOSLanguage.promptLanguage(for: owner)
        let skills = ProductToolSkillSession(promptLanguage: language)
        let key = "voice-scope-" + UUID().uuidString
        let scope = try LocalAgentChatRunContext(
            ownerUserID: owner, projectID: "direct:" + room, roomID: room, agentID: profile.id,
            deliveryID: key, triggerMessageID: key, rootMessageID: key, runID: key, hopCount: 0, selectedProjects: selection
        )
        chat = try Chat(store: store, context: scope, productSkillSession: skills,
                        documentDraftDirectoryURL: FileManager.default.temporaryDirectory.appendingPathComponent(key))
        var tools = [try chat.historyDefinition()]
        tools += Chat.toolDefinitions(language: language).filter { $0.name == Chat.readAttachmentToolName }
        if let projectService, let connector, !selection.isEmpty {
            let reader = LocalAgentDirectProjectTools(context: scope, projectsService: projectService,
                                                      connector: connector, productSkills: skills)
            tools += try await reader.definitions().filter { LocalAgentDirectProjectTools.readToolNames.contains($0.name) }
            projects = reader
        } else { projects = nil }
        var policy = ""
        if let notepad, profile.draft.permissionIDs.contains(LocalAgentPermission.privateNoteRead) {
            let reader = LocalAgentDirectNotepadTools(context: scope, store: store, service: notepad, productSkills: skills)
            let available = try await reader.definitions(grants: profile.draft.permissionIDs).filter { $0.unavailableReason == nil }
            if !available.isEmpty {
                for skill in try await skills.descriptors(providerID: ProductToolProviderID.notepad,
                                                          skillBindingID: ProductToolSkillBindingID.privateNotepad) {
                    policy += "\n" + (try await skills.activate(skillRef: skill.skillRef)).document.instructions
                }
                tools += available
            }
            notes = reader
        } else { notes = nil }
        member = try await store.readMember(ownerUserID: owner, roomID: room, agentID: profile.id)
        if let connector, let member, let plugin = NativeAgentCapabilityToolProvider.directChat(
            service: connector, context: scope, profile: profile, member: member, catalog: plugins
        ) {
            broker = plugin
            for var tool in try await plugin.definitions() {
                if tool.name == "capability_invoke" {
                    tool.description += " Voice permits only read-only, non-billable tools."
                    tool.effect = .readOnly
                }
                tools.append(tool)
            }
        } else { broker = nil }
        instructions = policy
        definitions = try (tools + Self.controls).map { tool in
            guard tool.effect == .write else { return tool }
            var updated = tool
            guard var schema = try JSONSerialization.jsonObject(with: tool.schema) as? [String: Any],
                  var fields = schema["properties"] as? [String: Any] else { throw AgentRuntimeError.invalidResponse }
            fields["authorization"] = ["type": "string", "minLength": 1,
                "description": "Exact quote of the explicit request from the latest user turn."]
            schema["properties"] = fields
            schema["required"] = (schema["required"] as? [String] ?? []) + ["authorization"]
            updated.schema = try JSONSerialization.data(withJSONObject: schema, options: .sortedKeys)
            return updated
        }.sorted { $0.name < $1.name }
    }

    func verify() async throws {
        let scope = chat.context
        let active = try await store.activeDirectProfile(owner: scope.ownerUserID, room: scope.roomID, agent: scope.agentID)
        guard active.draft.permissionIDs == profile.draft.permissionIDs,
              active.draft.defaultPluginIDs == profile.draft.defaultPluginIDs,
              active.draft.modelConfigID == profile.draft.modelConfigID else { throw AgentGroupChatError.permissionDenied }
        if let connector, await connector.state.user?.id != scope.ownerUserID { throw AgentGroupChatError.permissionDenied }
        if broker != nil {
            let current = try await store.readMember(ownerUserID: scope.ownerUserID, roomID: scope.roomID, agentID: scope.agentID)
            guard current?.draft.pluginAllowlist == member?.draft.pluginAllowlist else { throw AgentGroupChatError.permissionDenied }
        }
        try Task.checkCancellation()
    }

    func perform(_ call: AgentToolCall, operation: UUID?) async throws -> AgentToolOutcome {
        try await verify()
        switch call.name {
        case Chat.readMessagesToolName: return try await chat.readMessages(call)
        case Chat.readAttachmentToolName: return try await chat.readAttachment(call)
        case let name where LocalAgentDirectProjectTools.readToolNames.contains(name):
            if let projects { return try await projects.execute(call) }
        case let name where name.hasPrefix("notepad_"):
            if let notes { return try await notes.execute(call, grants: profile.draft.permissionIDs, operation: operation) }
        case let name where name.hasPrefix("capability_"):
            if let broker { return try await broker.executeVoiceRead(call) }
        default: break
        }
        throw AgentGroupChatError.permissionDenied
    }

    private static let controls: [AgentToolDefinition] = [
        .init(name: "voice_analyze", description: "Think asynchronously for this call only. No delivery or tools.",
              schema: Data(#"{"type":"object","properties":{"objective":{"type":"string","minLength":1,"maxLength":1500}},"required":["objective"],"additionalProperties":false}"#.utf8)),
        .init(name: "voice_wait", description: "Stay quiet or identify work refs addressed by accompanying speech. Optional watch replaces the set of active commitments needing a later progress check. Use [] to clear.",
              schema: Data(#"{"type":"object","properties":{"watch":{"type":"array","items":{"type":"string"},"maxItems":16},"covered":{"type":"array","items":{"type":"string"},"maxItems":16}},"additionalProperties":false}"#.utf8)),
        .init(name: "voice_control", description: "Stop or replace a temporary job by exact ref/version. For a delegated objective use revise with the corrected objective and exact authorization. The call verifies cancellation and performs the handoff. Do not start another task. For a delegation with multiple graphs, list the exact active graph IDs to change in task_refs. Leave unrelated work alone.",
              schema: Data(#"{"type":"object","properties":{"task_refs":{"type":"array","items":{"type":"string","minLength":1,"maxLength":128},"minItems":1,"maxItems":16},"ref":{"type":"string"},"version":{"type":"integer","minimum":1},"action":{"type":"string","enum":["stop","revise"]},"objective":{"type":"string","minLength":1,"maxLength":1500},"authorization":{"type":"string","minLength":1}},"required":["ref","version","action"],"additionalProperties":false}"#.utf8)),
        .init(name: LocalAgentDirectProjectTools.startTaskName,
              description: "Delegate one explicit user objective through private chat for durable delivery. Include constraints, verified evidence and remaining work. Omit unrelated conversation.",
              schema: Data(#"{"type":"object","properties":{"objective":{"type":"string","minLength":1,"maxLength":8000},"constraints":{"type":"string","maxLength":1500},"evidence":{"type":"string","maxLength":1500},"project_slot":{"type":"integer","minimum":1,"maximum":32}},"required":["objective"],"additionalProperties":false}"#.utf8), effect: .write),
        .init(name: LocalAgentDirectProjectTools.getTaskName, description: "Inspect a specific execution receipt when more evidence is needed.",
              schema: Data(#"{"type":"object","properties":{"task_ref":{"type":"string","minLength":1,"maxLength":128}},"required":["task_ref"],"additionalProperties":false}"#.utf8)),
        .init(name: LocalAgentDirectProjectTools.retryTaskName, description: "Ask private chat to retry a verified, stopped attempt on explicit user instruction.",
              schema: Data(#"{"type":"object","properties":{"task_ref":{"type":"string","minLength":1,"maxLength":128},"version":{"type":"integer","minimum":1},"instruction":{"type":"string","minLength":1,"maxLength":4000}},"required":["task_ref","version","instruction"],"additionalProperties":false}"#.utf8), effect: .write)
    ]
}
