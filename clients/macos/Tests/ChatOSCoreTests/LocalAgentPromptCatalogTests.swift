@testable import ChatOSCore
import XCTest

final class LocalAgentPromptCatalogTests: XCTestCase {
    func testEveryBundledTemplateLoadsWithItsDeclaredValues() {
        for template in LocalAgentPromptTemplate.allCases {
            let values = Dictionary(uniqueKeysWithValues: template.requiredPlaceholders.map { ($0, "value-\($0)") })
            let rendered = LocalAgentPromptCatalog.render(template, values: values)
            let chinese = LocalAgentPromptCatalog.render(template, language: .simplifiedChinese, values: values)
            for text in [rendered, chinese] {
                XCTAssertFalse(text.contains("{{"), template.rawValue)
                for value in values.values { XCTAssertTrue(text.contains(value), template.rawValue) }
            }
            XCTAssertFalse(rendered.isEmpty, template.rawValue)
            XCTAssertFalse(chinese.isEmpty, template.rawValue)
            XCTAssertNotEqual(rendered, chinese, template.rawValue)
            XCTAssertEqual(rendered, LocalAgentPromptCatalog.render(template, language: .english, values: values))
        }
    }

    func testRejectsDamagedOrStaleCatalogBeforeRendering() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = root.appendingPathComponent("zh-CN")
        try FileManager.default.createDirectory(
            at: folder.appendingPathComponent("Shared"), withIntermediateDirectories: true
        )
        func check(_ markdown: String, expected: LocalAgentPromptCatalog.CatalogError) throws {
            try markdown.write(to: folder.appendingPathComponent("Chat.md"), atomically: true, encoding: .utf8)
            XCTAssertThrowsError(try LocalAgentPromptCatalog.load(language: .simplifiedChinese, root: root)) {
                XCTAssertEqual($0 as? LocalAgentPromptCatalog.CatalogError, expected)
            }
        }
        try check("# Action.Default\nold", expected: .invalidSection("Action.Default"))
        try check("# Inbox\n  ", expected: .invalidSection("Inbox"))
        try check("# Inbox\nfirst\n# Inbox\nsecond", expected: .duplicate("Inbox"))
        try check("# Direct\nmissing tool", expected: .invalidPlaceholders("Direct"))
        try check("# Inbox\n{{bad-key}}", expected: .invalidPlaceholders("Inbox"))
        try check("# Inbox\n{{extra}}", expected: .invalidPlaceholders("Inbox"))
        let missing = LocalAgentPromptTemplate.allCases.filter { $0 != .inbox }.map(\.rawValue).sorted()
        try check("# Inbox\r\ntext\r\n## Note\r\nmore", expected: .missing(missing))
    }

    func testSharedMarkdownAndCapabilityDiscoveryHaveOneSource() throws {
        let root = try XCTUnwrap(ChatOSCoreResourceBundle.bundle.url(forResource: "AgentPrompts", withExtension: nil))
        for language in ChatOSLanguage.allCases {
            let shared = root.appendingPathComponent(language.rawValue).appendingPathComponent("Shared")
            for template in [LocalAgentPromptTemplate.autonomy, .delegation, .recovery, .agentDefaultRole, .projectDocker] {
                let source = try String(contentsOf: shared.appendingPathComponent(template.rawValue + ".md"), encoding: .utf8)
                XCTAssertEqual(source.trimmingCharacters(in: .whitespacesAndNewlines),
                               LocalAgentPromptCatalog.render(template, language: language))
            }
        }
        XCTAssertEqual(LocalAgentPromptCatalog.render(.discovery),
                       try BundledAgentSkillLoader.load(named: "chatos-capability-discovery").instructions)
    }

    func testPromptTemplatesSubstituteRuntimeValues() {
        let role = "保持 {{agent_name}}、{{role_prompt}} 和 $1 原样 🧑🏽‍💻"
        let rendered = LocalAgentPromptCatalog.render(
            .directIdentity, values: ["agent_name": "Ada {{role_prompt}}", "role_prompt": role]
        )
        XCTAssertTrue(rendered.contains(role))
        XCTAssertTrue(rendered.contains("Ada {{role_prompt}}"))
    }

    func testLocalProjectPermissionIsIndependentOfSkillsAndManagerAppointment() {
        let rendered = LocalAgentPromptCatalog.render(.permissionLocalProjects, language: .simplifiedChinese)
        XCTAssertFalse(rendered.contains("<skill "))
        XCTAssertTrue(rendered.contains("即使没有担任团队项目经理"))
        XCTAssertTrue(rendered.contains("project_catalog"))
        XCTAssertTrue(rendered.contains("team_propose_existing"))
        XCTAssertTrue(rendered.contains("team_propose_new_project"))
        XCTAssertTrue(rendered.contains("team_propose_import_directory"))
        XCTAssertTrue(rendered.contains("猜测、补全、改写成 /"))
        XCTAssertTrue(rendered.contains("不创建、移动、复制或建立软链接"))
    }

    func testCommunicationCycleSeparatesProjectPermissionFromTodoManagerRouting() {
        let rendered = LocalAgentPromptCatalog.render(
            .managerCycle, language: .simplifiedChinese,
            values: ["heartbeat_directive": "", "inbox_tool": "chat_read_inbox"]
        )
        XCTAssertTrue(rendered.contains("不属于任何群聊、私聊或项目"))
        XCTAssertTrue(rendered.contains("chat_read_inbox"))
        XCTAssertTrue(rendered.contains("reply_to_message_ref"))
        XCTAssertTrue(rendered.contains("target_agent_ref"))
        XCTAssertFalse(rendered.contains("chat_read_all_unread"))
        XCTAssertTrue(rendered.contains("统一调用 chat_send_message"))
        XCTAssertTrue(rendered.contains("禁止索要或编排 conversation_ref"))
        XCTAssertTrue(rendered.contains("只有团队明确指定的项目经理"))
        XCTAssertTrue(rendered.contains("requirement_survey_write"))
        XCTAssertTrue(rendered.contains("普通 blocked Todo 不是 Human 待办"))

        let todoStatus = LocalAgentPromptCatalog.render(.todoStatusCycle, language: .simplifiedChinese)
        XCTAssertTrue(todoStatus.contains("Agent 通讯层唤醒"))
        XCTAssertTrue(todoStatus.contains("不是 Todo 执行层继续运行"))
        XCTAssertFalse(todoStatus.contains("chat_read_all_unread"))
        XCTAssertTrue(todoStatus.contains("禁止管理 conversation_ref"))
    }

    func testManagerAndExecutorPromptsUseDifferentRuntimeIdentities() {
        let manager = LocalAgentPromptCatalog.render(
            .managerSystem, language: .simplifiedChinese,
            values: [
                "agent_name": "丹青",
                "responsibility": "负责设计",
                "role_prompt": "保持一致",
                "capability_discovery_skill": "capability",
                "staffing_instructions": "",
                "project_instructions": "",
                "manager_instructions": "manager",
                "todo_status_instructions": "",
                "compact_communication_skill": "communication",
            ]
        )
        XCTAssertTrue(manager.contains("通讯 Run 属于你这个 Agent"))
        XCTAssertTrue(manager.contains("恢复你自己的长期 Memory"))
        XCTAssertTrue(manager.contains("agent_cycle_complete"))
        XCTAssertFalse(manager.contains("当前群目标"))

        let executor = LocalAgentPromptCatalog.render(
            .executorSystem, language: .simplifiedChinese,
            values: [
                "agent_name": "丹青",
                "role_prompt": "完成任务",
                "capability_discovery_skill": "capability",
                "executor_instructions": "executor",
                "compact_communication_skill": "communication",
            ]
        )
        XCTAssertTrue(executor.contains("本轮只绑定一个 Todo"))
        XCTAssertTrue(executor.contains("这个 Todo 自己的独立 Memory"))
        XCTAssertTrue(executor.contains("不负责给群聊或私聊发消息"))
        XCTAssertFalse(executor.contains("chat_read_all_unread"))
    }

}
