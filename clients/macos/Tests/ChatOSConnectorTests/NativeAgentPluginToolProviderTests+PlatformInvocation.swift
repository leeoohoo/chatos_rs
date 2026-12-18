import ChatOSAgentRuntime
@testable import ChatOSConnector
import ChatOSCore
import Foundation
import XCTest

extension NativeAgentPluginToolProviderTests {
    func checkPlatformInvocation(
        service: NativeLocalConnectorService,
        project: URL,
        selectionID: String,
        releaseSnapshot: NativeLocalAgentTaskPluginReleaseSnapshot,
        root: URL
    ) async throws {
        let contactRoot = root.appendingPathComponent("contact-workspace", isDirectory: true)
        try FileManager.default.createDirectory(
            at: contactRoot,
            withIntermediateDirectories: true
        )
        let contactBroker = try await service.makeTaskExecutionCapabilityToolProvider(
            ownerUserID: "alice",
            runID: "contact-task-run-1",
            conversationID: "contact-conversation-1",
            projectContext: .device,
            executionRootURL: contactRoot,
            workspaceScopeID: "contact:contact-conversation-1",
            pluginSelectionIDs: [selectionID],
            pluginReleaseSnapshots: [selectionID: releaseSnapshot]
        )
        let contactSearch = try await contactBroker.execute(.init(
            id: "contact-task-search-1",
            name: "capability_search",
            arguments: #"{"query":"test"}"#
        ))
        XCTAssertFalse(contactSearch.isError)
        XCTAssertTrue(contactSearch.content.contains("plugin_1"))
        XCTAssertFalse(contactSearch.content.contains("builtin_1"))

        let platformExecutor = NativeLocalAgentPluginToolExecutor(
            connector: service,
            idleExpiration: .milliseconds(50)
        )
        let platformContext = NativeLocalAgentTaskExecutionContext(
            conversationID: "conversation-2",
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
                enabledBuiltinKinds: [],
                pluginSelectionIDs: [selectionID],
                pluginReleaseSnapshots: [selectionID: releaseSnapshot]
            )
        )
        let platformSearch = try await platformExecutor.execute(
            ownerUserID: "alice",
            invocation: platformInvocation(
                runID: "task-run-2",
                name: "capability_search",
                arguments: .object(["query": .string("test")])
            ),
            context: platformContext,
            arguments: ["query": .string("test")]
        )
        XCTAssertEqual(platformSearch.jsonObject?["is_error"]?.jsonBool, false)
        XCTAssertTrue(
            platformSearch.jsonObject?["content"]?.jsonObject?["matches"]?
                .jsonArray?.first?.jsonObject?["plugin_option"]?.jsonString == "plugin_1"
        )
        let platformDescribe = try await platformExecutor.execute(
            ownerUserID: "alice",
            invocation: platformInvocation(
                runID: "task-run-2",
                name: "capability_describe",
                arguments: .object(["plugin_option": .string("plugin_1"), "tool_option": .string("tool_1")])
            ),
            context: platformContext,
            arguments: ["plugin_option": .string("plugin_1"), "tool_option": .string("tool_1")]
        )
        XCTAssertEqual(platformDescribe.jsonObject?["is_error"]?.jsonBool, false)
        let platformActivation = try await platformExecutor.execute(
            ownerUserID: "alice",
            invocation: platformInvocation(
                runID: "task-run-2",
                name: "agent_skill_activate",
                arguments: .object([
                    "skill_ref": .string("plugin-skill:plugin_1:test-agent-plugin"),
                ])
            ),
            context: platformContext,
            arguments: [
                "skill_ref": .string("plugin-skill:plugin_1:test-agent-plugin"),
            ]
        )
        XCTAssertEqual(platformActivation.jsonObject?["is_error"]?.jsonBool, false)
        let slowInvocation = try await platformExecutor.execute(
            ownerUserID: "alice",
            invocation: platformInvocation(
                runID: "task-run-2",
                name: "capability_invoke",
                arguments: .object([
                    "plugin_option": .string("plugin_1"),
                    "tool_option": .string("tool_1"),
                    "arguments": .object(["value": .string("slow")]),
                ])
            ),
            context: platformContext,
            arguments: [
                "plugin_option": .string("plugin_1"),
                "tool_option": .string("tool_1"),
                "arguments": .object(["value": .string("slow")]),
            ]
        )
        XCTAssertEqual(slowInvocation.jsonObject?["is_error"]?.jsonBool, false)
        XCTAssertTrue(
            slowInvocation.jsonObject?["content"]?.canonicalJSONString
                .contains("local-plugin-ok") == true,
            "An active plugin call must outlive the idle-session timeout"
        )
        await platformExecutor.reset()

        let contactContext = NativeLocalAgentTaskExecutionContext(
            conversationID: "contact-conversation-1",
            projectID: nil,
            applicationContext: .device,
            resolvedPath: nil,
            executionRootURL: contactRoot,
            workspaceScopeID: "contact:contact-conversation-1",
            toolAuthorization: .init(
                requiresExecution: true,
                enabledBuiltinKinds: [],
                pluginSelectionIDs: []
            )
        )
        XCTAssertThrowsError(try contactContext.requireProject()) { error in
            XCTAssertEqual(
                error as? NativeLocalAgentPlatformToolError,
                .projectUnavailable
            )
        }
    }
}
