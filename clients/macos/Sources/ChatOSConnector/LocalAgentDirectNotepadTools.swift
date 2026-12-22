import ChatOSAgentRuntime
import ChatOSCore
import Foundation

extension PostgresAgentGroupChatStore {
    /// Recheck the stored run, trigger and membership together on the store actor.
    func privateNoteGrants(_ context: LocalAgentChatRunContext) throws -> [String]? {
        let owner = context.ownerUserID
        guard context.lane == .manager, context.selectedProjects != nil,
              let delivery = try delivery(ownerUserID: owner, deliveryID: context.deliveryID),
              delivery.status == .running, delivery.roomID == context.roomID,
              delivery.targetAgentID == context.agentID, delivery.messageID == context.triggerMessageID,
              let trigger = try message(ownerUserID: owner, roomID: context.roomID, messageID: delivery.messageID),
              trigger.senderKind == .human, trigger.selectedProjects == context.selectedProjects,
              let run = try run(ownerUserID: owner, deliveryID: context.deliveryID),
              run.context == context, run.checkpoint.toolVisibility != nil else { return nil }
        return try activeDirectProfile(owner: owner, room: context.roomID, agent: context.agentID).draft.defaultSkillIDs
    }
}

public struct LocalAgentDirectNotepadTools: AgentToolProvider {
    private typealias Codec = LocalAgentChatToolProvider
    private static let provider = ProductToolProviderID.notepad
    private static let binding = ProductToolSkillBindingID.privateNotepad
    private let context: LocalAgentChatRunContext
    private let store: PostgresAgentGroupChatStore
    private let service: NativeLocalAgentNotepadService
    private let productSkills: ProductToolSkillSession

    public init(context: LocalAgentChatRunContext, store: PostgresAgentGroupChatStore,
                service: NativeLocalAgentNotepadService, productSkills: ProductToolSkillSession) {
        self.context = context
        self.store = store
        self.service = service
        self.productSkills = productSkills
    }

    private enum Operation: String, CaseIterable {
        case folders = "notepad_list_folders", list = "notepad_list_notes", read = "notepad_read_note"
        case create = "notepad_create_note", update = "notepad_update_note"

        var writes: Bool { self == .create || self == .update }

        var description: String {
            switch self {
            case .folders: "List private Notepad folders."
            case .list: "Search private notes by query or list recent notes. Returns metadata only."
            case .read: "Read one private note by id, including its version."
            case .create: "Create a private note only when explicitly requested."
            case .update: "Edit an exact note only when requested. Read it first. Provide its current version and the full revised content."
            }
        }

        func schema() throws -> Data {
            var properties: [String: Any] = [:]
            var required: [String] = []
            let text = ["type": "string", "minLength": 1] as [String: Any]
            switch self {
            case .folders: break
            case .list:
                properties = ["query": text, "limit": ["type": "integer", "minimum": 1, "maximum": 500]]
            case .read:
                properties = ["id": text]
                required = ["id"]
            case .create:
                properties = ["title": text, "content": text, "folder": text]
                required = ["title", "content"]
            case .update:
                properties = ["id": text, "version": ["type": "integer", "minimum": 1], "content": text]
                required = ["id", "version", "content"]
            }
            return try JSONSerialization.data(withJSONObject: [
                "type": "object", "properties": properties, "required": required, "additionalProperties": false,
            ], options: .sortedKeys)
        }

        func allowed(_ grants: [String]) -> Bool {
            grants.contains(LocalAgentPermission.privateNoteRead)
                && (!writes || grants.contains(LocalAgentPermission.privateNoteWrite))
        }
    }

    public func definitions() async throws -> [AgentToolDefinition] {
        guard let grants = try await store.privateNoteGrants(context) else { return [] }
        try await productSkills.register(providerID: Self.provider, skillBindingID: Self.binding)
        let connected = await service.agentClient(owner: context.ownerUserID) != nil
        return try Operation.allCases.map { op in
            var tool = AgentToolDefinition(name: op.rawValue, description: op.description,
                schema: try op.schema(), effect: op.writes ? .write : .readOnly,
                providerID: Self.provider, skillBindingID: Self.binding)
            tool.discoveryKeywords = ["记事本", "日记", "笔记", "便签", "diary", "journal", "notes", "notepad"]
            if !op.allowed(grants) {
                tool.unavailableReason = "permission_required"
                tool.unavailableAction = op.writes
                    ? "Edit Agent → 允许私聊读取记事本 + 允许私聊新建和修改笔记 (read and edit)"
                    : "Edit Agent → 允许私聊读取记事本 (read)"
            } else if !connected {
                tool.unavailableReason = "temporarily_unavailable"
                tool.unavailableAction = "Reconnect local Notepad for this account."
            }
            return tool
        }
    }

    public func execute(_ call: AgentToolCall) async throws -> AgentToolOutcome {
        let owner = context.ownerUserID
        guard let op = Operation(rawValue: call.name),
              let grants = try await store.privateNoteGrants(context), op.allowed(grants) else {
            return .failure("permission_required: Check the active private chat and this Agent’s Notepad permissions.")
        }
        guard try await productSkills.missingSkills(providerID: Self.provider, skillBindingID: Self.binding).isEmpty
        else { return .failure("activation_required: Activate the Notepad skill first.") }
        guard let client = await service.agentClient(owner: owner) else {
            return .failure("temporarily_unavailable: Notepad is disconnected for this account.")
        }
        do {
            return try await perform(op, call: call, owner: owner, client: client)
        } catch let NativeLocalAgentHostError.hostError(code, _, _) where code == "conflict" {
            return .failure("conflict: The note changed. Read the current version before reconciling changes.")
        } catch let NativeLocalAgentHostError.hostError(code, _, _) where ["invalid_request", "not_found"].contains(code) {
            return .failure("\(code): Check the note reference or arguments in the current account.")
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            // Leave writes with an unknown outcome to the runtime's interrupted-write handling.
            if op.writes { throw error }
            return .failure("temporarily_unavailable: Unable to read this account’s local Notepad.")
        }
    }

    private func perform(_ op: Operation, call: AgentToolCall, owner: String,
                         client: NativeLocalAgentNotepadClient) async throws -> AgentToolOutcome {
        let args = try Codec.arguments(call)
        func string(_ key: String) throws -> String { try Codec.requiredString(args, key: key) }
        func metadata(_ note: LocalNotepadNoteRecord) throws -> [String: Any] {
            guard note.ownerUserID == owner else { throw AgentGroupChatError.permissionDenied }
            return ["id": note.noteID, "title": note.title, "version": note.version,
                    "folder": note.folder, "tags": note.tags, "updated_at_unix_ms": note.updatedAtUnixMs]
        }
        let result: [String: Any]
        switch op {
        case .folders:
            result = ["folders": try await client.listFolders(ownerUserID: owner)]
        case .list:
            let query = try Codec.optionalString(args, key: "query")
            let limit = try Codec.optionalInteger(args, key: "limit") ?? 20
            guard (1...500).contains(limit) else { return .failure("Invalid limit.") }
            let notes = try await client.listNotes(ownerUserID: owner, query: query, limit: UInt32(limit))
            result = ["notes": try notes.map(metadata)]
        case .read:
            let detail = try await client.getNote(ownerUserID: owner, noteID: string("id"))
            result = ["note": try metadata(detail.note), "content": detail.content]
        case .create:
            let draft = try NotepadNoteDraft(folder: Codec.optionalString(args, key: "folder") ?? "",
                                             title: string("title"), content: string("content"))
            let detail = try await client.createNote(ownerUserID: owner, draft: draft)
            result = ["created": try metadata(detail.note)]
        case .update:
            guard let version = try Codec.optionalInteger(args, key: "version"), version > 0 else {
                return .failure("Read the note and supply its current version.")
            }
            let detail = try await client.updateNote(ownerUserID: owner, noteID: string("id"),
                expectedVersion: UInt64(version), update: .init(content: string("content")))
            result = ["updated": try metadata(detail.note)]
        }
        if op.writes { await service.agentDidWrite(owner: owner) }
        let data = try JSONSerialization.data(withJSONObject: result, options: .sortedKeys)
        return .init(String(decoding: data, as: UTF8.self))
    }
}
