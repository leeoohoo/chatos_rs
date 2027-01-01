import ChatOSAgentRuntime
@testable import ChatOSConnector
import ChatOSCore
import Foundation
import XCTest

final class LocalAgentPromptIntegrationTests: XCTestCase {
    private func messages(
        _ kind: ProjectAgentDeliveryTriggerKind, language: ChatOSLanguage,
        progressive: Bool, direct: Bool = false, group: Bool = false
    ) throws -> [AgentMessage] {
        let profile = LocalAgentProfile(
            id: "agent", ownerUserID: "owner",
            draft: .init(name: "Example", rolePrompt: "保留 {{inbox_tool}}", modelConfigID: "model",
                         heartbeatPrompt: "custom {{agent_name}}"),
            createdAtUnixMs: 1, updatedAtUnixMs: 1
        )
        let delivery = ProjectAgentDelivery(
            id: "delivery", ownerUserID: "owner", roomID: "room", messageID: "message",
            rootMessageID: "message", targetAgentID: profile.id, triggerKind: kind,
            status: .running, attempt: 1, hopCount: 0, deduplicationKey: "test", createdAtUnixMs: 1
        )
        return try LocalAgentGroupChatScheduler.initialMessages(
            profile: profile, delivery: delivery,
            communicationSkill: LocalAgentCompactCommunicationSkill.snapshot(
                language: language, audience: delivery.lane == .executor ? .executor : .manager
            ),
            builtinCapabilities: [], directProjects: direct || group ? [] : nil, groupChat: group,
            progressiveCommunication: progressive
        )
    }

    func testRuntimeInstructionsTrackActualInboxAndLaneInBothLanguages() throws {
        for language in ChatOSLanguage.allCases {
            for progressive in [true, false] {
                let active = progressive ? "chat_read_inbox" : "chat_read_all_unread"
                let inactive = progressive ? "chat_read_all_unread" : "chat_read_inbox"
                let direct = try messages(.mention, language: language, progressive: progressive, direct: true)
                let result = try messages(.directTaskResult, language: language, progressive: progressive, direct: true)
                let group = try messages(.mention, language: language, progressive: progressive, group: true)
                let heartbeat = try messages(.heartbeat, language: language, progressive: progressive)
                let status = try messages(.todoStatus, language: language, progressive: progressive)
                for turn in [direct, result, group, heartbeat, status] {
                    let system = try XCTUnwrap(turn.first?.content)
                    XCTAssertTrue(system.contains("保留 {{inbox_tool}}"))
                    XCTAssertTrue(system.contains(active))
                    XCTAssertFalse(system.contains(inactive))
                    XCTAssertTrue(system.contains(LocalAgentPromptCatalog.render(.visualReply, language: language)))
                    XCTAssertFalse(system.contains("chatos-profession-"))
                    XCTAssertFalse(system.contains("chatos-project-type-"))
                }
                XCTAssertTrue(heartbeat[0].content.contains("custom {{agent_name}}"))
                XCTAssertFalse(status[0].content.contains("custom {{agent_name}}"))
                XCTAssertTrue(status[0].content.contains("reply_to_message_ref"))
                XCTAssertTrue(status[0].content.contains("target_agent_ref"))
                XCTAssertTrue(status[0].content.contains(LocalAgentPromptCatalog.render(.recovery, language: language)))
                let style = LocalAgentPromptCatalog.render(.directConversationStyle, language: language)
                let resultGuidance = LocalAgentPromptCatalog.render(
                    .directResult, language: language, values: ["inbox_tool": active]
                )
                for turn in [direct, result] {
                    XCTAssertEqual(turn[0].content.components(separatedBy: style).count, 2)
                }
                XCTAssertFalse(direct[0].content.contains("prior_reply_to_request"))
                XCTAssertEqual(result[0].content.components(separatedBy: resultGuidance).count, 2)
                for key in ["prior_reply_to_request", "omitted_prior_replies", "other_pending", "same_request",
                            "check_recovery", "unresolved_task_refs", "requires_replan", "agent_project_retry_task"] {
                    XCTAssertTrue(resultGuidance.contains(key), key)
                }
                XCTAssertTrue(style.contains(language == .english ? "check the facts first" : "先核对事实"))
                XCTAssertTrue(resultGuidance.contains(language == .english ? "finish silently" : "静默调用"))
                XCTAssertTrue(resultGuidance.contains(language == .english ? "final outcome still owed" : "尚未交付的最终结果"))
                XCTAssertEqual(result[0].content.components(separatedBy: "next_before_task_ref").count, 2)
                XCTAssertEqual(result[1].content, LocalAgentPromptCatalog.render(.directResultWake, language: language))
                XCTAssertEqual(direct[1].content, LocalAgentPromptCatalog.render(.directWake, language: language))
                XCTAssertEqual(group[1].content, LocalAgentPromptCatalog.render(.groupWake, language: language))
                let executor = try messages(.todo, language: language, progressive: progressive)
                XCTAssertTrue(executor[0].content.contains("todo_get_context"))
                XCTAssertFalse(executor[0].content.contains("chat_media_create"))
                XCTAssertFalse(executor[0].content.contains(active))
                XCTAssertEqual(executor[1].content, LocalAgentPromptCatalog.render(.executorWakeUser, language: language))
            }
        }
    }

    func testRestoredCheckpointTakesItsLanguageFromTheCommunicationBundle() throws {
        var checkpoint = AgentRunCheckpoint(scope: "test", messages: [])
        XCTAssertEqual(checkpoint.agentPromptLanguage, .english)
        checkpoint.instructionBundles = [
            .init(name: "other", version: 1, contentSHA256: "other", language: "en-US", audience: "manager"),
            .init(name: LocalAgentCompactCommunicationSkill.name, version: 3,
                  contentSHA256: "previous", language: "zh-CN", audience: "manager"),
        ]
        let restored = try JSONDecoder().decode(AgentRunCheckpoint.self, from: JSONEncoder().encode(checkpoint))
        XCTAssertEqual(restored.agentPromptLanguage, .simplifiedChinese)
    }

    func testTranslatingToolHelpDoesNotChangeToolContracts() throws {
        func contract(_ value: Any) -> Any {
            if let object = value as? [String: Any] {
                return object.filter { $0.key != "description" }.mapValues(contract)
            }
            if let list = value as? [Any] { return list.map(contract) }
            return value
        }
        let english = LocalAgentChatToolProvider.toolDefinitions(language: .english)
        let chinese = LocalAgentChatToolProvider.toolDefinitions(language: .simplifiedChinese)
        XCTAssertEqual(english.map(\.name), chinese.map(\.name))
        for (en, zh) in zip(english, chinese) {
            XCTAssertNotEqual(en.description, zh.description, en.name)
            XCTAssertNil(en.description.range(of: #"\p{Han}"#, options: .regularExpression), en.name)
            XCTAssertNotNil(zh.description.range(of: #"\p{Han}"#, options: .regularExpression), zh.name)
            let a = try JSONSerialization.jsonObject(with: en.schema)
            let b = try JSONSerialization.jsonObject(with: zh.schema)
            XCTAssertEqual(contract(a) as? NSDictionary, contract(b) as? NSDictionary, en.name)
            XCTAssertEqual(en.effect, zh.effect)
        }
    }
}
