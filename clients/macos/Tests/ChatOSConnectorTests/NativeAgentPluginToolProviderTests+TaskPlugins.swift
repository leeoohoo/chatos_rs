import ChatOSAgentRuntime
@testable import ChatOSConnector
import ChatOSCore
import Foundation
import XCTest

extension NativeAgentPluginToolProviderTests {
    func checkTaskPlugins(
        service: NativeLocalConnectorService,
        project: URL,
        selectionID: String,
        releaseSnapshot: NativeLocalAgentTaskPluginReleaseSnapshot,
        skillMarkdown: String,
        projectOutput: URL
    ) async throws {
        // Deliberately omit plugins from the task and resolve a real installed tool in-flight.
        let installed = try await service.installedAgentPlugins(ownerUserID: "alice")
        let scope = AgentTaskToolScope(defaults: [], allowlist: [releaseSnapshot.pluginID])
        let live = scope.catalog(installed)
        let plugin = try XCTUnwrap(live.first(where: { $0.componentKey == releaseSnapshot.componentKey }))
        let token = AgentTaskToolScope.option(for: plugin, run: "adaptive")
        XCTAssertNotEqual(token, AgentTaskToolScope.option(for: plugin, run: "other"))
        XCTAssertTrue(AgentTaskToolScope(defaults: ["other"], allowlist: []).catalog(live).isEmpty)
        let adaptive = try await service.makeTaskExecutionCapabilityToolProvider(
            ownerUserID: "alice", runID: "adaptive", conversationID: "conversation-1",
            projectContext: .init(projectID: "project-1", projectName: "Test", projectRoot: project.path),
            executionRootURL: project, workspaceScopeID: "workspace-1", builtinCapabilities: [.projectRead],
            agentCatalog: live, pluginSelectionIDs: []
        )
        let exactRead = try await adaptive.execute(.init(
            id: "exact-read", name: "capability_search", arguments: #"{"query":"read_file_range"}"#
        ))
        XCTAssertTrue(exactRead.content.contains("read_file_range"), exactRead.content)
        XCTAssertTrue(exactRead.content.contains("product-skill:chatos-project-read"))
        XCTAssertFalse(exactRead.content.contains(token))
        let unselected = try await adaptive.execute(.init(
            id: "unselected-write", name: "capability_search", arguments: #"{"query":"stage_edit_batch"}"#
        ))
        XCTAssertFalse(unselected.content.contains("builtin_1"))
        XCTAssertFalse(unselected.content.contains(token))
        XCTAssertFalse(unselected.content.contains("stage_edit_batch"))
        let command = "remote_connection_controller_run_command"
        let executor = try await service.makeTaskExecutionCapabilityToolProvider(
            ownerUserID: "alice", runID: "direct-search", conversationID: "conversation-1",
            projectContext: .init(projectID: "project-1", projectName: "Test", projectRoot: project.path),
            executionRootURL: project, workspaceScopeID: "workspace-1",
            builtinCapabilities: [.projectRead, .projectWrite, .terminal],
            remoteTools: [command], agentCatalog: live, pluginSelectionIDs: []
        )
        for name in ["stage_edit_batch", "execute_command", command] {
            let found = try await executor.execute(.init(
                id: name, name: "capability_search", arguments: #"{"query":"\#(name)"}"#
            ))
            let response = try JSONDecoder().decode(NativeJSONValue.self, from: Data(found.content.utf8))
            let results = try XCTUnwrap(response.jsonObject?["direct_tools"]?.jsonArray)
            XCTAssertEqual(results.compactMap { $0.jsonObject?["name"]?.jsonString }, [name])
            let refs = try XCTUnwrap(results.first?.jsonObject?["required_skill_refs"]?.jsonArray)
            XCTAssertEqual(refs.isEmpty, name == command)
            XCTAssertFalse(found.content.contains("test-agent-plugin"))
            if !refs.isEmpty {
                let arguments = try JSONEncoder().encode(["skill_refs": refs])
                let activated = try await executor.execute(.init(
                    id: "activate-" + name, name: "agent_skill_activate",
                    arguments: String(decoding: arguments, as: UTF8.self)
                ))
                XCTAssertFalse(activated.isError, activated.content)
            }
        }
        let calls = [
            ("capability_search", #"{"query":"test"}"#),
            ("capability_describe", #"{"plugin_option":"\#(token)","tool_option":"tool_1"}"#),
            ("agent_skill_activate", #"{"skill_ref":"plugin-skill:\#(token):test-agent-plugin"}"#),
            ("capability_invoke", #"{"plugin_option":"\#(token)","tool_option":"tool_1","arguments":{"value":"task"}}"#)
        ]
        for (name, args) in calls {
            let response = try await adaptive.execute(.init(id: name, name: name, arguments: args))
            XCTAssertFalse(response.isError, response.content)
            if name == "capability_search" { XCTAssertTrue(response.content.contains(token)) }
            if name == "capability_invoke" { XCTAssertTrue(response.content.contains("original-project-input")) }
        }
        await service.cancelAgentPluginTools(runID: "adaptive")
        let taskBroker = try await service.makeTaskExecutionCapabilityToolProvider(
            ownerUserID: "alice",
            runID: "task-run-1",
            conversationID: "conversation-1",
            projectContext: .init(
                projectID: "project-1",
                projectName: "Test",
                projectRoot: project.path
            ),
            executionRootURL: project,
            workspaceScopeID: "workspace-1",
            builtinCapabilities: [.projectRead],
            pluginSelectionIDs: [selectionID],
            pluginReleaseSnapshots: [
                selectionID: releaseSnapshot,
            ]
        )
        let taskSearch = try await taskBroker.execute(.init(
            id: "task-search-1",
            name: "capability_search",
            arguments: #"{"query":"test"}"#
        ))
        XCTAssertTrue(taskSearch.content.contains("plugin_1"))
        XCTAssertFalse(taskSearch.content.contains("builtin_1"))
        let taskBuiltinSearch = try await taskBroker.execute(.init(
            id: "task-search-builtin",
            name: "capability_search",
            arguments: #"{"query":"文件"}"#
        ))
        XCTAssertFalse(taskBuiltinSearch.isError)
        XCTAssertTrue(taskBuiltinSearch.content.contains("builtin_1"))
        let taskBuiltinDescription = try await taskBroker.execute(.init(
            id: "task-describe-builtin",
            name: "capability_describe",
            arguments: #"{"plugin_option":"builtin_1"}"#
        ))
        let taskBuiltinDescriptionObject = try JSONDecoder().decode(
            NativeJSONValue.self,
            from: Data(taskBuiltinDescription.content.utf8)
        ).jsonObject
        let taskBuiltinSkillRefs = Set(
            taskBuiltinDescriptionObject?["tools"]?.jsonArray?.flatMap { tool in
                tool.jsonObject?["required_skill_refs"]?.jsonArray?.compactMap(\.jsonString) ?? []
            } ?? []
        )
        XCTAssertTrue(taskBuiltinSkillRefs.contains("product-skill:chatos-project-files"))
        XCTAssertTrue(taskBuiltinSkillRefs.contains("product-skill:chatos-project-read"))
        for skillRef in taskBuiltinSkillRefs.sorted() {
            let activation = try await taskBroker.execute(.init(
                id: "task-activate-\(skillRef)",
                name: "agent_skill_activate",
                arguments: """
                {"skill_ref":"\(skillRef)"}
                """
            ))
            XCTAssertFalse(activation.isError)
        }
        let translatedTaskSearch = try await taskBroker.execute(.init(
            id: "task-search-translated",
            name: "capability_search",
            arguments: #"{"query":"图表 架构图 导出"}"#
        ))
        XCTAssertFalse(translatedTaskSearch.isError)
        XCTAssertTrue(translatedTaskSearch.content.contains("plugin_1"))
        XCTAssertTrue(translatedTaskSearch.content.contains("test-agent-plugin"))
        XCTAssertFalse(translatedTaskSearch.content.contains("plugin-1"))
        let taskDescription = try await taskBroker.execute(.init(
            id: "task-describe-1",
            name: "capability_describe",
            arguments: #"{"plugin_option":"plugin_1","tool_option":"tool_1"}"#
        ))
        let taskDescriptionObject = try JSONDecoder().decode(
            NativeJSONValue.self,
            from: Data(taskDescription.content.utf8)
        ).jsonObject
        let taskTool = try XCTUnwrap(
            taskDescriptionObject?["tools"]?.jsonArray?.first?.jsonObject
        )
        let taskToolOption = try XCTUnwrap(taskTool["tool_option"]?.jsonString)
        let taskActivation = try await taskBroker.execute(.init(
            id: "task-activate-1",
            name: "agent_skill_activate",
            arguments: #"{"skill_ref":"plugin-skill:plugin_1:test-agent-plugin"}"#
        ))
        XCTAssertFalse(taskActivation.isError)
        let activationObject = try JSONDecoder().decode(
            NativeJSONValue.self, from: Data(taskActivation.content.utf8)
        ).jsonObject
        XCTAssertEqual(activationObject?["instructions"]?.jsonString, skillMarkdown.trimmingCharacters(in: .whitespacesAndNewlines))
        XCTAssertNil(activationObject?["host_skill_protocol"])
        let taskInvocation = try await taskBroker.execute(.init(
            id: "task-invoke-1",
            name: "capability_invoke",
            arguments: """
            {"plugin_option":"plugin_1","tool_option":"\(taskToolOption)","arguments":{"value":"task"}}
            """
        ))
        XCTAssertFalse(taskInvocation.isError)
        XCTAssertTrue(taskInvocation.content.contains("original-project-input read-only artifact"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: projectOutput.path))

        let writeTaskBroker = try await service.makeTaskExecutionCapabilityToolProvider(
            ownerUserID: "alice",
            runID: "task-run-with-project-write",
            conversationID: "conversation-1",
            projectContext: .init(projectID: "project-1", projectName: "Test", projectRoot: project.path),
            executionRootURL: project,
            workspaceScopeID: "workspace-1",
            builtinCapabilities: [.projectWrite],
            pluginSelectionIDs: [selectionID],
            pluginReleaseSnapshots: [selectionID: releaseSnapshot]
        )
        let writeDescription = try await writeTaskBroker.execute(.init(
            id: "write-task-describe",
            name: "capability_describe",
            arguments: #"{"plugin_option":"plugin_1","tool_option":"tool_1"}"#
        ))
        XCTAssertFalse(writeDescription.isError)
        let writeActivation = try await writeTaskBroker.execute(.init(
            id: "write-task-activate",
            name: "agent_skill_activate",
            arguments: #"{"skill_ref":"plugin-skill:plugin_1:test-agent-plugin"}"#
        ))
        XCTAssertFalse(writeActivation.isError)
        let writeInvocation = try await writeTaskBroker.execute(.init(
            id: "write-task-invoke",
            name: "capability_invoke",
            arguments: #"{"plugin_option":"plugin_1","tool_option":"tool_1","arguments":{"value":"task"}}"#
        ))
        XCTAssertFalse(writeInvocation.isError)
        XCTAssertTrue(writeInvocation.content.contains("original-project-input write artifact"))
        XCTAssertEqual(try String(contentsOf: projectOutput, encoding: .utf8), "plugin-write")
        await service.cancelAgentPluginTools(runID: "task-run-with-project-write")

        let restoredDisclosure = LocalRunCapabilityDisclosure(
            pluginOption: "plugin_1",
            toolOption: taskToolOption,
            providerID: try XCTUnwrap(taskDescriptionObject?["provider_id"]?.jsonString),
            schemaSHA256: try XCTUnwrap(taskTool["schema_sha256"]?.jsonString)
        )
        let rebuiltTaskBroker = try await service.makeTaskExecutionCapabilityToolProvider(
            ownerUserID: "alice",
            runID: "task-run-1",
            conversationID: "conversation-1",
            projectContext: .init(
                projectID: "project-1", projectName: "Test", projectRoot: project.path
            ),
            executionRootURL: project,
            workspaceScopeID: "workspace-1",
            builtinCapabilities: [.projectRead],
            pluginSelectionIDs: [selectionID],
            pluginReleaseSnapshots: [selectionID: releaseSnapshot],
            preactivatedSkillRefs: ["plugin-skill:plugin_1:test-agent-plugin"],
            restoredCapabilityDisclosures: [restoredDisclosure]
        )
        let rebuiltTaskInvocation = try await rebuiltTaskBroker.execute(.init(
            id: "task-invoke-restored",
            name: "capability_invoke",
            arguments: """
            {"plugin_option":"plugin_1","tool_option":"\(taskToolOption)","arguments":{"value":"restored"}}
            """
        ))
        XCTAssertFalse(rebuiltTaskInvocation.isError)
        XCTAssertTrue(rebuiltTaskInvocation.content.contains("local-plugin-ok"))

        let staleTaskBroker = try await service.makeTaskExecutionCapabilityToolProvider(
            ownerUserID: "alice",
            runID: "task-run-1",
            conversationID: "conversation-1",
            projectContext: .init(
                projectID: "project-1", projectName: "Test", projectRoot: project.path
            ),
            executionRootURL: project,
            workspaceScopeID: "workspace-1",
            builtinCapabilities: [.projectRead],
            pluginSelectionIDs: [selectionID],
            pluginReleaseSnapshots: [selectionID: releaseSnapshot],
            preactivatedSkillRefs: ["plugin-skill:plugin_1:test-agent-plugin"],
            restoredCapabilityDisclosures: [.init(
                pluginOption: restoredDisclosure.pluginOption,
                toolOption: restoredDisclosure.toolOption,
                providerID: restoredDisclosure.providerID,
                schemaSHA256: String(repeating: "0", count: 64)
            )]
        )
        let staleInvocation = try await staleTaskBroker.execute(.init(
            id: "task-invoke-stale",
            name: "capability_invoke",
            arguments: """
            {"plugin_option":"plugin_1","tool_option":"\(taskToolOption)","arguments":{"value":"stale"}}
            """
        ))
        XCTAssertTrue(staleInvocation.isError)
        XCTAssertTrue(staleInvocation.content.contains("capability_describe"))
    }
}
