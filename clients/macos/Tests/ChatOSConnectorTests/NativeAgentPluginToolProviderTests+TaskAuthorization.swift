import ChatOSAgentRuntime
@testable import ChatOSConnector
import ChatOSCore
import Foundation
import XCTest

extension NativeAgentPluginToolProviderTests {
    func testRemoteSearchRequiresBoundTargetAndPerToolAuthorization() {
        func tools(_ id: String?, execution: Bool = true, enabled: Bool = true) -> Set<String> {
            let context = NativeLocalAgentTaskExecutionContext(
                conversationID: "test", projectID: nil, applicationContext: .device, resolvedPath: nil,
                executionRootURL: FileManager.default.temporaryDirectory, workspaceScopeID: "test",
                toolAuthorization: .init(
                    requiresExecution: execution,
                    enabledBuiltinKinds: enabled
                        ? ["RemoteConnectionController", "CodeMaintainerWrite", "TerminalController"] : [],
                    pluginSelectionIDs: []
                ),
                remoteConnectionID: id,
                toolScope: .init(defaults: [], allowlist: [], remoteTarget: .init(id: "selected", version: 1))
            )
            return context.discoverableRemoteTools
        }
        XCTAssertTrue(tools(nil).isEmpty)
        XCTAssertTrue(tools("other").isEmpty)
        XCTAssertTrue(tools("selected", enabled: false).isEmpty)
        XCTAssertEqual(tools("selected", execution: false), NativeLocalAgentPlatformToolCatalog.taskExecutionRemoteReadOnlyToolNames)
        XCTAssertTrue(tools("selected").contains("remote_connection_controller_run_command"))
        XCTAssertFalse(tools("selected").contains("remote_connection_controller_import_staged_file"))
    }

    func testTaskBuiltinDiscoveryRestoresFrozenSkillsWithoutBrokerExecution() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("task-builtin-skills-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let stateURL = root.appendingPathComponent("state.json")
        var state = NativeConnectorPersistentState.empty
        state.user = .init(id: "alice", username: "alice", displayName: nil, role: "user")
        state.deviceID = "device-1"
        try JSONEncoder().encode(state).write(to: stateURL)
        let service = try NativeLocalConnectorService(
            configuration: .init(
                gatewayBaseURL: URL(string: "http://127.0.0.1:1")!, stateURL: stateURL
            ),
            ticketProvider: AgentPluginTestTicketProvider()
        )
        let external = NativeLocalAgentExternalMCPConfig(
            resourceID: "mcp-1", serverName: "external", url: URL(string: "https://mcp.example.test/rpc")!,
            headers: [:], tools: [.init(publicName: "external_mcp__external__search", upstreamName: "search",
                description: "Search", inputSchema: .object(["type": .string("object")]))]
        )
        let original = try NativeLocalConnectorService.taskExecutionSkillSnapshot(externalMCPConfigs: [external]).bundle
        // Simulate a Run created with a different app bundle, including its resource manifest.
        let frozen = LocalAgentSkillBundleSnapshot(
            bundleRevision: "frozen-revision",
            documents: original.documents.map { document in
                guard document.name == "chatos-project-read" else { return document }
                return .init(
                    skillRef: document.skillRef, name: document.name, role: document.role,
                    description: "Frozen read guidance", instructions: "Frozen instructions for this Run",
                    instructionsSHA256: String(repeating: "a", count: 64),
                    resources: [.init(
                        relativePath: "references/frozen.md", content: "A😀e\u{301}中",
                        sha256: String(repeating: "b", count: 64)
                    )]
                )
            },
            toolSkillBindings: original.toolSkillBindings
        )
        func provider(
            capabilities: Set<LocalAgentTodoBuiltinCapability>,
            refs: Set<String>,
            externalIDs: Set<String> = [],
            bundle: LocalAgentSkillBundleSnapshot? = nil
        ) async throws -> any AgentToolProvider {
            try await service.makeTaskExecutionCapabilityToolProvider(
                ownerUserID: "alice", runID: "frozen-run", conversationID: "contact-1",
                projectContext: .device, executionRootURL: root,
                workspaceScopeID: "contact:contact-1", builtinCapabilities: capabilities,
                pluginSelectionIDs: [], productSkillBundle: bundle ?? frozen,
                selectedExternalMCPIDs: externalIDs, preactivatedSkillRefs: refs
            )
        }
        let refs: Set<String> = [
            "product-skill:chatos-project-files", "product-skill:chatos-project-read",
            "product-skill:chatos-terminal", "product-skill:unknown",
        ]
        let broker = try await provider(capabilities: [.projectRead], refs: refs)
        let search = try await broker.execute(.init(
            id: "search-current", name: "capability_search", arguments: #"{"query":"project files"}"#
        ))
        XCTAssertFalse(search.isError)
        XCTAssertTrue(search.content.contains("builtin_1"))
        let projectTools = try await readCapabilityTestDefinitions(broker, pluginOption: "builtin_1")
        XCTAssertTrue(Set(projectTools.compactMap { $0.jsonObject?["name"]?.jsonString })
            .isSuperset(of: NativeMCPProjectGitReadTools.toolNames))

        let legacy = LocalAgentSkillBundleSnapshot(
            schemaVersion: original.schemaVersion,
            bundleRevision: "before-git-tool-bindings",
            documents: original.documents,
            toolSkillBindings: original.toolSkillBindings.map { binding in
                .init(
                    providerID: binding.providerID, bindingID: binding.bindingID,
                    toolNames: binding.toolNames.filter { !NativeMCPProjectGitReadTools.toolNames.contains($0) },
                    routerSkillRef: binding.routerSkillRef, specialistSkillRef: binding.specialistSkillRef,
                    activationPolicy: binding.activationPolicy
                )
            }
        )
        let legacyBroker = try await provider(capabilities: [.projectRead], refs: refs, bundle: legacy)
        let legacyTools = try await readCapabilityTestDefinitions(legacyBroker, pluginOption: "builtin_1")
        let legacyNames = Set(legacyTools.compactMap { $0.jsonObject?["name"]?.jsonString })
        XCTAssertTrue(legacyNames.contains("read_file"))
        XCTAssertTrue(legacyNames.isDisjoint(with: NativeMCPProjectGitReadTools.toolNames))
        let unavailableGit = try await legacyBroker.execute(.init(
            id: "legacy-git", name: "capability_search", arguments: #"{"query":"project_git_snapshot"}"#
        ))
        XCTAssertFalse(unavailableGit.content.contains("direct_tools"))
        XCTAssertFalse(unavailableGit.content.contains("builtin_1"))

        let activation = try await broker.execute(.init(
            id: "restored-activation", name: "agent_skill_activate",
            arguments: #"{"skill_ref":"product-skill:chatos-project-read"}"#
        ))
        XCTAssertFalse(activation.isError)
        XCTAssertTrue(activation.content.contains("Frozen instructions for this Run"))
        XCTAssertTrue(activation.content.contains("references/frozen.md"))
        let page = try await broker.execute(.init(
            id: "restored-page", name: "agent_skill_read_resource",
            arguments: #"{"skill_ref":"product-skill:chatos-project-read","relative_path":"references/frozen.md","offset":1,"max_chars":3}"#
        ))
        XCTAssertFalse(page.isError)
        let pageObject = try JSONDecoder().decode(NativeJSONValue.self, from: Data(page.content.utf8)).jsonObject
        XCTAssertEqual(pageObject?["content"]?.jsonString, "😀e\u{301}")
        XCTAssertEqual(pageObject?["next_offset"], .number(4))
        let unrelated = try await broker.execute(.init(
            id: "unrelated-restored", name: "agent_skill_activate",
            arguments: #"{"skill_ref":"product-skill:chatos-terminal"}"#
        ))
        XCTAssertTrue(unrelated.isError, "Restored refs must not add unselected capability Skills")
        let unavailable = try await broker.execute(.init(
            id: "unselected-activation", name: "agent_skill_activate",
            arguments: #"{"skill_ref":"product-skill:chatos-terminal"}"#
        ))
        XCTAssertTrue(unavailable.isError)

        let requirementBroker = try await provider(
            capabilities: [.requirementSurveyWrite], refs: []
        )
        let requirementActivation = try await requirementBroker.execute(.init(
            id: "activate-requirement-discovery", name: "agent_skill_activate",
            arguments: #"{"skill_ref":"product-skill:chatos-requirement-discovery"}"#
        ))
        XCTAssertFalse(requirementActivation.isError)
        XCTAssertTrue(requirementActivation.content.contains("chatos-requirement-discovery"))
        let requirementTools = try await readCapabilityTestDefinitions(
            requirementBroker, pluginOption: "builtin_1"
        )
        XCTAssertEqual(
            Set(requirementTools.compactMap { $0.jsonObject?["name"]?.jsonString }),
            ["requirement_survey_create", "requirement_plan_save"]
        )
        for tool in requirementTools {
            XCTAssertEqual(
                tool.jsonObject?["required_skill_refs"],
                .array([.string("product-skill:chatos-requirement-discovery")])
            )
        }
        let requirementDenied = try await broker.execute(.init(
            id: "reject-unselected-requirement", name: "agent_skill_activate",
            arguments: #"{"skill_ref":"product-skill:chatos-requirement-discovery"}"#
        ))
        XCTAssertTrue(requirementDenied.isError)
        let incomplete = LocalAgentSkillBundleSnapshot(
            bundleRevision: "missing-requirement-binding",
            documents: frozen.documents,
            toolSkillBindings: frozen.toolSkillBindings.filter {
                $0.bindingID != ProductToolSkillBindingID.requirementDiscovery
            }
        )
        do {
            _ = try await service.makeTaskExecutionCapabilityToolProvider(
                ownerUserID: "alice", runID: "invalid-frozen-plan",
                conversationID: "contact-1", projectContext: .device,
                executionRootURL: root, workspaceScopeID: "contact:contact-1",
                builtinCapabilities: [.requirementSurveyWrite], pluginSelectionIDs: [],
                productSkillBundle: incomplete
            )
            XCTFail("authorized native tools must have a complete frozen Skill closure")
        } catch let error as NativePluginRuntimeError {
            guard case let .invalidRequest(message) = error else {
                return XCTFail("unexpected frozen-plan error: \(error)")
            }
            XCTAssertTrue(message.contains("冻结执行计划缺少"))
        }

        let externalOnly = try await provider(capabilities: [], refs: [], externalIDs: ["mcp-1"])
        let externalActivation = try await externalOnly.execute(.init(
            id: "activate-external", name: "agent_skill_activate",
            arguments: #"{"skill_ref":"product-skill:chatos-external-mcp"}"#
        ))
        XCTAssertFalse(externalActivation.isError)
        XCTAssertTrue(externalActivation.content.contains("frozen"))
        let notSelected = try await broker.execute(.init(
            id: "reject-unselected-external", name: "agent_skill_activate",
            arguments: #"{"skill_ref":"product-skill:chatos-external-mcp"}"#
        ))
        XCTAssertTrue(notSelected.isError)

        let allBuiltins = try await provider(
            capabilities: [.projectRead, .projectWrite, .terminal],
            refs: Set(frozen.documents.map(\.skillRef))
        )
        let description = try await allBuiltins.execute(.init(
            id: "describe-builtins", name: "capability_describe",
            arguments: #"{"plugin_option":"builtin_1"}"#
        ))
        XCTAssertFalse(description.isError)
        let descriptor = try JSONDecoder().decode(NativeJSONValue.self, from: Data(description.content.utf8))
        XCTAssertEqual(descriptor.jsonObject?["binding_schema_version"], .number(1))
        XCTAssertEqual(descriptor.jsonObject?["provider_id"], .string(ProductToolProviderID.capabilityBroker))
        let nullableIndex = try await allBuiltins.execute(.init(
            id: "describe-null-unset", name: "capability_describe",
            arguments: #"{"plugin_option":"builtin_1","tool_option":null,"query":null,"offset":null,"limit":null,"schema_offset":null}"#
        ))
        XCTAssertFalse(nullableIndex.isError)
        XCTAssertEqual(try JSONDecoder().decode(NativeJSONValue.self, from: Data(nullableIndex.content.utf8))
            .jsonObject?["view"], .string("catalog"))
        let tools = try await readCapabilityTestDefinitions(allBuiltins, pluginOption: "builtin_1")
        for name in ["read_file", "commit_edit_session", "execute_command", "process_write", "process_kill"] {
            let tool = try XCTUnwrap(tools.first { $0.jsonObject?["name"]?.jsonString == name }?.jsonObject)
            XCTAssertEqual(tool["invocation_mode"]?.jsonString, "direct_task_tool")
            let token = try XCTUnwrap(tool["tool_option"]?.jsonString)
            let outcome = try await allBuiltins.execute(.init(
                id: "reject-\(name)", name: "capability_invoke",
                arguments: """
                {"plugin_option":"builtin_1","tool_option":"\(token)","arguments":{}}
                """
            ))
            XCTAssertTrue(outcome.isError)
            XCTAssertTrue(outcome.content.contains("原生工具"))
        }
        let skillOnly = try await provider(capabilities: [], refs: [])
        let discovery = try await skillOnly.execute(.init(
            id: "run-bound-guidance", name: "agent_skill_activate",
            arguments: #"{"skill_ref":"product-skill:chatos-capability-discovery"}"#
        ))
        XCTAssertFalse(discovery.isError)
        XCTAssertTrue(discovery.content.contains("references/search-activation-and-recovery.md"))
        let unactivated = try await provider(capabilities: [.projectRead], refs: [])
        let denied = try await unactivated.execute(.init(
            id: "not-restored", name: "agent_skill_read_resource",
            arguments: #"{"skill_ref":"product-skill:chatos-project-read","relative_path":"references/frozen.md"}"#
        ))
        XCTAssertTrue(denied.isError)
        let host = FrozenTaskSkillHostStub(bundle: frozen, refs: refs)
        let executor = NativeLocalAgentPluginToolExecutor(
            connector: service, host: host, idleExpiration: .milliseconds(20)
        )
        let context = NativeLocalAgentTaskExecutionContext(
            conversationID: "contact-1", projectID: nil, applicationContext: .device,
            resolvedPath: nil, executionRootURL: root, workspaceScopeID: "contact:contact-1",
            toolAuthorization: .init(
                requiresExecution: false, enabledBuiltinKinds: ["CodeMaintainerRead"],
                pluginSelectionIDs: []
            )
        )
        for _ in 0..<2 {
            let result = try await executor.execute(
                ownerUserID: "alice",
                invocation: platformInvocation(
                    runID: "frozen-run", name: "agent_skill_activate",
                    arguments: .object(["skill_ref": .string("product-skill:chatos-project-read")])
                ),
                context: context,
                arguments: ["skill_ref": .string("product-skill:chatos-project-read")]
            )
            XCTAssertEqual(result.jsonObject?["is_error"]?.jsonBool, false)
            XCTAssertTrue(result.canonicalJSONString.contains("references/frozen.md"))
            try await Task.sleep(for: .milliseconds(80))
        }
        let queries = await host.queryTypes()
        XCTAssertEqual(queries.filter { $0 == "get_run_skill_bundle" }.count, 2)
        XCTAssertEqual(queries.filter { $0 == "get_run_skill_activations" }.count, 2)
        XCTAssertEqual(queries.filter { $0 == "get_run_capability_disclosures" }.count, 2)
        await executor.reset()
    }

    func testTodoAuthorizationCatalogUsesExecutorRuntimeToolDefinitions() {
        let cases: [(LocalAgentTodoBuiltinCapability, [NativeJSONValue])] = [
            (.projectRead, NativeMCPCodeReadTools.toolDefinitions + NativeMCPProjectGitReadTools.toolDefinitions),
            (.projectWrite, NativeMCPCodeWriteStore.toolDefinitions),
            (.terminal, NativeMCPTerminalStore.toolDefinitions),
        ]

        for (capability, definitions) in cases {
            let descriptor = LocalAgentTodoAuthorizationCatalog.descriptor(for: capability)
            XCTAssertEqual(descriptor.capability, capability)
            XCTAssertEqual(
                descriptor.toolNames,
                definitions.compactMap { $0.jsonObject?["name"]?.jsonString }
            )
            XCTAssertFalse(descriptor.displayName.isEmpty)
            XCTAssertFalse(descriptor.detail.isEmpty)
            XCTAssertFalse(descriptor.toolNames.isEmpty)
        }

        for name in ["requirement_survey_create", "requirement_plan_save"] {
            let authorization = LocalAgentTodoAuthorizationCatalog
                .taskToolSkillAuthorization(for: name)
            XCTAssertEqual(authorization?.capability, .requirementSurveyWrite)
            XCTAssertEqual(
                authorization?.binding.id,
                ProductToolSkillBindingID.requirementDiscovery
            )
            XCTAssertEqual(
                authorization?.binding.requiredSkillNames,
                ["chatos-requirement-discovery"]
            )
        }
    }

    func testTodoProjectWriteCommitUsesExecutionPlanAuthorizationWithoutSecondApproval() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("todo-project-write-\(UUID().uuidString)", isDirectory: true)
        let project = root.appendingPathComponent("project", isDirectory: true)
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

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
        try JSONEncoder().encode(state).write(to: stateURL)

        let service = try NativeLocalConnectorService(
            configuration: .init(
                gatewayBaseURL: URL(string: "http://127.0.0.1:1")!,
                stateURL: stateURL
            ),
            ticketProvider: AgentPluginTestTicketProvider()
        )
        let context = try LocalAgentChatRunContext(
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
        let resolvedProject = try await service.resolveProjectPath(project.path)
        let provider = NativeAgentBuiltinToolProvider(
            service: service,
            runContext: context,
            resolvedProject: resolvedProject,
            allowedCapabilities: [.projectWrite]
        )

        let opened = try await provider.execute(.init(
            id: "open-1",
            name: "open_edit_session",
            arguments: #"{"purpose":"test"}"#
        ))
        XCTAssertFalse(opened.isError)
        let openedValue = try JSONDecoder().decode(
            NativeJSONValue.self,
            from: Data(opened.content.utf8)
        )
        let sessionID = try XCTUnwrap(
            openedValue.jsonObject?["result"]?.jsonObject?["session_id"]?.jsonString
        )
        let staged = try await provider.execute(.init(
            id: "stage-1",
            name: "stage_edit_batch",
            arguments: NativeJSONValue.object([
                "session_id": .string(sessionID),
                "operations": .array([.object([
                    "kind": .string("write"),
                    "path": .string("docs/delivered.md"),
                    "content": .string("delivered\n"),
                    "expected_sha256": .null,
                ])]),
            ]).canonicalJSONString
        ))
        XCTAssertFalse(staged.isError)

        let committed = try await provider.execute(.init(
            id: "commit-1",
            name: "commit_edit_session",
            arguments: NativeJSONValue.object([
                "session_id": .string(sessionID),
            ]).canonicalJSONString
        ))

        XCTAssertFalse(committed.isError)
        XCTAssertTrue(committed.content.contains("docs/delivered.md"))
        XCTAssertEqual(
            try String(
                contentsOf: project.appendingPathComponent("docs/delivered.md"),
                encoding: .utf8
            ),
            "delivered\n"
        )
        let pendingApprovals = try await service.fetchPendingApprovals()
        XCTAssertTrue(pendingApprovals.isEmpty)
    }
}
