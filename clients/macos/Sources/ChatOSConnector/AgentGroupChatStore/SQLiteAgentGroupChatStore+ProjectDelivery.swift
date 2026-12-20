import ChatOSAgentRuntime
import ChatOSCore
import CryptoKit
import Foundation
import SQLite3

extension SQLiteAgentGroupChatStore {
    /// Store only version identifiers and human decisions. Never copy project contents into the review log.
    public func projectDeliveries(
        ownerUserID owner: String, projectID project: String, tasks: [ProjectDelivery]
    ) throws -> [ProjectDelivery] {
        try AgentGroupChatValidation.identifier(owner, field: "ownerUserID")
        try AgentGroupChatValidation.identifier(project, field: "projectID")
        guard tasks.allSatisfy({ $0.owner == owner && $0.project == project && $0.todoID == nil })
        else { throw AgentGroupChatError.permissionDenied }
        var items = tasks
        if let room = try readActiveRoom(ownerUserID: owner, projectID: project) {
            items += try teamDeliveries(owner: owner, project: project, room: room.id)
        }
        let rows: [(String, ProjectDelivery.Review)] = try query(
            """
            SELECT item_id, sequence, approved, note, created_at_unix_ms, basis
            FROM local_project_delivery_reviews WHERE owner_user_id = ? AND project_id = ?
            ORDER BY item_id, sequence
            """, [.text(owner), .text(project)]
        ) { row in
            (Self.string(row, 0), .init(
                sequence: Int(sqlite3_column_int64(row, 1)), approved: sqlite3_column_int(row, 2) == 1,
                note: Self.string(row, 3), timestamp: sqlite3_column_int64(row, 4), basis: Self.string(row, 5)
            ))
        }
        let reviews = Dictionary(grouping: rows, by: { $0.0 })
        for index in items.indices {
            items[index].reviews = reviews[items[index].id]?.map(\.1) ?? []
        }
        return items.sorted { ($0.updated, $0.id) > ($1.updated, $1.id) }
    }

    private func teamDeliveries(owner: String, project: String, room: String) throws -> [ProjectDelivery] {
        let todos = try listTeamTodos(ownerUserID: owner, teamRoomID: room, includeTerminal: true)
        guard !todos.isEmpty else { return [] }
        let names = Dictionary(uniqueKeysWithValues: try query(
            "SELECT id, name FROM local_agent_profiles WHERE owner_user_id = ?", [.text(owner)]
        ) { (Self.string($0, 0), Self.string($0, 1)) })
        // Progress notes are updated by routine reporting and are not changes to scope.
        let assets = try query(
            """
            SELECT id, title, revision, category, status, created_at_unix_ms FROM local_agent_team_assets
            WHERE owner_user_id = ? AND team_room_id = ? ORDER BY id
            """, [.text(owner), .text(room)]
        ) { row in
            (id: Self.string(row, 0), title: Self.string(row, 1), version: sqlite3_column_int64(row, 2),
             category: Self.string(row, 3), status: Self.string(row, 4), created: sqlite3_column_int64(row, 5))
        }
        let snapshots = try query(
            """
            SELECT todo_id, asset_id, revision, category, captured_at_unix_ms, title
            FROM local_agent_todo_asset_snapshots WHERE owner_user_id = ? AND team_room_id = ?
            """, [.text(owner), .text(room)]
        ) { row in
            (todo: Self.string(row, 0), id: Self.string(row, 1), version: sqlite3_column_int64(row, 2),
             category: Self.string(row, 3), captured: sqlite3_column_int64(row, 4), title: Self.string(row, 5))
        }
        let grouped = Dictionary(grouping: snapshots, by: \.todo)
        return try todos.map { todo in
            var item = try Self.delivery(todo, project: project, name: names[todo.agentID] ?? "团队成员")
            let captured = grouped[todo.id] ?? []
            let baseline = Dictionary(uniqueKeysWithValues: captured.map { ($0.id, $0) })
            let start = captured.first?.captured ?? todo.createdAtUnixMs
            item.assetVersions = captured.map { "v\($0.version) · \($0.title)" }.sorted()
            var basis: [String] = []
            for asset in assets {
                let old = baseline[asset.id]
                guard asset.category != "current_progress" || (old != nil && old?.category != "current_progress") else { continue }
                guard old != nil || (asset.created >= start && asset.status == "active" && todo.status != .pending) else { continue }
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
        let checks = todo.acceptanceChecks
        switch todo.status {
        case .cancelled: stage = .cancelled
        case _ where checks.contains(where: { $0.requiresHuman && $0.status == .blocked }): stage = .decision
        case .blocked: stage = .blocked
        case .completed:
            stage = checks.contains(where: { $0.status == .failed || $0.status == .blocked }) ? .blocked : .ready
        default: stage = .working
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let digest = Data(SHA256.hash(data: try encoder.encode(todo))).base64EncodedString()
        return .init(
            id: "todo:" + todo.id, title: todo.title, assignee: name,
            objective: todo.executionContract.objective, outputs: todo.executionContract.expectedOutputs,
            criteria: todo.executionContract.acceptanceCriteria,
            evidence: checks.map { check in
                let label = switch check.status {
                case .passed: "通过"
                case .failed: "未通过"
                case .blocked: "阻塞"
                case .notApplicable: "不适用"
                case .inProgress: "核验中"
                default: "待核验"
                }
                return ["#\(check.position) \(label)", check.evidence, check.blockedReason].filter { !$0.isEmpty }.joined(separator: " · ")
            },
            result: todo.result, blocker: todo.blockedReason, updated: todo.updatedAtUnixMs,
            execution: stage, todoID: todo.id, roomID: todo.teamRoomID, version: digest,
            owner: todo.ownerUserID, project: project
        )
    }

    /// Reject an old sheet after another edit, a refreshed result, or a change of project material.
    public func reviewDelivery(
        ownerUserID owner: String, projectID project: String, item: ProjectDelivery, approve: Bool, note: String
    ) throws {
        guard item.owner == owner, item.project == project else { throw AgentGroupChatError.permissionDenied }
        let text = note.trimmingCharacters(in: .whitespacesAndNewlines)
        try AgentGroupChatValidation.text(text, field: "deliveryReview", maximumLength: 4000)
        try transaction {
            guard let actual = try projectDeliveries(
                ownerUserID: owner, projectID: project, tasks: item.todoID == nil ? [item] : []
            ).first(where: { $0.id == item.id }),
                actual == item, actual.execution != .cancelled, !approve || actual.canApprove
            else { throw AgentGroupChatError.conflict }
            try execute(
                """
                INSERT INTO local_project_delivery_reviews
                    (owner_user_id, project_id, item_id, sequence, basis, approved, note, created_at_unix_ms)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?)
                """,
                [.text(owner), .text(project), .text(item.id), .integer(Int64(item.reviews.count + 1)),
                 .text(item.basis), .integer(approve ? 1 : 0), .text(text), .integer(Self.now())]
            )
        }
    }
}

extension SQLiteAgentGroupChatStore {
    func missingCompanionChanges(owner: String, messages: [String]) throws -> Set<String> {
        guard !messages.isEmpty else { return [] }
        let slots = Array(repeating: "?", count: messages.count).joined(separator: ",")
        let recorded = try query(
            "SELECT basis FROM local_project_delivery_reviews WHERE owner_user_id = ? AND basis IN (\(slots))",
            [.text(owner)] + messages.map { .text("wechat:" + $0) }
        ) { String(Self.string($0, 0).dropFirst("wechat:".count)) }
        return Set(messages).subtracting(recorded)
    }

    /// A relay retry can arrive after both the message and a later human decision were committed.
    /// Never invalidate that later decision twice.
    func recordCompanionChange(_ item: ProjectDelivery, messageID: String, note: String) throws {
        let key = "wechat:" + messageID
        let inserted = try transaction {
            let previous = try query(
                """
                SELECT project_id, item_id, note FROM local_project_delivery_reviews
                WHERE owner_user_id = ? AND basis = ? LIMIT 1
                """, [.text(item.owner), .text(key)]
            ) { (Self.string($0, 0), Self.string($0, 1), Self.string($0, 2)) }.first
            if let previous {
                guard previous.0 == item.project, previous.1 == item.id, previous.2 == note else {
                    throw AgentGroupChatError.conflict
                }
                return false
            }
            try execute(
                """
                INSERT INTO local_project_delivery_reviews
                  (owner_user_id, project_id, item_id, sequence, basis, approved, note, created_at_unix_ms)
                SELECT ?, ?, ?, COALESCE(MAX(sequence), 0) + 1, ?, 0, ?, ?
                FROM local_project_delivery_reviews WHERE owner_user_id = ? AND project_id = ? AND item_id = ?
                """,
                [.text(item.owner), .text(item.project), .text(item.id), .text(key), .text(note), .integer(Self.now()),
                 .text(item.owner), .text(item.project), .text(item.id)]
            )
            return true
        }
        if inserted {
            NotificationCenter.default.post(
                name: ProjectDelivery.revisionReceived, object: nil,
                userInfo: ["owner": item.owner, "project": item.project, "item": item.id]
            )
        }
    }
}
