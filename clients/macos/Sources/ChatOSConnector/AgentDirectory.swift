import ChatOSCore
import Foundation

public struct AgentDirectoryEntry: Sendable, Equatable {
    public var teams: [String] = []
    public var teamIDs: [String] = []
    public var templateProjects: [String] = []
    public var pinned = false
    public var hasChat = false
    public var collapsed: Bool { !pinned && !hasChat && teams.isEmpty && !templateProjects.isEmpty }
    public var affiliation: String {
        guard let team = teams.first else { return "" }
        return teams.count == 1 ? team : team + " +\(teams.count - 1)"
    }
}

extension PostgresAgentGroupChatStore {
    public func agentDirectory(owner: String) throws -> [String: AgentDirectoryEntry] {
        let rows = try query("""
            SELECT m.agent_id,r.name,r.id,COALESCE(legacy.project_id,r.project_id),r.status,r.conversation_kind,
                   d.role_name,COALESCE(v.pinned,0),m.status,
                   CASE WHEN r.conversation_kind='human_agent_direct' AND EXISTS(
                       SELECT FROM project_agent_messages msg WHERE msg.owner_user_id=r.owner_user_id
                       AND msg.room_id=r.id AND msg.sender_kind='human') THEN 1 ELSE 0 END
            FROM project_agent_room_members m JOIN project_agent_rooms r
              ON r.owner_user_id=m.owner_user_id AND r.id=m.room_id
            LEFT JOIN local_legacy_group_bindings legacy ON legacy.owner_user_id=r.owner_user_id AND legacy.room_id=r.id
            LEFT JOIN local_delivery_roles d ON d.owner_user_id=m.owner_user_id AND d.agent_id=m.agent_id AND d.room_id=m.room_id
            LEFT JOIN local_agent_visibility v ON v.owner_user_id=m.owner_user_id AND v.agent_id=m.agent_id
            WHERE m.owner_user_id=? ORDER BY r.created_at_unix_ms DESC,r.id DESC
            """, [.text(owner)]) { row in
                (agent: Self.string(row,0), name: Self.string(row,1), id: Self.string(row,2), project: Self.string(row,3),
                 active: Self.string(row,4) == "active" && Self.string(row,8) == "active",
                 team: Self.string(row,5) == "project_team", template: row.text(6) != nil,
                 pinned: row.integer(7) == 1, chat: row.integer(9) == 1)
            }
        var result: [String: AgentDirectoryEntry] = [:]
        for row in rows {
            var entry = result[row.agent] ?? .init()
            entry.pinned = row.pinned
            if row.template { entry.templateProjects.append(row.project) }
            if row.active && row.team {
                entry.teams.append(row.name)
                entry.teamIDs.append(row.id)
            }
            if row.chat { entry.hasChat = true }
            result[row.agent] = entry
        }
        for id in try query("SELECT agent_id FROM local_agent_visibility WHERE owner_user_id=? AND pinned=1",
                            [.text(owner)], row: { Self.string($0,0) }) {
            result[id, default: .init()].pinned = true
        }
        return result
    }

    public func pinAgent(owner: String, id: String, pinned: Bool) throws {
        guard try readAgent(ownerUserID: owner, agentID: id)?.status == .active else { throw AgentGroupChatError.notFound }
        try execute("""
            INSERT INTO local_agent_visibility(owner_user_id,agent_id,pinned) VALUES(?,?,?)
            ON CONFLICT(owner_user_id,agent_id) DO UPDATE SET pinned=excluded.pinned
            """, [.text(owner),.text(id),.integer(pinned ? 1 : 0)])
    }
}
