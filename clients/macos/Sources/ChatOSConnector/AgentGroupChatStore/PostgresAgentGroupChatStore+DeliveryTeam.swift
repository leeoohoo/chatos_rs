import ChatOSCore
import Foundation

extension PostgresAgentGroupChatStore {
    /// Provisioning and membership are atomic, including a racing second create.
    public func createDeliveryTeam(
        ownerUserID: String, projectID: String, draft: ProjectAgentRoomDraft, modelConfigID: String,
        requestKey: String = UUID().uuidString.lowercased(), reuseArchived: Bool = false
    ) throws -> ProjectAgentRoom {
        try AgentGroupChatValidation.identifier(ownerUserID, field: "ownerUserID")
        try AgentGroupChatValidation.identifier(projectID, field: "projectID")
        try draft.validate()
        try AgentGroupChatValidation.identifier(requestKey, field: "requestKey")
        return try transaction {
            if let existingID = try query("""
                SELECT room_id FROM local_delivery_roles WHERE owner_user_id=? AND request_key=? LIMIT 1
                """, [.text(ownerUserID),.text(requestKey)], row: { Self.string($0,0) }).first {
                guard let existing = try readRoom(ownerUserID: ownerUserID, roomID: existingID),
                      existing.projectID == projectID, existing.draft == draft, existing.status == .active,
                      let id = existing.projectManagerAgentID,
                      try readAgent(ownerUserID: ownerUserID, agentID: id)?.draft.modelConfigID == modelConfigID
                else { throw AgentGroupChatError.conflict }
                return existing
            }
            var roles: [String: String] = [:]
            if reuseArchived {
                let members = try query("""
                    SELECT d.role_name,d.agent_id FROM local_delivery_roles d WHERE d.owner_user_id=? AND d.room_id=(
                        SELECT r.id FROM project_agent_rooms r WHERE r.owner_user_id=? AND r.project_id=?
                          AND r.status='archived' AND r.conversation_kind='project_team'
                          AND EXISTS(SELECT FROM local_delivery_roles x WHERE x.owner_user_id=r.owner_user_id AND x.room_id=r.id)
                        ORDER BY r.updated_at_unix_ms DESC,r.id DESC LIMIT 1)
                    """, [.text(ownerUserID),.text(ownerUserID),.text(projectID)]) { (Self.string($0,0),Self.string($0,1)) }
                guard members.count == 4 else { throw AgentGroupChatError.notFound }
                roles = Dictionary(uniqueKeysWithValues: members)
            }
            func create(_ name: String, _ responsibility: String) throws -> LocalAgentProfile {
                if reuseArchived {
                    guard let id = roles[name], let profile = try readAgent(ownerUserID: ownerUserID, agentID: id),
                          profile.status == .active, profile.draft.modelConfigID == modelConfigID,
                          profile.draft.permissionIDs.isEmpty, profile.draft.defaultPluginIDs.isEmpty,
                          profile.draft.defaultSkillIDs.isEmpty, !profile.draft.heartbeatEnabled,
                          profile.draft.rolePrompt == responsibility else { throw AgentGroupChatError.conflict }
                    return profile
                }
                let profile = try createAgent(ownerUserID: ownerUserID, draft: .init(
                    name: name, description: responsibility, rolePrompt: responsibility, modelConfigID: modelConfigID
                ))
                roles[name] = profile.id
                return profile
            }
            let manager = try create("项目经理", "澄清范围和验收标准，按交付物分派任务并维护依赖。简单问题直接回答。要求改变时检查受影响的任务及文档，重新安排核验，列明未验证项。")
            let room = try insertManagedRoom(
                ownerUserID: ownerUserID, projectID: projectID, draft: draft, projectManagerAgentID: manager.id
            )
            for agent in [
                try create("开发", "在项目授权范围内实现需求，保留用户已有修改，提供文件路径和测试结果。"),
                try create("文档", "根据最新要求和实际成果编写使用说明与示例，核对敏感信息，报告交付文件。"),
                try create("验收", "逐项独立复核文件、示例和测试，提供证据。明确未通过、阻塞和未核验项，不擅自发布。")
            ] {
                try insertDirectMember(ownerUserID: ownerUserID, roomID: room.id, agent: agent, nowUnixMs: Self.now())
            }
            for (role, id) in roles {
                try execute("""
                    INSERT INTO local_delivery_roles(owner_user_id,room_id,agent_id,role_name,request_key)
                    VALUES(?,?,?,?,?)
                    """, [.text(ownerUserID),.text(room.id),.text(id),.text(role),.text(requestKey)])
            }
            return room
        }
    }
}
