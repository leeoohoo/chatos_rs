import ChatOSAgentRuntime
@testable import ChatOSConnector
import ChatOSCore
import Foundation
import XCTest

extension NativeAgentPluginToolProviderTests {
    func checkCapabilityBroker(
        service: NativeLocalConnectorService,
        runContext: LocalAgentChatRunContext,
        installed: [NativeInstalledAgentPlugin],
        project: URL
    ) async throws {
        let broker = try await service.makeAgentCapabilityToolProvider(
            ownerUserID: "alice",
            runContext: runContext,
            projectContext: .init(
                projectID: "project-1",
                projectName: "Test",
                projectRoot: project.path
            ),
            executionPlan: .init(
                builtinCapabilities: [
                    .projectRead, .projectWrite, .terminal,
                ],
                plugins: [.init(
                    pluginID: "plugin-1",
                    componentKey: "test-mcp",
                    displayName: "test-agent-plugin",
                    pluginKey: "plugin-1",
                    releaseID: "release-1",
                    version: "1.0.0",
                    artifactSHA256: String(repeating: "a", count: 64)
                )]
            )
        )
        let brokerDefinitions = try await broker.definitions()
        XCTAssertEqual(
            Set(brokerDefinitions.map(\.name)),
            [
                "capability_search", "capability_describe", "capability_skill_activate",
                "capability_skill_read_resource", "capability_invoke",
            ]
        )
        let brokerCoverage = ToolSkillCoverageCatalog.product.audit(
            brokerDefinitions.map {
                .init(
                    providerID: $0.providerID,
                    toolName: $0.name,
                    skillBindingID: $0.skillBindingID
                )
            }
        )
        XCTAssertEqual(brokerCoverage.coveredTools, 5)
        XCTAssertTrue(brokerCoverage.isComplete)
        for relayOwnedName in ["agent_skill_activate", "agent_skill_read_resource"] {
            let rejected = try await broker.execute(.init(
                id: "relay-owned-\(relayOwnedName)",
                name: relayOwnedName,
                arguments: #"{"skill_ref":"plugin-skill:plugin_1:test-agent-plugin"}"#
            ))
            XCTAssertTrue(rejected.isError)
            XCTAssertTrue(rejected.content.contains("能力发现工具不可用"))
        }

        let search = try await broker.execute(.init(
            id: "search-1",
            name: "capability_search",
            arguments: #"{"query":"test"}"#
        ))
        XCTAssertTrue(search.content.contains("plugin_1"))
        XCTAssertTrue(search.content.contains("test-agent-plugin"))
        XCTAssertFalse(search.content.contains("plugin-1"))
        let repeatedSearch = try await broker.execute(.init(
            id: "search-repeat", name: "capability_search", arguments: #"{"query":" TEST "}"#
        ))
        let searchFields = try JSONDecoder().decode(
            NativeJSONValue.self, from: Data(repeatedSearch.content.utf8)
        ).jsonObject
        XCTAssertEqual(searchFields?["reused_from_call_id"], .string("search-1"))

        let guessedSkillActivation = try await broker.execute(.init(
            id: "activate-undisclosed-plugin-skill",
            name: "capability_skill_activate",
            arguments: #"{"skill_ref":"plugin-skill:plugin_1:test-agent-plugin"}"#
        ))
        XCTAssertTrue(
            guessedSkillActivation.isError,
            "A Plugin Skill ref must not be activatable until capability_describe disclosed it in this Run"
        )

        let description = try await broker.execute(.init(
            id: "describe-1",
            name: "capability_describe",
            arguments: #"{"plugin_option":"plugin_1"}"#
        ))
        XCTAssertTrue(description.content.contains("tool_1"))
        XCTAssertTrue(description.content.contains("local_echo"))
        XCTAssertTrue(description.content.contains("test-agent-plugin"))
        XCTAssertFalse(description.content.contains("project-1"))
        let repeatedDescription = try await broker.execute(.init(
            id: "describe-repeat", name: "capability_describe", arguments: #"{"plugin_option":"plugin_1"}"#
        ))
        let repeatedFields = try JSONDecoder().decode(
            NativeJSONValue.self, from: Data(repeatedDescription.content.utf8)
        ).jsonObject
        XCTAssertEqual(repeatedFields?["reused_from_call_id"], .string("describe-1"))

        let pluginDescription = try JSONDecoder().decode(
            NativeJSONValue.self,
            from: Data(description.content.utf8)
        ).jsonObject
        let pluginTools = try XCTUnwrap(pluginDescription?["tools"]?.jsonArray)
        XCTAssertEqual(repeatedFields?["tools"]?.jsonArray, pluginTools)
        let echoTool = try XCTUnwrap(pluginTools.first?.jsonObject)
        XCTAssertEqual(pluginDescription?["view"], .string("catalog"))
        XCTAssertNotNil(echoTool["input_schema"], "A bounded catalog should freeze small schemas in one call")
        XCTAssertNotNil(echoTool["schema_sha256"])
        XCTAssertEqual(pluginDescription?["provider_id"], .string("plugin:plugin-1:test-mcp"))
        XCTAssertEqual(pluginDescription?["binding_schema_version"], .number(1))
        let gate = try XCTUnwrap(echoTool["skill_gate"]?.jsonObject)
        XCTAssertEqual(gate["all_of"], .array([.string("plugin-skill:plugin_1:test-agent-plugin")]))
        XCTAssertEqual(gate["select_by_argument"]?.jsonObject?["pointer"], .string("/value"))
        XCTAssertEqual(gate["select_by_argument"]?.jsonObject?["map"]?.jsonObject?["hello"],
            .string("plugin-skill:plugin_1:test-agent-plugin"))
        let echoToolOption = try XCTUnwrap(echoTool["tool_option"]?.jsonString)
        XCTAssertNil(echoTool["required_skills"])
        XCTAssertEqual(
            echoTool["required_skill_refs"]?.jsonArray?.compactMap(\.jsonString),
            ["plugin-skill:plugin_1:test-agent-plugin"]
        )
        XCTAssertEqual(
            pluginDescription?["skills"]?.jsonArray?.first?.jsonObject?["skill_ref"]?.jsonString,
            "plugin-skill:plugin_1:test-agent-plugin"
        )

        let gatedPlugin = try await broker.execute(.init(
            id: "invoke-1",
            name: "capability_invoke",
            arguments: """
            {"plugin_option":"plugin_1","tool_option":"\(echoToolOption)","arguments":{"value":"hello"}}
            """
        ))
        XCTAssertTrue(gatedPlugin.isError)
        XCTAssertTrue(gatedPlugin.content.contains("test-agent-plugin"))

        let pluginActivation = try await broker.execute(.init(
            id: "activate-plugin-skill",
            name: "capability_skill_activate",
            arguments: #"{"skill_ref":"plugin-skill:plugin_1:test-agent-plugin"}"#
        ))
        XCTAssertFalse(pluginActivation.isError)
        XCTAssertTrue(pluginActivation.content.contains("Test Agent Plugin"))
        XCTAssertTrue(pluginActivation.content.contains("references/examples.md"))
        let pluginReference = try await broker.execute(.init(
            id: "read-plugin-reference",
            name: "capability_skill_read_resource",
            arguments: #"{"skill_ref":"plugin-skill:plugin_1:test-agent-plugin","relative_path":"references/examples.md","max_chars":12000}"#
        ))
        XCTAssertFalse(pluginReference.isError)
        XCTAssertTrue(pluginReference.content.contains("bounded value"))

        let invoked = try await broker.execute(.init(
            id: "invoke-2",
            name: "capability_invoke",
            arguments: """
            {"plugin_option":"plugin_1","tool_option":"\(echoToolOption)","arguments":{"value":"hello"}}
            """
        ))
        XCTAssertFalse(invoked.isError)
        XCTAssertTrue(invoked.content.contains("local-plugin-ok"))
        XCTAssertFalse(invoked.content.contains("project-1"))
        XCTAssertTrue(invoked.content.contains("[internal-project]"))
        let rejectedInvocation = try await broker.execute(.init(
            id: "invoke-rejected",
            name: "capability_invoke",
            arguments: """
            {"plugin_option":"plugin_1","tool_option":"\(echoToolOption)","arguments":{"value":"fail"}}
            """
        ))
        XCTAssertTrue(rejectedInvocation.isError)
        XCTAssertFalse(rejectedInvocation.madeProgress)
        XCTAssertTrue(rejectedInvocation.content.contains("requirements.users is invalid"))
        XCTAssertFalse(rejectedInvocation.content.contains("/Users/alice"))
        XCTAssertFalse(rejectedInvocation.content.contains("secret-value"))
        let recoveredInvocation = try await broker.execute(.init(
            id: "invoke-recovered",
            name: "capability_invoke",
            arguments: """
            {"plugin_option":"plugin_1","tool_option":"\(echoToolOption)","arguments":{"value":"hello again"}}
            """
        ))
        XCTAssertFalse(recoveredInvocation.isError)
        XCTAssertTrue(recoveredInvocation.content.contains("local-plugin-ok"))

        let expandedCatalog = try await broker.execute(.init(
            id: "invoke-expand-catalog",
            name: "capability_invoke",
            arguments: """
            {"plugin_option":"plugin_1","tool_option":"\(echoToolOption)","arguments":{"value":"expand"}}
            """
        ))
        XCTAssertFalse(expandedCatalog.isError)
        try await Task.sleep(for: .milliseconds(100))
        let staleAfterExpansion = try await broker.execute(.init(
            id: "invoke-stale-after-expansion",
            name: "capability_invoke",
            arguments: """
            {"plugin_option":"plugin_1","tool_option":"\(echoToolOption)","arguments":{"value":"hello"}}
            """
        ))
        XCTAssertTrue(staleAfterExpansion.isError)
        XCTAssertTrue(staleAfterExpansion.content.contains("查看"))

        let refreshedDescription = try await broker.execute(.init(
            id: "describe-expanded-catalog",
            name: "capability_describe",
            arguments: #"{"plugin_option":"plugin_1"}"#
        ))
        let refreshedObject = try JSONDecoder().decode(
            NativeJSONValue.self,
            from: Data(refreshedDescription.content.utf8)
        ).jsonObject
        let refreshedTools = try XCTUnwrap(refreshedObject?["tools"]?.jsonArray)
        let pageToolOption = try XCTUnwrap(refreshedTools.first {
            $0.jsonObject?["name"]?.jsonString == "page_create"
        }?.jsonObject?["tool_option"]?.jsonString)
        let pageCreated = try await broker.execute(.init(
            id: "invoke-new-page-tool",
            name: "capability_invoke",
            arguments: """
            {"plugin_option":"plugin_1","tool_option":"\(pageToolOption)","arguments":{}}
            """
        ))
        XCTAssertFalse(pageCreated.isError)
        XCTAssertTrue(pageCreated.content.contains("page-created"))

        let restoredContext = try LocalAgentChatRunContext(
            ownerUserID: "alice",
            projectID: "project-1",
            roomID: "room-1",
            agentID: "local-task-execution",
            deliveryID: "run-restored",
            triggerMessageID: "run-restored",
            rootMessageID: "run-restored",
            runID: "run-restored",
            hopCount: 0,
            lane: .executor
        )
        let restoredBroker = NativeAgentCapabilityToolProvider(
            service: service,
            ownerUserID: "alice",
            runContext: restoredContext,
            projectContext: .init(
                projectID: "project-1",
                projectName: "Test",
                projectRoot: project.path
            ),
            resolvedProject: try await service.resolveProjectPath(project.path),
            builtinCapabilities: [],
            installedPlugins: installed,
            fallbackToSelectedOptions: true,
            preactivatedSkillRefs: ["plugin-skill:plugin_1:test-agent-plugin"]
        )
        let restoredDescription = try await restoredBroker.execute(.init(
            id: "describe-restored",
            name: "capability_describe",
            arguments: #"{"plugin_option":"plugin_1","tool_option":"tool_1"}"#
        ))
        let restoredDescriptionObject = try JSONDecoder().decode(
            NativeJSONValue.self,
            from: Data(restoredDescription.content.utf8)
        ).jsonObject
        let restoredToolOption = try XCTUnwrap(
            restoredDescriptionObject?["tools"]?.jsonArray?.first?.jsonObject?["tool_option"]?.jsonString
        )
        let restoredInvocation = try await restoredBroker.execute(.init(
            id: "invoke-restored",
            name: "capability_invoke",
            arguments: """
            {"plugin_option":"plugin_1","tool_option":"\(restoredToolOption)","arguments":{"value":"restored"}}
            """
        ))
        XCTAssertFalse(restoredInvocation.isError)
        XCTAssertTrue(restoredInvocation.content.contains("local-plugin-ok"))

        let builtinDescription = try await broker.execute(.init(
            id: "describe-builtin",
            name: "capability_describe",
            arguments: #"{"plugin_option":"builtin_1"}"#
        ))
        let builtinObject = try JSONDecoder().decode(
            NativeJSONValue.self,
            from: Data(builtinDescription.content.utf8)
        ).jsonObject
        XCTAssertEqual(builtinObject?["view"], .string("catalog"))
        let builtinTools = try await readCapabilityTestDefinitions(broker, pluginOption: "builtin_1")
        let processList = try XCTUnwrap(builtinTools.first {
            $0.jsonObject?["name"]?.jsonString == "process_list"
        }?.jsonObject)
        let processListOption = try XCTUnwrap(processList["tool_option"]?.jsonString)
        XCTAssertNil(processList["required_skills"])
        XCTAssertEqual(
            processList["required_skill_refs"]?.jsonArray?.compactMap(\.jsonString),
            [
                "product-skill:chatos-terminal",
                "product-skill:chatos-terminal-process-observation",
            ]
        )
        let listDirectory = try XCTUnwrap(builtinTools.first {
            $0.jsonObject?["name"]?.jsonString == "list_dir"
        }?.jsonObject)
        XCTAssertNil(listDirectory["required_skills"])
        XCTAssertNil(builtinTools.first {
            $0.jsonObject?["name"]?.jsonString == "skill_activate"
        })
        XCTAssertNil(builtinTools.first {
            $0.jsonObject?["name"]?.jsonString == "requirement_survey_get"
        })

        let gated = try await broker.execute(.init(
            id: "invoke-gated",
            name: "capability_invoke",
            arguments: """
            {"plugin_option":"builtin_1","tool_option":"\(processListOption)","arguments":{}}
            """
        ))
        XCTAssertTrue(gated.isError)
        XCTAssertTrue(gated.content.contains("chatos-terminal"))

        let ambiguousActivation = try await broker.execute(.init(
            id: "activate-terminal-ambiguous",
            name: "capability_skill_activate",
            arguments: #"{"skill_ref":"product-skill:chatos-terminal","skill_refs":["product-skill:chatos-terminal-process-observation"]}"#
        ))
        XCTAssertTrue(ambiguousActivation.isError)
        XCTAssertTrue(ambiguousActivation.content.contains("必须且只能提供一个"))

        let duplicateActivation = try await broker.execute(.init(
            id: "activate-terminal-duplicate",
            name: "capability_skill_activate",
            arguments: #"{"skill_refs":["product-skill:chatos-terminal","product-skill:chatos-terminal"]}"#
        ))
        XCTAssertTrue(duplicateActivation.isError)
        XCTAssertTrue(duplicateActivation.content.contains("不能重复"))

        let stillGated = try await broker.execute(.init(
            id: "invoke-still-gated",
            name: "capability_invoke",
            arguments: """
            {"plugin_option":"builtin_1","tool_option":"\(processListOption)","arguments":{}}
            """
        ))
        XCTAssertTrue(stillGated.isError)
        XCTAssertTrue(stillGated.content.contains("chatos-terminal"))

        let activatedTerminalSkills = try await broker.execute(.init(
            id: "activate-terminal-skills",
            name: "capability_skill_activate",
            arguments: #"{"skill_refs":["product-skill:chatos-terminal","product-skill:chatos-terminal-process-observation"]}"#
        ))
        XCTAssertFalse(activatedTerminalSkills.isError)
        let activatedTerminalObject = try JSONDecoder().decode(
            NativeJSONValue.self,
            from: Data(activatedTerminalSkills.content.utf8)
        ).jsonObject
        XCTAssertEqual(activatedTerminalObject?["skills"]?.jsonArray?.count, 2)
        XCTAssertTrue(activatedTerminalSkills.content.contains("chatos-terminal"))
        XCTAssertTrue(activatedTerminalSkills.content.contains("chatos-terminal-process-observation"))

        let reference = try await broker.execute(.init(
            id: "read-terminal-reference",
            name: "capability_skill_read_resource",
            arguments: #"{"skill_ref":"product-skill:chatos-terminal-process-observation","relative_path":"references/scenarios.md","max_chars":2000}"#
        ))
        XCTAssertFalse(reference.isError)
        XCTAssertTrue(reference.content.contains("Background build"))

        let observed = try await broker.execute(.init(
            id: "invoke-observed",
            name: "capability_invoke",
            arguments: """
            {"plugin_option":"builtin_1","tool_option":"\(processListOption)","arguments":{}}
            """
        ))
        XCTAssertFalse(observed.isError)
        XCTAssertTrue(observed.content.contains("process_count"))
    }
}
