import ChatOSAgentRuntime
@testable import ChatOSConnector
import ChatOSCore
import Foundation
import XCTest

extension NativeAgentPluginToolProviderTests {
    func checkUnavailableReleases(
        service: NativeLocalConnectorService,
        project: URL,
        selectionID: String
    ) async throws {
        let staleReleaseSnapshot = NativeLocalAgentTaskPluginReleaseSnapshot(
            pluginKey: "plugin-1",
            componentKey: "test-mcp",
            pluginID: "plugin-1",
            releaseID: "stale-release",
            version: "1.0.0",
            artifactSHA256: String(repeating: "a", count: 64)
        )
        let staleBroker = try await service.makeTaskExecutionCapabilityToolProvider(
            ownerUserID: "alice",
            runID: "task-run-stale-release",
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
            pluginReleaseSnapshots: [selectionID: staleReleaseSnapshot]
        )
        let staleBuiltinSearch = try await staleBroker.execute(.init(
            id: "stale-builtin-search",
            name: "capability_search",
            arguments: #"{"query":"文件"}"#
        ))
        XCTAssertFalse(staleBuiltinSearch.isError)
        XCTAssertTrue(staleBuiltinSearch.content.contains("builtin_1"))
        let stalePluginSearch = try await staleBroker.execute(.init(
            id: "stale-plugin-search",
            name: "capability_search",
            arguments: #"{"query":"plugin-1"}"#
        ))
        XCTAssertTrue(stalePluginSearch.content.contains("plugin_1"))
        XCTAssertTrue(stalePluginSearch.content.contains("Plugin Release 已变更"))
        let stalePluginDescription = try await staleBroker.execute(.init(
            id: "stale-plugin-description",
            name: "capability_describe",
            arguments: #"{"plugin_option":"plugin_1"}"#
        ))
        XCTAssertTrue(stalePluginDescription.isError)
        XCTAssertTrue(stalePluginDescription.content.contains("replan_required"))

        let missingSelectionID = NativeLocalAgentTaskToolAuthorization.pluginSelectionID(
            pluginKey: "removed-plugin",
            componentKey: "removed-mcp"
        )
        let missingReleaseSnapshot = NativeLocalAgentTaskPluginReleaseSnapshot(
            pluginKey: "removed-plugin",
            componentKey: "removed-mcp",
            pluginID: "removed-plugin-id",
            releaseID: "removed-release",
            version: "1.0.0",
            artifactSHA256: String(repeating: "b", count: 64)
        )
        let missingPluginBroker = try await service.makeTaskExecutionCapabilityToolProvider(
            ownerUserID: "alice",
            runID: "task-run-removed-plugin",
            conversationID: "conversation-1",
            projectContext: .init(
                projectID: "project-1",
                projectName: "Test",
                projectRoot: project.path
            ),
            executionRootURL: project,
            workspaceScopeID: "workspace-1",
            builtinCapabilities: [.projectRead],
            pluginSelectionIDs: [missingSelectionID],
            pluginReleaseSnapshots: [missingSelectionID: missingReleaseSnapshot]
        )
        let missingPluginSearch = try await missingPluginBroker.execute(.init(
            id: "missing-plugin-search",
            name: "capability_search",
            arguments: #"{"query":"removed-plugin"}"#
        ))
        XCTAssertFalse(missingPluginSearch.isError)
        XCTAssertTrue(missingPluginSearch.content.contains("已卸载或停用"))
        let missingBuiltinSearch = try await missingPluginBroker.execute(.init(
            id: "missing-plugin-builtin-search",
            name: "capability_search",
            arguments: #"{"query":"文件"}"#
        ))
        XCTAssertFalse(missingBuiltinSearch.isError)
        XCTAssertTrue(missingBuiltinSearch.content.contains("builtin_1"))

        let stalePlatformExecutor = NativeLocalAgentPluginToolExecutor(connector: service)
        let stalePlatformContext = NativeLocalAgentTaskExecutionContext(
            conversationID: "conversation-1",
            projectID: "project-1",
            applicationContext: .init(
                projectID: "project-1",
                projectName: "Test",
                projectRoot: project.path
            ),
            resolvedPath: try await service.resolveProjectPath(project.path),
            executionRootURL: project,
            workspaceScopeID: "workspace-1",
            toolAuthorization: .init(
                requiresExecution: true,
                enabledBuiltinKinds: ["CodeMaintainerRead"],
                pluginSelectionIDs: [selectionID],
                pluginReleaseSnapshots: [selectionID: staleReleaseSnapshot]
            )
        )
        let stalePlatformSearch = try await stalePlatformExecutor.execute(
            ownerUserID: "alice",
            invocation: platformInvocation(
                runID: "task-run-stale-release",
                name: "capability_search",
                arguments: .object(["query": .string("文件")])
            ),
            context: stalePlatformContext,
            arguments: ["query": .string("文件")]
        )
        XCTAssertEqual(stalePlatformSearch.jsonObject?["is_error"]?.jsonBool, false)
        XCTAssertTrue(
            stalePlatformSearch.jsonObject?["content"]?.canonicalJSONString
                .contains("builtin_1") == true
        )
        let stalePlatformActivation = try await stalePlatformExecutor.execute(
            ownerUserID: "alice",
            invocation: platformInvocation(
                runID: "task-run-stale-release",
                name: "agent_skill_activate",
                arguments: .object([
                    "skill_refs": .array([
                        .string("product-skill:chatos-project-files"),
                        .string("product-skill:chatos-project-read"),
                    ]),
                ])
            ),
            context: stalePlatformContext,
            arguments: [
                "skill_refs": .array([
                    .string("product-skill:chatos-project-files"),
                    .string("product-skill:chatos-project-read"),
                ]),
            ]
        )
        XCTAssertEqual(stalePlatformActivation.jsonObject?["is_error"]?.jsonBool, false)
        let stalePluginInvocation = try await stalePlatformExecutor.execute(
            ownerUserID: "alice",
            invocation: platformInvocation(
                runID: "task-run-stale-release",
                name: "capability_invoke",
                arguments: .object([
                    "plugin_option": .string("plugin_1"),
                    "tool_option": .string("tool_1"),
                    "arguments": .object([:]),
                ])
            ),
            context: stalePlatformContext,
            arguments: [
                "plugin_option": .string("plugin_1"),
                "tool_option": .string("tool_1"),
                "arguments": .object([:]),
            ]
        )
        XCTAssertEqual(stalePluginInvocation.jsonObject?["is_error"]?.jsonBool, true)
        XCTAssertTrue(
            stalePluginInvocation.jsonObject?["content"]?.canonicalJSONString
                .contains("replan_required") == true
        )
        await stalePlatformExecutor.reset()
    }
}
