import ChatOSCore
import Foundation

public actor NativeLocalAgentWorkspaceService: WorkspaceRelationsRemoteServicing {
    public static let mainContact = WorkspaceContact(
        id: WorkspaceSystemContact.mainID,
        agentID: WorkspaceSystemContact.mainID,
        name: "叽咕狸",
        status: "active"
    )
    public static let pluginInstallerContact = WorkspaceContact(
        id: WorkspaceSystemContact.pluginInstallerID,
        agentID: WorkspaceSystemContact.pluginInstallerID,
        name: "插件安装助手",
        status: "active"
    )

    private let client: NativeLocalAgentConversationClient
    private var ownerUserID: String?

    public init(host: any LocalAgentHostClientServicing) {
        client = NativeLocalAgentConversationClient(host: host)
    }

    public func configure(ownerUserID: String) {
        self.ownerUserID = ownerUserID
    }

    public func reset() {
        ownerUserID = nil
    }

    public func fetchWorkspaceRelations() async throws -> WorkspaceRelationsSnapshot {
        let ownerUserID = try requireOwner()
        var conversations = try await listAll(ownerUserID: ownerUserID)
        for contact in [Self.mainContact, Self.pluginInstallerContact] where !conversations.contains(where: {
            $0.resource == .init(kind: .contact, resourceID: contact.id)
        }) {
            do {
                let created = try await client.create(
                    ownerUserID: ownerUserID,
                    conversationID: "conversation_\(UUID().uuidString.lowercased())",
                    title: contact.name,
                    resource: .init(kind: .contact, resourceID: contact.id)
                )
                conversations.append(created.conversation)
            } catch {
                let refreshed = try await listAll(ownerUserID: ownerUserID)
                guard refreshed.contains(where: {
                    $0.resource == .init(kind: .contact, resourceID: contact.id)
                }) else { throw error }
                conversations = refreshed
            }
        }
        return WorkspaceRelationsSnapshot(
            contacts: [Self.mainContact, Self.pluginInstallerContact],
            conversations: conversations.compactMap(Self.mapConversation)
        )
    }

    func listAll(ownerUserID: String) async throws -> [LocalAgentConversationRecord] {
        var records: [LocalAgentConversationRecord] = []
        var beforeUpdatedAtUnixMs: Int64?
        var beforeConversationID: String?
        repeat {
            let page = try await client.list(
                ownerUserID: ownerUserID,
                beforeUpdatedAtUnixMs: beforeUpdatedAtUnixMs,
                beforeConversationID: beforeConversationID,
                limit: 200
            )
            records.append(contentsOf: page.conversations)
            beforeUpdatedAtUnixMs = page.nextBeforeUpdatedAtUnixMs
            beforeConversationID = page.nextBeforeConversationID
        } while beforeUpdatedAtUnixMs != nil && beforeConversationID != nil
        return records
    }

    private static func mapConversation(
        _ record: LocalAgentConversationRecord
    ) -> WorkspaceConversation? {
        guard let resource = record.resource else { return nil }
        // Agent private rooms already have their own timeline in the Agent tab.
        if resource.isDirectRoom { return nil }
        return WorkspaceConversation(
            id: record.conversationID,
            title: record.title,
            projectID: resource.kind == .project ? resource.resourceID : nil,
            contactID: resource.kind == .contact ? resource.resourceID : mainContact.id,
            contactAgentID: resource.kind == .contact ? resource.resourceID : mainContact.agentID,
            messageCount: 0,
            updatedAt: Date(timeIntervalSince1970: Double(record.updatedAtUnixMs) / 1_000),
            isArchived: false
        )
    }

    private func requireOwner() throws -> String {
        guard let ownerUserID else { throw NativeLocalAgentWorkspaceError.notConfigured }
        return ownerUserID
    }
}

public actor NativeLocalAgentProjectConversationService: ProjectConversationPort {
    private let client: NativeLocalAgentConversationClient
    private let workspace: NativeLocalAgentWorkspaceService
    private var ownerUserID: String?

    public init(
        host: any LocalAgentHostClientServicing,
        workspace: NativeLocalAgentWorkspaceService
    ) {
        client = NativeLocalAgentConversationClient(host: host)
        self.workspace = workspace
    }

    public func configure(ownerUserID: String) {
        self.ownerUserID = ownerUserID
    }

    public func reset() {
        ownerUserID = nil
    }

    public func ensureConversation(
        project: WorkspaceProject,
        contact: WorkspaceContact
    ) async throws -> String {
        guard let ownerUserID else { throw NativeLocalAgentWorkspaceError.notConfigured }
        guard project.projectContext?.projectId == project.id else {
            throw ProjectRegistryError.invalidField("projectContext")
        }
        guard contact.agentID == WorkspaceSystemContact.mainID else {
            throw ProjectRegistryError.invalidField("contact.agentID")
        }
        return try await ensureBoundProject(ownerUserID: ownerUserID, projectID: project.id, name: project.name)
    }

    func ensureBoundProject(ownerUserID: String, projectID: String, name: String) async throws -> String {
        try await ensureBoundConversation(
            ownerUserID: ownerUserID, binding: .init(kind: .project, resourceID: projectID), name: name
        )
    }

    func existingConversationID(ownerUserID: String, binding: LocalAgentConversationResourceBinding) async throws -> String? {
        guard self.ownerUserID == ownerUserID else { throw NativeLocalAgentWorkspaceError.notConfigured }
        return try await workspace.listAll(ownerUserID: ownerUserID).first { $0.resource == binding }?.conversationID
    }

    func ensureBoundConversation(
        ownerUserID: String, binding: LocalAgentConversationResourceBinding, name: String
    ) async throws -> String {
        if let existing = try await existingConversationID(ownerUserID: ownerUserID, binding: binding) {
            return existing
        }
        // Two first dispatches can both finish listing before either creates the
        // room's workspace. Unlike projects, contact bindings are not unique in the Host.
        let id = binding.isDirectRoom
            ? NativePluginManifestLoader.sha256(ownerUserID + "\n" + binding.resourceID)
            : UUID().uuidString.lowercased()
        do {
            return try await client.create(
                ownerUserID: ownerUserID,
                conversationID: "conversation_\(id)",
                title: name,
                resource: binding
            ).conversation.conversationID
        } catch {
            if let existing = try await workspace.listAll(ownerUserID: ownerUserID).first(where: {
                $0.resource == binding
            }) {
                return existing.conversationID
            }
            throw error
        }
    }
}

enum NativeLocalAgentWorkspaceError: LocalizedError {
    case notConfigured

    var errorDescription: String? {
        "Local Agent workspace is not configured for an authenticated account."
    }
}
