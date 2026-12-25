import ChatOSCore
import CryptoKit
import Foundation

public struct DeliveryRecipient: Identifiable, Sendable, Equatable {
    public let id, roomID, name, role: String
}

extension NativeLocalAgentMessageTaskGraphService {
    public func appendDeliveryWork(
        owner: String, project: String, source: ProjectDelivery, recipient: DeliveryRecipient,
        text: String, operation: String, store: PostgresAgentGroupChatStore
    ) async throws -> String {
        guard try requireOwner() == owner, source.owner == owner, source.project == project,
              TaskChangeCommand.enabled else { throw AgentGroupChatError.permissionDenied }
        if source.todoID == nil {
            guard source.origin == .conversation || source.origin == .direct,
                  let message = source.sourceMessageID, source.id.hasPrefix("task:") else {
                throw AgentGroupChatError.permissionDenied
            }
            let snapshot = try await deliverySnapshot(.init(
                owner_user_id: owner, task_id: String(source.id.dropFirst(5)), source_message_id: message,
                conversation_id: source.origin == .conversation ? source.conversationID : nil,
                room_id: source.origin == .direct ? source.roomID : nil
            ))
            guard snapshot.project_id == project, snapshot.request_id == source.requestID,
                  snapshot.state != "cancelled", snapshot.task_version == Int64(source.version),
                  snapshot.review_id == source.reviewHead else { throw AgentGroupChatError.conflict }
        }
        return try await store.appendVerifiedWork(source, recipient: recipient, text: text, operation: operation)
    }
}

extension PostgresAgentGroupChatStore {
    public func deliveryRecipients(owner: String, project: String) throws -> [DeliveryRecipient] {
        guard let room = try readActiveRoom(ownerUserID: owner, projectID: project),
              let manager = room.projectManagerAgentID,
              try readAgent(ownerUserID: owner, agentID: manager)?.status == .active,
              try readMember(ownerUserID: owner, roomID: room.id, agentID: manager)?.status == .active
        else { return [] }
        return try listMembers(ownerUserID: owner, roomID: room.id).compactMap { member in
            guard member.status == .active, member.agentID != manager,
                  let profile = try readAgent(ownerUserID: owner, agentID: member.agentID), profile.status == .active
            else { return nil }
            return DeliveryRecipient(id: profile.id, roomID: room.id, name: profile.draft.name, role: member.draft.role)
        }
    }

    fileprivate func appendVerifiedWork(_ source: ProjectDelivery, recipient: DeliveryRecipient,
                                        text: String, operation: String) throws -> String {
        let owner = source.owner, project = source.project
        let body = text.trimmingCharacters(in: .whitespacesAndNewlines)
        try AgentGroupChatValidation.text(body, field: "work", maximumLength: 4000)
        guard UUID(uuidString: operation) != nil, !body.isEmpty, source.execution != .cancelled,
              source.requestID != nil else { throw AgentGroupChatError.conflict }
        return try transaction {
            guard let room = try readActiveRoom(ownerUserID: owner, projectID: project),
                  let manager = room.projectManagerAgentID, room.id == recipient.roomID,
                  try deliveryRecipients(owner: owner, project: project).contains(recipient)
            else { throw AgentGroupChatError.permissionDenied }
            if source.origin == .team {
                let live = try teamDelivery(owner: owner, project: project, item: source)
                guard live.basis == source.basis, live.reviews == source.reviews, live.requestID == source.requestID,
                      live.id == source.id, live.successorID == nil else { throw AgentGroupChatError.conflict }
            } else if source.origin == .direct {
                _ = try directDeliverySource(owner: owner, project: project, item: source)
            } else if source.origin != .conversation { throw AgentGroupChatError.permissionDenied }
            let data = try JSONEncoder().encode([project, source.id, source.basis, String(source.requirementVersion),
                                                 recipient.roomID, recipient.id, body])
            let signature = Data(SHA256.hash(data: data)).base64EncodedString()
            if let pair = try query("""
                SELECT todo_id,fingerprint FROM local_delivery_links WHERE owner_user_id=? AND operation_id=?
                """, [.text(owner),.text(operation)], row: { (Self.string($0,0),Self.string($0,1)) }).first {
                guard pair.1 == signature else { throw AgentGroupChatError.conflict }
                return pair.0
            }
            // Only the text confirmed in the sheet goes to the recipient.
            let now = Self.now()
            let next = try createAgentTodo(ownerUserID: owner, agentID: recipient.id, requestKey: "append-" + operation,
                draft: .init(title: String(body.prefix(120)), detail: body, teamRoomID: room.id, creatorAgentID: manager),
                nowUnixMs: now)
            try linkWork(source, todoID: next.id, operationID: operation, fingerprint: signature)
            _ = try enqueueAgentTodoReady(ownerUserID: owner, agentID: recipient.id, todoID: next.id, nowUnixMs: now)
            return next.id
        }
    }

    func linkWork(_ source: ProjectDelivery, todoID: String, operationID: String, fingerprint: String) throws {
        guard let request = source.requestID else { throw AgentGroupChatError.conflict }
        try execute("""
            INSERT INTO local_delivery_links(owner_user_id,project_id,operation_id,request_id,parent_id,todo_id,
                fingerprint,parent_requirement) VALUES(?,?,?,?,?,?,?,?)
            """, [.text(source.owner), .text(source.project), .text(operationID), .text(request), .text(source.id),
                  .text(todoID), .text(fingerprint), .integer(Int64(source.requirementVersion))])
    }

    func loadDeliveryParents(owner: String, project: String, items: inout [ProjectDelivery]) throws {
        let ids = items.compactMap(\.todoID)
        guard !ids.isEmpty else { return }
        let pairs = try query("""
            SELECT todo_id,request_id,parent_id,parent_requirement FROM local_delivery_links
            WHERE owner_user_id=? AND project_id=? AND todo_id IN (SELECT value FROM json_array_elements_text(?::json))
            """, [.text(owner), .text(project), .text(try encodeStrings(ids))]) {
                (Self.string($0,0), (Self.string($0,1), Self.string($0,2), Int($0.integer(3))))
            }
        let parents = Dictionary(uniqueKeysWithValues: pairs)
        for i in items.indices {
            guard let id = items[i].todoID, let row = parents[id] else { continue }
            items[i].requestID = row.0
            items[i].parentID = row.1
            items[i].parentRequirement = row.2
        }
    }
}
