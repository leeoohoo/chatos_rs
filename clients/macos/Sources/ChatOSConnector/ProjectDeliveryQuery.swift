import ChatOSCore
import Foundation

extension NativeLocalAgentMessageTaskGraphService {
    private struct IndexQuery: Encodable, Sendable {
        let type = "list_project_deliveries"
        let owner_user_id, project_id: String
        let after_task_id: String?
        let snapshot: Int64?
    }

    private struct IndexResponse: Decodable, Sendable {
        let type: String
        let page: Page
        struct Page: Decodable, Sendable {
            let items: [DeliveryTaskRow]
            let snapshot: Int64
            let next_after_task_id: String?
        }
    }

    public func projectDeliveries(owner: String, project: String, store: PostgresAgentGroupChatStore) async throws -> [ProjectDelivery] {
        guard try requireOwner() == owner else { throw AgentGroupChatError.permissionDenied }
        let generation = ownerGeneration
        var after: String?
        var snapshot: Int64?
        var result: [ProjectDelivery] = []
        var seen = Set<String>()
        repeat {
            try Task.checkCancellation()
            let response: IndexResponse = try await client.host.request(IndexQuery(
                owner_user_id: owner, project_id: project, after_task_id: after, snapshot: snapshot
            ))
            let page = response.page
            guard response.type == "project_deliveries", generation == ownerGeneration,
                  snapshot == nil || snapshot == page.snapshot else { throw AgentGroupChatError.conflict }
            for row in page.items {
                guard seen.insert(row.taskID).inserted, let item = Self.delivery(row, owner: owner, project: project)
                else { throw NativeLocalAgentHostError.invalidResponse }
                result.append(item)
            }
            if let next = page.next_after_task_id, next == after || next != page.items.last?.taskID {
                throw NativeLocalAgentHostError.invalidResponse
            }
            snapshot = page.snapshot
            after = page.next_after_task_id
        } while after != nil
        let legacy = try await store.legacyTaskReviews(owner: owner, project: project, tasks: result)
        guard generation == ownerGeneration else { throw AgentGroupChatError.permissionDenied }
        let reviewed = try await applyingTaskReviews(owner: owner, project: project, items: legacy)
        // Reviews use their own pages. Check the generation once more before
        // publishing the combined result, including the single-page case.
        if let last = result.last, let snapshot {
            let boundary: IndexResponse = try await client.host.request(IndexQuery(
                owner_user_id: owner, project_id: project, after_task_id: String(last.id.dropFirst(5)), snapshot: snapshot
            ))
            guard generation == ownerGeneration, boundary.type == "project_deliveries",
                  boundary.page.snapshot == snapshot, boundary.page.items.isEmpty,
                  boundary.page.next_after_task_id == nil else { throw AgentGroupChatError.conflict }
        }
        return reviewed
    }

    public func deliverySource(_ item: ProjectDelivery) async throws -> String {
        guard try requireOwner() == item.owner, let chat = item.conversationID,
              let message = item.sourceMessageID, item.origin == .conversation else {
            throw AgentGroupChatError.permissionDenied
        }
        let generation = ownerGeneration
        let snapshot = try await deliverySnapshot(.init(owner_user_id: item.owner,
            task_id: String(item.id.dropFirst(5)), source_message_id: message, conversation_id: chat))
        let context = try await NativeLocalAgentConversationClient(host: client.host).snapshot(
            owner: item.owner, conversation: chat, messageID: message
        )
        guard generation == ownerGeneration, snapshot.project_id == item.project,
              context.conversation.ownerUserID == item.owner, context.conversation.resource?.resourceID == item.project,
              context.conversation.resource?.kind == .project, let row = context.message,
              row.messageID == message, row.role == "user", row.turnID == item.turnID else {
            throw AgentGroupChatError.permissionDenied
        }
        return row.content.conversationDisplayText
    }

    public func changeDelivery(_ item: ProjectDelivery, operationID: String, note: String, dispatch: Bool) async throws {
        guard item.origin == .conversation, let chat = item.conversationID, let message = item.sourceMessageID,
              let version = Int64(item.version), TaskChangeCommand.enabled else { throw AgentGroupChatError.conflict }
        var command = TaskChangeCommand(owner_user_id: item.owner, task_id: String(item.id.dropFirst(5)),
                                        source_message_id: message, conversation_id: chat)
        let snapshot = try await deliverySnapshot(command)
        guard snapshot.project_id == item.project, snapshot.review_id == item.reviewHead, snapshot.task_version == version,
              !dispatch || snapshot.can_dispatch else { throw AgentGroupChatError.conflict }
        command.type = "request_task_change"
        command.operation_id = operationID
        command.expected_task_version = version
        command.expected_requirement_version = snapshot.requirement_version
        command.expected_review_id = item.reviewHead
        command.mode = dispatch ? "apply" : "record"
        command.content = note
        _ = try await deliverySnapshot(command)
    }
}

extension PostgresAgentGroupChatStore {
    public func projectTeamDeliveries(owner: String, project: String) throws -> [ProjectDelivery] {
        try transaction {
            var cursor: TeamDeliveryCursor?
            var items: [ProjectDelivery] = []
            repeat {
                try Task.checkCancellation()
                let page = try teamDeliveryPage(owner: owner, project: project, before: cursor, limit: 100)
                items += page.items
                cursor = page.next
            } while cursor != nil
            return items
        }
    }

    public func directDeliverySource(owner: String, project: String, item: ProjectDelivery) throws -> String {
        guard item.owner == owner, item.project == project, let id = item.sourceMessageID, let room = item.roomID,
              let agent = item.agentID, item.origin == .direct, item.id.hasPrefix("task:agent-direct-task-"),
              let request = try directTaskRequest(ownerUserID: owner,
                graphID: "agent-direct-graph-" + item.id.dropFirst("task:agent-direct-task-".count)),
              request.source.agentID == agent, request.source.roomID == room, request.project?.id == project,
              request.source.triggerMessageID == id, try activeDirectTaskProfile(request) != nil,
              let message = try message(ownerUserID: owner, roomID: room, messageID: id)
        else { throw AgentGroupChatError.permissionDenied }
        return message.content
    }

    @discardableResult
    public func dispatchTeamRevision(owner: String, project: String, item: ProjectDelivery) throws -> String {
        try transaction {
            let current = try teamDelivery(owner: owner, project: project, item: item)
            guard current.basis == item.basis, current.reviews == item.reviews, let room = current.roomID,
                  let agent = current.agentID, let todoID = current.todoID,
                  let team = try readActiveRoom(ownerUserID: owner, projectID: project),
                  let manager = team.projectManagerAgentID, team.id == room,
                  try readMember(ownerUserID: owner, roomID: room, agentID: agent)?.status == .active
            else { throw AgentGroupChatError.conflict }
            if let id = current.successorID { return id }
            guard current.canDispatch else { throw AgentGroupChatError.conflict }
            if current.changeState == "recorded", current.execution == .blocked {
                let now = Self.now()
                _ = try updateAgentTodo(ownerUserID: owner, agentID: agent, todoID: todoID,
                                        update: .init(status: .pending), nowUnixMs: now)
                _ = try enqueueAgentTodoReady(ownerUserID: owner, agentID: agent, todoID: todoID, nowUnixMs: now)
                return todoID
            }
            let notes = current.reviews.filter { !$0.approved }.map(\.note) + current.changedAssets
            let detail = ([current.objective, current.result] + notes).filter { !$0.isEmpty }.joined(separator: "\n")
            let now = Self.now()
            let key = "revision-" + todoID + "-" + String(current.reviews.count)
            let next = try createAgentTodo(ownerUserID: owner, agentID: agent, requestKey: key,
                draft: .init(title: String(("复核 · " + item.title).prefix(500)), detail: detail,
                             teamRoomID: room, creatorAgentID: manager), nowUnixMs: now)
            try execute("""
                INSERT INTO local_delivery_operations(owner_user_id,operation_id,project_id,item_id,sequence,fingerprint,successor_id)
                VALUES(?,?,?,?,?,?,?)
                ON CONFLICT(owner_user_id,project_id,item_id,sequence) DO UPDATE SET successor_id=excluded.successor_id
                """, [.text(owner),.text(key),.text(project),.text(item.id),.integer(Int64(current.reviews.count)),
                      .text(item.basis),.text(next.id)])
            try linkWork(current, todoID: next.id, operationID: key, fingerprint: current.basis)
            _ = try enqueueAgentTodoReady(ownerUserID: owner, agentID: agent, todoID: next.id, nowUnixMs: now)
            return next.id
        }
    }
}
