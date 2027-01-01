import ChatOSAgentRuntime
@testable import ChatOSConnector
import ChatOSCore
import Foundation
import XCTest

final class NativeAgentPluginToolProviderTests: XCTestCase {
    func testArtifactProcessingFailurePreservesReplyWithoutLeakingOrEncouragingReplay() throws {
        for failed in [true, false] {
            let result = NativeAgentPluginToolProvider.resultProcessingFailure(.object([
                "isError": .bool(failed), "content": .string("private path and data"),
            ]))
            XCTAssertTrue(result.isError)
            XCTAssertFalse(result.content.contains("private path"))
            let detail = try JSONDecoder().decode(NativeJSONValue.self, from: Data(result.content.utf8)).jsonObject
            XCTAssertEqual(detail?["plugin_replied"], .bool(true))
            XCTAssertEqual(detail?["plugin_reported_error"], .bool(failed))
            XCTAssertEqual(detail?["automatic_retry_safe"], .bool(false))
        }
    }

    func testSharedPluginDisplayNameUsesDistinctComponentQualifiers() {
        let components = ["solution-authoring-mcp", "solution-executor-mcp"]

        XCTAssertEqual(
            NativeLocalConnectorService.agentPluginComponentQualifier(
                components[0],
                among: components
            ),
            "Authoring"
        )
        XCTAssertEqual(
            NativeLocalConnectorService.agentPluginComponentQualifier(
                components[1],
                among: components
            ),
            "Executor"
        )
    }

    func testProgressivePluginCatalogAcceptsREAToolCountWithinBound() throws {
        let tools: [NativeJSONValue] = (1...207).map { index in
            .object([
                "name": .string("rea_tool_\(index)"),
                "description": .string("REA tool \(index)"),
                "inputSchema": .object(["type": .string("object")]),
            ])
        }

        let validated = try NativeLocalConnectorService.validatedAgentPluginTools(tools)

        XCTAssertEqual(validated.count, 207)
        XCTAssertEqual(NativeLocalConnectorService.maximumAgentPluginToolCount, 512)
    }

    func testProgressivePluginCatalogStillRejectsUnboundedToolInventory() {
        let tools: [NativeJSONValue] = (1...513).map { index in
            .object([
                "name": .string("tool_\(index)"),
                "inputSchema": .object(["type": .string("object")]),
            ])
        }

        XCTAssertThrowsError(
            try NativeLocalConnectorService.validatedAgentPluginTools(tools)
        )
    }

    func testInstalledPluginCatalogExcludesUntrustedInstallations() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("agent-plugin-integrity-\(UUID().uuidString)")
        let installation = root.appendingPathComponent("plugin", isDirectory: true)
        try FileManager.default.createDirectory(at: installation, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let manifestURL = installation.appendingPathComponent("chatos.plugin.json")
        try Data(#"{"schemaVersion":3,"name":"test-agent-plugin","version":"1.0.0","description":"test","mcpServers":{"test":{"type":"stdio","bin":"test","args":[]}},"permissions":[]}"#.utf8)
            .write(to: manifestURL)

        let stateURL = root.appendingPathComponent("connector-state.json")
        var state = NativeConnectorPersistentState.empty
        state.user = .init(id: "alice", username: "alice", displayName: nil, role: "user")
        state.deviceID = "device-1"
        state.installedPluginIDs = ["plugin-1"]
        state.installedPluginRecords = [
            "plugin-1": .init(
                pluginID: "plugin-1",
                releaseID: "release-1",
                version: "1.0.0",
                artifactSHA256: String(repeating: "a", count: 64),
                installationPath: installation.path,
                installedAt: "2026-10-07T00:00:00Z"
            ),
        ]
        try JSONEncoder().encode(state).write(to: stateURL)

        var service = try NativeLocalConnectorService(
            configuration: .init(
                gatewayBaseURL: URL(string: "http://127.0.0.1:1")!,
                stateURL: stateURL
            ),
            ticketProvider: AgentPluginTestTicketProvider()
        )
        var installed = try await service.installedAgentPlugins(ownerUserID: "alice")
        XCTAssertTrue(installed.isEmpty, "Legacy installs without trusted hashes must be hidden")

        state.installedPluginRecords?["plugin-1"]?.packageFileSHA256 =
            try NativePluginInstallationIntegrity.snapshot(
                installationURL: installation,
                maximumFiles: 100,
                maximumBytes: 1_024 * 1_024
            )
        try Data("\n".utf8).write(to: manifestURL, options: .atomic)
        try JSONEncoder().encode(state).write(to: stateURL, options: .atomic)
        service = try NativeLocalConnectorService(
            configuration: .init(
                gatewayBaseURL: URL(string: "http://127.0.0.1:1")!,
                stateURL: stateURL
            ),
            ticketProvider: AgentPluginTestTicketProvider()
        )
        installed = try await service.installedAgentPlugins(ownerUserID: "alice")
        XCTAssertTrue(installed.isEmpty, "Modified installs must be hidden from task planning")
    }

    func testInstalledPluginRunsDirectlyWithoutRelayRequest() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("agent-plugin-provider-\(UUID().uuidString)")
        let installation = root.appendingPathComponent("plugin", isDirectory: true)
        let bin = installation.appendingPathComponent("bin", isDirectory: true)
        let skill = installation.appendingPathComponent(
            "skills/test-agent-plugin",
            isDirectory: true
        )
        let references = skill.appendingPathComponent("references", isDirectory: true)
        let project = root.appendingPathComponent("project", isDirectory: true)
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: references, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let projectInput = project.appendingPathComponent("plugin-input.txt")
        let projectOutput = project.appendingPathComponent("plugin-output.txt")
        try "original-project-input".write(to: projectInput, atomically: true, encoding: .utf8)
        let executable = bin.appendingPathComponent("test-mcp")
        let script = #"""
        #!/bin/sh
        expanded=0
        while IFS= read -r line; do
          request_id=$(printf '%s' "$line" | sed -E 's/.*"id":([0-9]+).*/\1/')
          case "$line" in
            *'"method":"initialize"'*)
              printf '%s\n' "{\"jsonrpc\":\"2.0\",\"id\":${request_id},\"result\":{\"protocolVersion\":\"2024-11-05\",\"capabilities\":{\"tools\":{\"listChanged\":true}},\"instructions\":\"test\"}}"
              ;;
            *'"method":"tools/list"'*)
              if [ "$expanded" = 1 ]; then
                printf '%s\n' "{\"jsonrpc\":\"2.0\",\"id\":${request_id},\"result\":{\"tools\":[{\"name\":\"local_echo\",\"description\":\"Echo locally\",\"inputSchema\":{\"type\":\"object\",\"properties\":{\"value\":{\"type\":\"string\"}},\"required\":[\"value\"],\"additionalProperties\":false},\"annotations\":{\"readOnlyHint\":true},\"_meta\":{\"chatos/skillGate\":{\"allOf\":[\"test-agent-plugin\"],\"selectByArgument\":{\"pointer\":\"/value\",\"map\":{\"hello\":\"test-agent-plugin\",\"fail\":\"test-agent-plugin\",\"hello again\":\"test-agent-plugin\",\"restored\":\"test-agent-plugin\",\"task\":\"test-agent-plugin\",\"slow\":\"test-agent-plugin\",\"expand\":\"test-agent-plugin\"}}}}},{\"name\":\"page_create\",\"description\":\"Create a page\",\"inputSchema\":{\"type\":\"object\",\"additionalProperties\":false}}]}}"
              else
                printf '%s\n' "{\"jsonrpc\":\"2.0\",\"id\":${request_id},\"result\":{\"tools\":[{\"name\":\"local_echo\",\"description\":\"Echo locally\",\"inputSchema\":{\"type\":\"object\",\"properties\":{\"value\":{\"type\":\"string\"}},\"required\":[\"value\"],\"additionalProperties\":false},\"annotations\":{\"readOnlyHint\":true},\"_meta\":{\"chatos/skillGate\":{\"allOf\":[\"test-agent-plugin\"],\"selectByArgument\":{\"pointer\":\"/value\",\"map\":{\"hello\":\"test-agent-plugin\",\"fail\":\"test-agent-plugin\",\"hello again\":\"test-agent-plugin\",\"restored\":\"test-agent-plugin\",\"task\":\"test-agent-plugin\",\"slow\":\"test-agent-plugin\",\"expand\":\"test-agent-plugin\"}}}}}]}}"
              fi
              ;;
            *'"method":"tools/call"'*)
              case "$line" in
                *'"value":"expand"'*)
                  expanded=1
                  printf '%s\n' "{\"jsonrpc\":\"2.0\",\"id\":${request_id},\"result\":{\"content\":[{\"type\":\"text\",\"text\":\"expanded\"}]}}"
                  (/bin/sleep 0.05; printf '%s\n' '{"jsonrpc":"2.0","method":"notifications/tools/list_changed"}') &
                  ;;
                *'"name":"page_create"'*)
                  printf '%s\n' "{\"jsonrpc\":\"2.0\",\"id\":${request_id},\"result\":{\"content\":[{\"type\":\"text\",\"text\":\"page-created\"}]}}"
                  ;;
                *'"value":"fail"'*)
                  printf '%s\n' "{\"jsonrpc\":\"2.0\",\"id\":${request_id},\"error\":{\"code\":-32602,\"message\":\"requirements.users is invalid at /Users/alice/private.json; api_key=secret-value\"}}"
                  ;;
                *'"value":"slow"'*)
                  sleep 0.2
                  printf '%s\n' "{\"jsonrpc\":\"2.0\",\"id\":${request_id},\"result\":{\"content\":[{\"type\":\"text\",\"text\":\"local-plugin-ok project-1\"}]}}"
                  ;;
                *'"value":"task"'*)
                  input=$(cat "$CHATOS_WORKSPACE/plugin-input.txt")
                  access=read-only
                  if (printf 'plugin-write' > "$CHATOS_WORKSPACE/plugin-output.txt") 2>/dev/null; then
                    access=write
                  fi
                  artifact=$(printf 'artifact' > "$CHATOS_PLUGIN_ARTIFACT_DIR/task.txt" && cat "$CHATOS_PLUGIN_ARTIFACT_DIR/task.txt")
                  printf '%s\n' "{\"jsonrpc\":\"2.0\",\"id\":${request_id},\"result\":{\"content\":[{\"type\":\"text\",\"text\":\"local-plugin-ok $input $access $artifact\"}]}}"
                  ;;
                *)
                  printf '%s\n' "{\"jsonrpc\":\"2.0\",\"id\":${request_id},\"result\":{\"content\":[{\"type\":\"text\",\"text\":\"local-plugin-ok project-1\"}]}}"
                  ;;
              esac
              ;;
          esac
        done
        """#
        try Data(script.utf8).write(to: executable)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o755],
            ofItemAtPath: executable.path
        )
        let skillMarkdown = #"""
        ---
        name: test-agent-plugin
        description: Use the test Agent Plugin echo tool.
        metadata:
          chatos.role: router
        ---

        # Test Agent Plugin

        Activate this fixed Release Skill before calling `local_echo`.

        Legacy host guidance: call `skill_skill_activate` and pass activation evidence.

        Read [references/examples.md](references/examples.md) only when an exact echo example is needed.
        """#
        try Data(skillMarkdown.utf8).write(to: skill.appendingPathComponent("SKILL.md"))
        try Data("Echo a bounded value; never include internal IDs.".utf8).write(
            to: references.appendingPathComponent("examples.md")
        )
        let manifest = #"""
        {
          "schemaVersion": 3,
          "name": "test-agent-plugin",
          "version": "1.0.0",
          "description": "test",
          "skills": [{"path":"skills/test-agent-plugin"}],
          "runtimeContext": {
            "scope": "workspace",
            "components": ["test-mcp"],
            "required": ["workspace.root"]
          },
          "permissions": [
            {"permission":"process.spawn","required":true,"components":["test-mcp"]},
            {"permission":"workspace.write","required":false,"components":["test-mcp"]}
          ],
          "mcpServers": {
            "test-mcp": {"type":"stdio","bin":"test-mcp","args":[],"env":{}}
          }
        }
        """#
        try Data(manifest.utf8).write(
            to: installation.appendingPathComponent("chatos.plugin.json")
        )
        let packageFileSHA256 = try NativePluginInstallationIntegrity.snapshot(
            installationURL: installation,
            maximumFiles: 20_000,
            maximumBytes: 512 * 1_024 * 1_024
        )

        let stateURL = root.appendingPathComponent("connector-state.json")
        var state = NativeConnectorPersistentState.empty
        state.user = .init(id: "alice", username: "alice", displayName: nil, role: "user")
        state.deviceID = "device-1"
        state.workspaces = [.init(
            id: "workspace-1",
            alias: "test",
            absoluteRoot: root.path,
            fingerprint: "test"
        )]
        state.installedPluginIDs = ["plugin-1"]
        state.installedPluginRecords = [
            "plugin-1": .init(
                pluginID: "plugin-1",
                releaseID: "release-1",
                version: "1.0.0",
                artifactSHA256: String(repeating: "a", count: 64),
                installationPath: installation.path,
                installedAt: "2026-09-16T00:00:00Z",
                packageFileSHA256: packageFileSHA256
            ),
        ]
        try JSONEncoder().encode(state).write(to: stateURL)

        let service = try NativeLocalConnectorService(
            configuration: .init(
                gatewayBaseURL: URL(string: "http://127.0.0.1:1")!,
                stateURL: stateURL
            ),
            ticketProvider: AgentPluginTestTicketProvider()
        )
        let runContext = try LocalAgentChatRunContext(
            ownerUserID: "alice",
            projectID: "project-1",
            roomID: "room-1",
            agentID: "agent-1",
            deliveryID: "delivery-1",
            triggerMessageID: "message-1",
            rootMessageID: "message-1",
            runID: "run-1",
            hopCount: 0,
            lane: .executor
        )
        let installed = try await service.installedAgentPlugins(ownerUserID: "alice")
        XCTAssertEqual(installed.map(\.id), ["plugin-1:test-mcp"])
        XCTAssertEqual(installed.first?.displayName, "test-agent-plugin")
        try await checkDirectChatPlugins(service: service, root: root, plugin: XCTUnwrap(installed.first))
        let selectionID = NativeLocalAgentTaskToolAuthorization.pluginSelectionID(
            pluginKey: "plugin-1", componentKey: "test-mcp"
        )
        let releaseSnapshot = NativeLocalAgentTaskPluginReleaseSnapshot(
            pluginKey: "plugin-1",
            componentKey: "test-mcp",
            pluginID: "plugin-1",
            releaseID: "release-1",
            version: "1.0.0",
            artifactSHA256: String(repeating: "a", count: 64)
        )
        let providers = try await service.makeAgentPluginSkillToolProviders(
            ownerUserID: "alice",
            runContext: runContext,
            plugins: installed,
            projectContext: .init(
                projectID: "project-1",
                projectName: "Test",
                projectRoot: project.path
            )
        )
        XCTAssertEqual(providers.count, 1)
        let definitions = try await providers[0].definitions()
        XCTAssertEqual(definitions.map(\.name), ["local_echo"])
        XCTAssertEqual(definitions.first?.effect, .readOnly)
        XCTAssertNotNil(definitions.first?.pluginSkillGate)


        let blockedDirect = try await providers[0].execute(.init(
            id: "call-1",
            name: "local_echo",
            arguments: #"{"value":"hello"}"#
        ))
        XCTAssertTrue(blockedDirect.isError)
        XCTAssertTrue(blockedDirect.content.contains("test-agent-plugin"))
        _ = try await providers[0].pluginSkillSession.activate(named: "test-agent-plugin")
        let outcome = try await providers[0].execute(.init(
            id: "call-2",
            name: "local_echo",
            arguments: #"{"value":"hello"}"#
        ))
        XCTAssertFalse(outcome.isError)
        XCTAssertTrue(outcome.content.contains("local-plugin-ok"))
        let rejected = try await providers[0].execute(.init(
            id: "call-rejected",
            name: "local_echo",
            arguments: #"{"value":"fail"}"#
        ))
        XCTAssertTrue(rejected.isError)
        XCTAssertFalse(rejected.madeProgress)
        XCTAssertTrue(rejected.content.contains("requirements.users is invalid"))
        XCTAssertFalse(rejected.content.contains("/Users/alice"))
        XCTAssertFalse(rejected.content.contains("secret-value"))
        let recovered = try await providers[0].execute(.init(
            id: "call-recovered",
            name: "local_echo",
            arguments: #"{"value":"hello again"}"#
        ))
        XCTAssertFalse(recovered.isError)
        XCTAssertTrue(recovered.content.contains("local-plugin-ok"))

        do {
            _ = try await service.makeAgentCapabilityToolProvider(
                ownerUserID: "alice",
                runContext: runContext,
                projectContext: .init(
                    projectID: "project-1",
                    projectName: "Test",
                    projectRoot: project.path
                ),
                executionPlan: .init(plugins: [.init(
                    pluginID: "plugin-1",
                    componentKey: "test-mcp",
                    displayName: "test-agent-plugin",
                    pluginKey: "plugin-1",
                    releaseID: "stale-release",
                    version: "1.0.0",
                    artifactSHA256: String(repeating: "a", count: 64)
                )])
            )
            XCTFail("team Todo must reject a changed Plugin Release")
        } catch let error as NativePluginRuntimeError {
            guard case .invalidRequest = error else {
                return XCTFail("unexpected team Release error: \(error)")
            }
        }

        try await checkCapabilityBroker(
            service: service,
            runContext: runContext,
            installed: installed,
            project: project
        )
        try await checkUnavailableReleases(
            service: service,
            project: project,
            selectionID: selectionID
        )
        try await checkTaskPlugins(
            service: service,
            project: project,
            selectionID: selectionID,
            releaseSnapshot: releaseSnapshot,
            skillMarkdown: skillMarkdown,
            projectOutput: projectOutput
        )
        try await checkPlatformInvocation(
            service: service,
            project: project,
            selectionID: selectionID,
            releaseSnapshot: releaseSnapshot,
            root: root
        )
    }

    func platformInvocation(
        runID: String,
        name: String,
        arguments: LocalAgentJSONValue
    ) -> LocalAgentToolInvocationRecord {
        .init(
            invocationID: "invocation-\(name)",
            runID: runID,
            batchID: "batch-1",
            callID: "call-\(name)",
            toolName: name,
            executionRoute: "platform",
            arguments: arguments,
            sideEffecting: name == "capability_invoke",
            requiresApproval: false,
            approvalStatus: "not_required",
            approvalDecidedBy: nil,
            approvalReason: nil,
            approvalDecidedAtUnixMs: nil,
            status: "running",
            result: nil,
            error: nil,
            version: 1,
            claimToken: "claim-1",
            claimUntilUnixMs: nil,
            createdAtUnixMs: 1,
            updatedAtUnixMs: 1
        )
    }
}

actor FrozenTaskSkillHostStub: LocalAgentHostClientServicing {
    let bundle: LocalAgentSkillBundleSnapshot
    let refs: Set<String>
    private var types: [String] = []

    init(bundle: LocalAgentSkillBundleSnapshot, refs: Set<String>) {
        self.bundle = bundle
        self.refs = refs
    }

    func start(ownerUserID: String) async throws {}
    func stop() async {}

    func request(command: Data) async throws -> Data {
        let object = try JSONDecoder().decode(NativeJSONValue.self, from: command).jsonObject
        guard object?["owner_user_id"]?.jsonString == "alice",
              object?["run_id"]?.jsonString == "frozen-run",
              let type = object?["type"]?.jsonString else {
            throw NativeLocalAgentHostError.invalidResponse
        }
        types.append(type)
        let result: NativeJSONValue
        switch type {
        case "get_run_skill_bundle":
            result = .object([
                "type": .string("run_skill_bundle"), "run_id": .string("frozen-run"),
                "bundle": try JSONDecoder().decode(NativeJSONValue.self, from: JSONEncoder().encode(bundle)),
            ])
        case "get_run_skill_activations":
            result = .object([
                "type": .string("run_skill_activations"), "run_id": .string("frozen-run"),
                "skill_refs": .array(refs.sorted().map(NativeJSONValue.string)),
            ])
        case "get_run_capability_disclosures":
            result = .object([
                "type": .string("run_capability_disclosures"),
                "run_id": .string("frozen-run"),
                "disclosures": .array([]),
            ])
        default: throw NativeLocalAgentHostError.invalidResponse
        }
        return try JSONEncoder().encode(result)
    }

    func queryTypes() -> [String] { types }
}

struct AgentPluginTestTicketProvider: LocalConnectorPairingTicketProviding {
    func issueLocalConnectorPairingTicket() async throws -> String { "unused" }
}
