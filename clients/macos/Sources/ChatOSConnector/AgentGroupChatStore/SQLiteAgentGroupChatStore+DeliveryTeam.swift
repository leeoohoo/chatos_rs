import ChatOSCore
import Foundation

extension SQLiteAgentGroupChatStore {
    /// Provisioning and membership are atomic, including a racing second create.
    public func createDeliveryTeam(
        ownerUserID: String, projectID: String, draft: ProjectAgentRoomDraft, modelConfigID: String
    ) throws -> ProjectAgentRoom {
        try AgentGroupChatValidation.identifier(ownerUserID, field: "ownerUserID")
        try AgentGroupChatValidation.identifier(projectID, field: "projectID")
        try draft.validate()
        return try transaction {
            func create(
                _ name: String, _ responsibility: String,
                profession: String = LocalAgentSkillCatalog.legacyProfessionKey
            ) throws -> LocalAgentProfile {
                try createAgent(ownerUserID: ownerUserID, draft: .init(
                    name: name, description: responsibility, rolePrompt: responsibility,
                    modelConfigID: modelConfigID, professionKey: profession
                ))
            }
            let manager = try create("项目经理", "澄清范围和验收标准，按交付物分派任务并维护依赖。简单问题直接回答。要求改变时检查受影响的任务及文档，重新安排核验，列明未验证项。", profession: "project_manager")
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
            return room
        }
    }
}
