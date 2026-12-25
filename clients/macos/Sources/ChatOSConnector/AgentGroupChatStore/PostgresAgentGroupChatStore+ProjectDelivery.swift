import ChatOSAgentRuntime
import ChatOSCore
import CryptoKit
import Foundation

extension PostgresAgentGroupChatStore {
    public struct TeamDeliveryCursor: Sendable {
        let room: String
        let updated: Int64
        let id: String
    }

    public func teamDeliveryPage(owner: String, project: String, before: TeamDeliveryCursor? = nil,
                                 limit: Int = 40) throws -> (items: [ProjectDelivery], next: TeamDeliveryCursor?) {
        try AgentGroupChatValidation.identifier(owner, field: "ownerUserID")
        try AgentGroupChatValidation.identifier(project, field: "projectID")
        guard (1...100).contains(limit) else { throw AgentGroupChatError.invalidField("limit") }
        guard let room = try readActiveRoom(ownerUserID: owner, projectID: project) else { return ([], nil) }
        var values: [Value] = [.text(owner), .text(room.id)]
        var cursor = ""
        if let before {
            guard before.room == room.id else { throw AgentGroupChatError.conflict }
            cursor = " AND (updated_at_unix_ms, id) < (?, ?)"
            values += [.integer(before.updated), .text(before.id)]
        }
        values.append(.integer(Int64(limit + 1)))
        var todos = try query("""
            SELECT \(AgentTodoRepository.columns) FROM local_agent_todos
            WHERE owner_user_id = ? AND team_room_id = ?\(cursor)
            ORDER BY updated_at_unix_ms DESC, id DESC LIMIT ?
            """, values, row: AgentGroupChatRowMapper.todo)
        var next: TeamDeliveryCursor?
        if todos.count > limit {
            todos.removeLast()
            let last = todos[limit - 1]
            next = TeamDeliveryCursor(room: room.id, updated: last.updatedAtUnixMs, id: last.id)
        }
        let items = try teamDeliveries(owner: owner, project: project, room: room.id, selected: todos)
        return (try loadingReviews(owner: owner, project: project, items: items), next)
    }

    public func legacyTaskReviews(owner: String, project: String, tasks: [ProjectDelivery]) throws -> [ProjectDelivery] {
        guard tasks.allSatisfy({ $0.owner == owner && $0.project == project && $0.todoID == nil }) else {
            throw AgentGroupChatError.permissionDenied
        }
        var items = try loadingReviews(owner: owner, project: project, items: tasks)
        let messages = items.filter { $0.origin == .direct }.compactMap(\.sourceMessageID)
        if !messages.isEmpty {
            let voice = Set(try query("""
                SELECT id FROM project_agent_messages WHERE owner_user_id=? AND voice_call_id IS NOT NULL
                  AND id IN (SELECT value FROM json_array_elements_text(?::json))
                """, [.text(owner),.text(try encodeStrings(messages))]) { Self.string($0,0) })
            for index in items.indices where items[index].origin == .direct {
                if let id = items[index].sourceMessageID, voice.contains(id) { items[index].origin = .voice }
            }
        }
        return items
    }

    private func loadingReviews(owner: String, project: String, items input: [ProjectDelivery]) throws -> [ProjectDelivery] {
        guard !input.isEmpty else { return [] }
        var items = input
        let rows: [(String, ProjectDelivery.Review)] = try query(
            """
            SELECT item_id, sequence, approved, note, created_at_unix_ms, basis
            FROM local_project_delivery_reviews WHERE owner_user_id = ? AND project_id = ?
            AND item_id IN (SELECT value FROM json_array_elements_text(?::json)) ORDER BY item_id, sequence
            """, [.text(owner), .text(project), .text(try encodeStrings(items.map(\.id)))]
        ) { row in
            (Self.string(row, 0), .init(
                sequence: Int(row.integer(1)), approved: row.integer(2) == 1,
                note: Self.string(row, 3), timestamp: row.integer(4), basis: Self.string(row, 5)
            ))
        }
        let reviews = Dictionary(grouping: rows, by: { $0.0 })
        for index in items.indices {
            items[index].reviews = reviews[items[index].id]?.map(\.1) ?? []
        }
        try loadDeliveryParents(owner: owner, project: project, items: &items)
        let links = try query("""
            SELECT item_id,successor_id,held_version FROM local_delivery_operations WHERE owner_user_id=? AND project_id=?
              AND (successor_id IS NOT NULL OR held_version IS NOT NULL)
              AND item_id IN (SELECT value FROM json_array_elements_text(?::json)) ORDER BY sequence
            """, [.text(owner),.text(project),.text(try encodeStrings(items.map(\.id)))]) {
                (Self.string($0,0),(Self.optionalString($0,1),Self.optionalString($0,2)))
            }
        let linked = Dictionary(links, uniquingKeysWith: { _, last in last })
        for index in items.indices {
            guard let (successor, held) = linked[items[index].id] else { continue }
            items[index].successorID = successor
            if items[index].todoID != nil, held == items[index].version { items[index].changeState = "recorded" }
        }
        return items.sorted { ($0.updated, $0.id) > ($1.updated, $1.id) }
    }

    private func teamDeliveries(owner: String, project: String, room: String,
                                selected todos: [LocalAgentTodo]) throws -> [ProjectDelivery] {
        guard !todos.isEmpty else { return [] }
        let names = Dictionary(uniqueKeysWithValues: try query(
            "SELECT id, name FROM local_agent_profiles WHERE owner_user_id = ? AND id IN (SELECT value FROM json_array_elements_text(?::json))",
            [.text(owner), .text(try encodeStrings(todos.map(\.agentID)))]
        ) { (Self.string($0, 0), Self.string($0, 1)) })
        // Progress notes are updated by routine reporting and are not changes to scope.
        let assets = try query(
            """
            SELECT id, title, revision, category, status, created_at_unix_ms FROM local_agent_team_assets
            WHERE owner_user_id = ? AND team_room_id = ? ORDER BY id
            """, [.text(owner), .text(room)]
        ) { row in
            (id: Self.string(row, 0), title: Self.string(row, 1), version: row.integer(2),
             category: Self.string(row, 3), status: Self.string(row, 4), created: row.integer(5))
        }
        let snapshots = try query(
            """
            SELECT todo_id, asset_id, revision, category, captured_at_unix_ms, title
            FROM local_agent_todo_asset_snapshots WHERE owner_user_id = ? AND team_room_id = ?
              AND todo_id IN (SELECT value FROM json_array_elements_text(?::json)) ORDER BY todo_id, asset_id
            """, [.text(owner), .text(room), .text(try encodeStrings(todos.map(\.id)))]
        ) { row in
            (todo: Self.string(row, 0), id: Self.string(row, 1), version: row.integer(2),
             category: Self.string(row, 3), captured: row.integer(4), title: Self.string(row, 5))
        }
        let grouped = Dictionary(grouping: snapshots, by: \.todo)
        return try todos.map { todo in
            var item = try Self.delivery(todo, project: project, name: names[todo.agentID] ?? "团队成员")
            let captured = grouped[todo.id] ?? []
            if captured.isEmpty && todo.status == .pending {
                item.assetBasis = Self.fingerprint("[]")
                return item
            }
            let baseline = Dictionary(uniqueKeysWithValues: captured.map { ($0.id, $0) })
            let start = captured.first?.captured ?? todo.createdAtUnixMs
            item.assetVersions = captured.map { "v\($0.version) · \($0.title)" }.sorted()
            var basis: [String] = []
            for asset in assets {
                let old = baseline[asset.id]
                guard asset.category != "current_progress" || (old != nil && old?.category != "current_progress") else { continue }
                guard old != nil || (asset.created >= start && asset.status == "active" && todo.status != .pending) else { continue }
                guard old != nil else {
                    item.possibleAssets.append("\(asset.title) · 新增 v\(asset.version)")
                    continue
                }
                basis.append("\(asset.id):\(asset.version):\(asset.status)")
                guard asset.status != "active" || old?.version != asset.version else { continue }
                let from = old.map { "v\($0.version)" } ?? "新增"
                let to = asset.status == "active" ? "v\(asset.version)" : "已归档"
                item.changedAssets.append("\(asset.title) · \(from) → \(to)")
            }
            item.assetBasis = Self.fingerprint(try encodeJSON(basis))
            return item
        }
    }

    private static func fingerprint(_ value: String) -> String {
        Data(SHA256.hash(data: Data(value.utf8))).base64EncodedString()
    }

    private static func delivery(_ todo: LocalAgentTodo, project: String, name: String) throws -> ProjectDelivery {
        let stage: ProjectDelivery.Stage
        switch todo.status {
        case .cancelled: stage = .cancelled
        case .blocked: stage = .blocked
        case .completed: stage = .ready
        default: stage = .working
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let digest = Data(SHA256.hash(data: try encoder.encode(todo))).base64EncodedString()
        return .init(
            id: "todo:" + todo.id, title: todo.title, assignee: name,
            objective: todo.executionContract.objective, outputs: todo.executionContract.expectedOutputs,
            criteria: [], evidence: [],
            result: todo.result, blocker: todo.blockedReason, updated: todo.updatedAtUnixMs,
            execution: stage, todoID: todo.id, roomID: todo.teamRoomID, version: digest,
            owner: todo.ownerUserID, project: project, origin: .team,
            sourceMessageID: todo.sourceMessageID, agentID: todo.agentID,
            requestID: todo.sourceMessageID ?? todo.id
        )
    }

    public func teamDelivery(owner: String, project: String, item: ProjectDelivery) throws -> ProjectDelivery {
        guard item.owner == owner, item.project == project else { throw AgentGroupChatError.permissionDenied }
        // Conversation Tasks are committed by the Host. Never accept a
        // client snapshot as the authoritative row for those decisions.
        guard let id = item.todoID,
              let room = try readActiveRoom(ownerUserID: owner, projectID: project),
              room.id == item.roomID,
              let todo = try AgentTodoRepository.findMany(
                database, ownerUserID: owner, todoIDs: [id], preparedStatement: recordPreparedStatement
              ).first, todo.teamRoomID == room.id else { throw AgentGroupChatError.conflict }
        let selected = try teamDeliveries(owner: owner, project: project, room: room.id, selected: [todo])
        guard let actual = try loadingReviews(owner: owner, project: project, items: selected).first else {
            throw AgentGroupChatError.notFound
        }
        return actual
    }

    /// Reject an old sheet after another edit, a refreshed result, or a change of project material.
    @discardableResult
    public func reviewDelivery(
        ownerUserID owner: String, projectID project: String, item: ProjectDelivery, approve: Bool, note: String,
        operationID: String = UUID().uuidString.lowercased()
    ) throws -> ProjectDelivery {
        guard item.owner == owner, item.project == project else { throw AgentGroupChatError.permissionDenied }
        let text = note.trimmingCharacters(in: .whitespacesAndNewlines)
        try AgentGroupChatValidation.text(text, field: "deliveryReview", maximumLength: 4000)
        return try transaction {
            var actual = try teamDelivery(owner: owner, project: project, item: item)
            let signature = Self.fingerprint(try encodeJSON([project, item.id, item.basis, String(item.reviews.count), String(approve), text]))
            if let saved = try query("""
                SELECT fingerprint FROM local_delivery_operations WHERE owner_user_id=? AND operation_id=?
                """, [.text(owner),.text(operationID)], row: { Self.string($0,0) }).first {
                guard saved == signature else { throw AgentGroupChatError.conflict }
                return actual
            }
            guard approve || TaskChangeCommand.enabled, actual.basis == item.basis, actual.reviews == item.reviews, actual.successorID == nil,
                  actual.execution != .cancelled, !approve || actual.canApprove
            else { throw AgentGroupChatError.conflict }
            let now = Self.now()
            var heldVersion: String?
            if !approve, let agent = actual.agentID, let id = actual.todoID,
               let todo = try readTodo(ownerUserID: owner, agentID: agent, todoID: id),
               todo.status == .pending || (todo.status == .blocked && actual.changeState == "recorded") {
                // No executor owns this Todo. Keep its dependencies and grants,
                // retire the old contract and block both scheduling paths.
                let revision = "用户要求 v\(actual.requirementVersion + 1)\n" + text
                let detail = [todo.detail, revision].filter { !$0.isEmpty }.joined(separator: "\n\n")
                let contract = todo.executionContract
                let scope = [contract.scope, revision].filter { !$0.isEmpty }.joined(separator: "\n\n")
                _ = try updateAgentTodo(ownerUserID: owner, agentID: agent, todoID: id,
                    update: .init(detail: detail, status: .blocked, blockedReason: "要求已变更，等待确认派发",
                                  executionContract: .init(objective: contract.objective, scope: scope,
                                    expectedOutputs: contract.expectedOutputs, constraints: contract.constraints)),
                    nowUnixMs: now)
                actual = try teamDelivery(owner: owner, project: project, item: item)
                actual.changeState = "recorded"
                heldVersion = actual.version
            }
            try execute(
                """
                INSERT INTO local_project_delivery_reviews
                    (owner_user_id, project_id, item_id, sequence, basis, approved, note, created_at_unix_ms)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?)
                """,
                [.text(owner), .text(project), .text(item.id), .integer(Int64(item.reviews.count + 1)),
                 .text(item.basis), .integer(approve ? 1 : 0), .text(text), .integer(now)]
            )
            try execute("""
                INSERT INTO local_delivery_operations(owner_user_id,operation_id,project_id,item_id,sequence,fingerprint,held_version)
                VALUES (?,?,?,?,?,?,?)
                """, [.text(owner),.text(operationID),.text(project),.text(item.id),
                      .integer(Int64(item.reviews.count + 1)),.text(signature),.optionalText(heldVersion)])
            actual.reviews.append(.init(sequence: item.reviews.count + 1, approved: approve,
                                        note: text, timestamp: now, basis: item.basis))
            return actual
        }
    }
}
