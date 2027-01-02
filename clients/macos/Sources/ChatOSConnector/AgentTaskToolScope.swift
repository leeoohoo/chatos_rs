import ChatOSCore
import Foundation

/// Derived from the original message or current Todo delivery, never from model arguments.
/// An empty restriction list means that the existing agent/member policy has no extra filter.
struct AgentTaskToolScope: Sendable, Equatable {
    static let catalogPrefix = "\nAvailable on demand via capability_search (catalog names only): "
    let defaults: [String]
    let allowlist: [String]
    var composeReadProjects: [ProjectAgentMessageProject] = []
    var loginScope: BrowserLoginScope? = nil
    var remoteTarget: DirectTaskRemoteTarget? = nil
    var terminalScope: AgentTerminalScope?
    var terminalDirectory: String?
    var gitOriginPin: String?
    var computerFiles = false

    func permits(_ id: String) -> Bool {
        (defaults.isEmpty || defaults.contains(id)) && (allowlist.isEmpty || allowlist.contains(id))
    }

    func catalog(_ installed: [NativeInstalledAgentPlugin]) -> [NativeInstalledAgentPlugin] {
        installed.filter {
            permits($0.pluginID) && !$0.releaseID.isEmpty && !$0.artifactSHA256.isEmpty &&
                $0.componentKey != NativeInstalledAgentPlugin.skillsOnlyComponentKey
        }.sorted { $0.id < $1.id }
    }

    static func option(for plugin: NativeInstalledAgentPlugin, run: String) -> String {
        let identity = [run, plugin.pluginID, plugin.pluginKey, plugin.componentKey, plugin.releaseID,
                        plugin.version, plugin.artifactSHA256].joined(separator: "\u{0}")
        return "plugin_" + NativePluginManifestLoader.sha256(identity).prefix(24)
    }
}

extension PostgresAgentGroupChatStore {
    func hasMessageGrant(_ grant: AgentMessageTool, context: LocalAgentChatRunContext) throws -> Bool {
        guard context.messageTools.contains(grant) else { return false }
        do {
            _ = try messageToolScope(context)
            return true
        } catch AgentGroupChatError.permissionDenied, NativeLocalAgentPlatformToolError.capabilityNotSelected {
            return false
        }
    }

    /// Recheck live membership and the original delivery even when a plugin
    /// session was already opened. No sender permissions enter this scope.
    func messageToolScope(_ context: LocalAgentChatRunContext) throws -> AgentTaskToolScope {
        let owner = context.ownerUserID
        guard context.lane == .manager, context.selectedProjects != nil,
              let room = try readRoom(ownerUserID: owner, roomID: context.roomID), room.status == .active,
              room.projectID == context.projectID,
              room.isGroupChat || (room.conversationKind == .humanAgentDirect && room.defaultAgentID == context.agentID),
              let delivery = try readDelivery(ownerUserID: owner, deliveryID: context.deliveryID),
              delivery.lane == .manager, delivery.status == .running, delivery.targetAgentID == context.agentID,
              delivery.roomID == context.roomID, delivery.messageID == context.triggerMessageID,
              let trigger = try readMessage(ownerUserID: owner, messageID: context.triggerMessageID),
              trigger.roomID == context.roomID, trigger.selectedProjects == context.selectedProjects,
              room.isGroupChat || (trigger.senderKind == .human && trigger.senderID == owner),
              try readRun(ownerUserID: owner, deliveryID: delivery.id)?.context == context
        else { throw AgentGroupChatError.permissionDenied }
        if delivery.triggerKind == .directTaskResult, try currentTaskResult(context) == nil {
            throw AgentGroupChatError.permissionDenied
        }
        return try taskToolScope(owner: owner, room: room.id, agent: context.agentID)
    }

    func taskToolScope(owner: String, room: String, agent: String) throws -> AgentTaskToolScope {
        guard let member = try readMember(ownerUserID: owner, roomID: room, agentID: agent),
              member.status == .active,
              let profile = try readAgent(ownerUserID: owner, agentID: agent),
              profile.status == .active else { throw NativeLocalAgentPlatformToolError.capabilityNotSelected }
        let conversation = try readRoom(ownerUserID: owner, roomID: room)
        let direct = conversation?.conversationKind == .humanAgentDirect && conversation?.status == .active
            && conversation?.defaultAgentID == agent
        return .init(defaults: profile.draft.defaultPluginIDs, allowlist: member.draft.pluginAllowlist,
                     loginScope: direct ? .init(owner: owner, room: room, agent: agent) : nil)
    }

    func taskToolScope(run: LocalAgentRunRecord) throws -> AgentTaskToolScope {
        let denied = NativeLocalAgentPlatformToolError.capabilityNotSelected
        guard run.profileKey == "task_execution", case let .object(input) = run.input else { throw denied }
        let owner = run.ownerUserID
        if case let .object(team)? = input["team_executor_context"] {
            guard input["remote_connection_id"] == nil, case let .string(id)? = team["delivery_id"],
                  input["conversation_id"] == .string("agent-team-executor-" + id),
                  let delivery = try delivery(ownerUserID: owner, deliveryID: id),
                  delivery.status == .running, delivery.lane == .executor,
                  let todo = try todoForDelivery(ownerUserID: owner, deliveryID: id),
                  todo.status == .inProgress, todo.agentID == delivery.targetAgentID,
                  todo.teamRoomID == delivery.roomID, team["todo_id"] == .string(todo.id),
                  team["team_id"] == .string(todo.teamRoomID), team["agent_id"] == .string(todo.agentID),
                  let room = try readRoom(ownerUserID: owner, roomID: todo.teamRoomID),
                  room.status == .active, team["project_id"] == .string(room.projectID)
            else { throw denied }
            return try taskToolScope(owner: owner, room: todo.teamRoomID, agent: todo.agentID)
        }
        let prefix = "agent-direct-task-"
        guard run.ownerEntityType == "task", run.ownerEntityID.hasPrefix(prefix),
              let request = try directTaskRequest(ownerUserID: owner,
                graphID: "agent-direct-graph-" + run.ownerEntityID.dropFirst(prefix.count)),
              request.taskID == run.ownerEntityID, request.source.ownerUserID == owner,
              let original = request.input, original.allSatisfy({ input[$0.key] == $0.value }),
              request.matchesRemoteScope(input),
              input["project_id"] == request.project.map({ .string($0.id) }),
              input["agent_direct_room_id"] == .string(request.source.roomID),
              input["agent_id"] == .string(request.source.agentID),
              let profile = try activeDirectTaskProfile(request) else { throw denied }
        var scope = try taskToolScope(owner: owner, room: request.source.roomID, agent: request.source.agentID)
        scope.composeReadProjects = request.composeReadProjects ?? []
        scope.remoteTarget = request.remoteTarget
        if request.source.messageTools.contains(.terminal) {
            scope.terminalDirectory = request.terminalDirectory
            if case let .string(pin)? = original["project_git_origin_sha256"] { scope.gitOriginPin = pin }
            scope.terminalScope = .init(owner: owner, room: request.source.roomID,
                                        agent: request.source.agentID, project: request.project?.id)
            scope.computerFiles = request.computerFileReadWrite == true &&
                profile.draft.permissionIDs.contains(LocalAgentPermission.computerFileReadWrite)
        }
        return scope
    }
}

extension NativeLocalConnectorService {
    func taskCatalogSummary(owner: String, scope: AgentTaskToolScope) async -> String {
        guard let installed = try? await installedAgentPlugins(ownerUserID: owner) else { return "" }
        let catalog = scope.catalog(installed)
        guard !catalog.isEmpty else { return "" }
        let names = catalog.prefix(64).map { String($0.displayName.prefix(80)) }
        var summary = AgentTaskToolScope.catalogPrefix + names.joined(separator: ", ")
        if catalog.contains(where: \.isChatOSBrowser) {
            summary += "\nBrowser CDP offers isolated navigation, form interaction, clicks and snapshots without installing project dependencies. Search by action. Never send a password in arguments."
            if scope.loginScope != nil {
                summary += " For private sign-in use browser_sign_in in a clean isolated session when configured."
            }
        }
        return summary
    }
}
