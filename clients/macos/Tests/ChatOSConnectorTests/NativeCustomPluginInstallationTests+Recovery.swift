import ChatOSCore
import Darwin
import Foundation
import Testing
@testable import ChatOSConnector

extension NativeCustomPluginInstallationTests {
    @Test("failed Hook upgrade restores the old directory, state, trust, and active Bundle")
    func failedHookUpgradeRollsBackCompletely() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("HookUpgradeRollback-\(UUID().uuidString)", isDirectory: true)
        let source = root.appendingPathComponent("source", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let stateURL = root.appendingPathComponent("state.json")
        try Self.writeInitialState(to: stateURL, ownerUserID: "owner-hook-rollback")
        let configuration = NativeConnectorConfiguration(
            gatewayBaseURL: URL(string: "https://connector.example.test")!,
            stateURL: stateURL
        )
        let initialService = try NativeLocalConnectorService(
            configuration: configuration,
            ticketProvider: CustomPluginRejectingTicketProvider()
        )
        try Self.writeNativeHookFixture(
            at: source,
            version: "1.0.0",
            command: "node hooks/stable.js",
            permissions: ["workspace.read"]
        )
        let initialInspection = try await initialService.inspectLocalPlugin(atPath: source.path)
        try await initialService.installLocalPlugin(
            atPath: source.path,
            expectedFingerprint: initialInspection.fingerprint
        )
        let initialState = try NativeConnectorStateStore(stateURL: stateURL).load()
        let initialRecord = try #require(initialState.installedPluginRecords?.values.first)
        let initialTrust = try #require(initialState.pluginHookTrustRecords?.values.first)
        let initialManifest = try Data(contentsOf: URL(
            fileURLWithPath: initialRecord.installationPath,
            isDirectory: true
        ).appendingPathComponent("chatos.plugin.json"))

        try Self.writeNativeHookFixture(
            at: source,
            version: "2.0.0",
            command: "node hooks/broken-upgrade.js",
            permissions: ["workspace.read", "network.client"]
        )
        let failingService = try NativeLocalConnectorService(
            configuration: configuration,
            ticketProvider: CustomPluginRejectingTicketProvider(),
            pluginInstallerFactory: { NativePluginInstaller(rootURL: $0) },
            customPluginStateSaver: { _, _ in
                throw CustomPluginPersistenceFixtureError.rejected
            }
        )
        let upgradeInspection = try await failingService.inspectLocalPlugin(atPath: source.path)
        await #expect(throws: CustomPluginPersistenceFixtureError.self) {
            try await failingService.installLocalPlugin(
                atPath: source.path,
                expectedFingerprint: upgradeInspection.fingerprint
            )
        }

        let restoredState = try NativeConnectorStateStore(stateURL: stateURL).load()
        #expect(restoredState.installedPluginRecords?[initialRecord.pluginID] == initialRecord)
        #expect(restoredState.pluginHookTrustRecords?[initialTrust.bundleID] == initialTrust)
        #expect(FileManager.default.fileExists(atPath: initialRecord.installationPath))
        #expect(try Data(contentsOf: URL(
            fileURLWithPath: initialRecord.installationPath,
            isDirectory: true
        ).appendingPathComponent("chatos.plugin.json")) == initialManifest)
        let failedUpgradePath = URL(
            fileURLWithPath: initialRecord.installationPath,
            isDirectory: true
        ).deletingLastPathComponent().appendingPathComponent("2.0.0", isDirectory: true)
        #expect(!FileManager.default.fileExists(atPath: failedUpgradePath.path))
        try Self.requireNoCustomPluginTransactionResidue(
            in: stateURL.deletingLastPathComponent().appendingPathComponent("Plugins")
        )

        let host = HookBundleHostStub()
        await failingService.setLocalAgentCompanionServices(
            host: host,
            conversation: nil,
            messageTasks: nil,
            askUser: nil
        )
        #expect(await host.activeBundleIDs() == [initialTrust.bundleID])
    }

    @Test("interrupted custom Plugin commits recover according to durable state")
    func interruptedCustomPluginCommitRecovery() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("CustomPluginCrashRecovery-\(UUID().uuidString)", isDirectory: true)
        let source = root.appendingPathComponent("source", isDirectory: true)
        let installs = root.appendingPathComponent("installs", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let installer = NativePluginInstaller(rootURL: installs)

        try Self.writeNativeHookFixture(
            at: source,
            version: "1.0.0",
            command: "node hooks/stable.js",
            permissions: ["workspace.read"]
        )
        let firstPrepared = try installer.prepareLocalPlugin(atPath: source.path)
        let firstCommit = try installer.commitCustomPlugin(firstPrepared)
        try installer.finalizeCustomPluginCommit(firstCommit)

        try Self.writeNativeHookFixture(
            at: source,
            version: "2.0.0",
            command: "node hooks/new.js",
            permissions: ["workspace.read", "network.client"]
        )
        let interruptedBeforeState = try installer.commitCustomPlugin(
            installer.prepareLocalPlugin(atPath: source.path)
        )
        #expect(!FileManager.default.fileExists(atPath: firstCommit.record.installationPath))
        #expect(FileManager.default.fileExists(atPath: interruptedBeforeState.record.installationPath))
        try installer.recoverCustomPluginTransactions(
            referencedInstallationPaths: [firstCommit.record.installationPath]
        )
        #expect(FileManager.default.fileExists(atPath: firstCommit.record.installationPath))
        #expect(!FileManager.default.fileExists(atPath: interruptedBeforeState.record.installationPath))
        try Self.requireNoCustomPluginTransactionResidue(in: installs)

        let interruptedAfterState = try installer.commitCustomPlugin(
            installer.prepareLocalPlugin(atPath: source.path)
        )
        try installer.recoverCustomPluginTransactions(
            referencedInstallationPaths: [interruptedAfterState.record.installationPath]
        )
        #expect(!FileManager.default.fileExists(atPath: firstCommit.record.installationPath))
        #expect(FileManager.default.fileExists(atPath: interruptedAfterState.record.installationPath))
        try Self.requireNoCustomPluginTransactionResidue(in: installs)
    }

    @Test("Ponytail 5.3.2 imports through the generic Codex Hook path")
    func ponytailFixtureImportsWithoutPluginSpecificLogic() async throws {
        var repositoryRoot = URL(fileURLWithPath: #filePath)
        for _ in 0..<5 { repositoryRoot.deleteLastPathComponent() }
        let source = repositoryRoot.appendingPathComponent(
            "clients/fixtures/codex-hooks/ponytail-5.3.2",
            isDirectory: true
        )
        let openCodeConfiguration = try JSONSerialization.jsonObject(
            with: Data(contentsOf: source.appendingPathComponent("opencode.json"))
        ) as? [String: Any]
        #expect(openCodeConfiguration?["$schema"] as? String == "https://opencode.ai/config.json")
        let hookDocument = try #require(
            JSONSerialization.jsonObject(
                with: Data(contentsOf: source.appendingPathComponent(
                    "hooks/claude-codex-hooks.json"
                ))
            ) as? [String: Any]
        )
        let hookGroups = try #require(hookDocument["hooks"] as? [String: Any])
        let expectedEvents = ["SessionStart", "SubagentStart", "UserPromptSubmit"]
        let expectedCommands = try expectedEvents.map { event in
            let matchers = try #require(hookGroups[event] as? [[String: Any]])
            let handlers = try #require(matchers.first?["hooks"] as? [[String: Any]])
            return try #require(handlers.first?["command"] as? String)
        }

        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("PonytailImport-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let stateURL = root.appendingPathComponent("state.json")
        var state = NativeConnectorPersistentState.empty
        state.user = .init(
            id: "owner-ponytail",
            username: "ponytail",
            displayName: "Ponytail",
            role: "user"
        )
        state.deviceID = "device-ponytail"
        try NativeConnectorStateStore(stateURL: stateURL).save(state)
        let service = try NativeLocalConnectorService(
            configuration: .init(
                gatewayBaseURL: URL(string: "https://connector.example.test")!,
                stateURL: stateURL
            ),
            ticketProvider: CustomPluginRejectingTicketProvider()
        )

        let inspection = try await service.inspectLocalPlugin(atPath: source.path)

        #expect(inspection.version == "5.3.2")
        #expect(inspection.sourceSummary.contains("Codex Plugin"))
        #expect(inspection.sourceSummary.contains(".codex-plugin/plugin.json"))
        let hook = try #require(inspection.components.first(where: { $0.kind == .hook }))
        #expect(hook.hookDialect == "codex")
        #expect(hook.hookEvents == expectedEvents)
        #expect(hook.hookCommands == expectedCommands)
        #expect(hook.hookRuntimes.count == 1)
        #expect(hook.hookRuntimes.first?.hasPrefix("node: /") == true)

        try await service.installLocalPlugin(
            atPath: source.path,
            expectedFingerprint: inspection.fingerprint
        )
        let installed = try NativeConnectorStateStore(stateURL: stateURL).load()
        let trust = try #require(installed.pluginHookTrustRecords?.values.first)
        #expect(trust.hooks.map(\.event).sorted() == expectedEvents)
        #expect(trust.hooks.map(\.command) == expectedCommands)
        #expect(trust.permissions == ["process.spawn", "workspace.read"])
        // Hook-backed behavior plugins are active automatically and must not be presented as an
        // exclusive task route in the composer capability menu.
        let selectablePlugins = try await service.installedAgentPlugins(
            ownerUserID: "owner-ponytail"
        )
        #expect(selectablePlugins.isEmpty)
    }

    @Test("Codex Hook parser preserves async handlers and rejects invalid flags and path escapes")
    func codexHookParserValidatesAsyncAndUnsafeInputs() throws {
        let async = Data(#"{"hooks":{"SessionStart":[{"hooks":[{"type":"command","command":"node hook.js","async":true}]}]}}"#.utf8)
        let parsed = try NativeCodexHookBundleParser.parse(async)
        #expect(parsed.hooks.count == 1)
        #expect(parsed.hooks.first?.isAsync == true)
        let legacyTrustedHook = try JSONDecoder().decode(
            NativePluginHookDefinition.self,
            from: Data(#"{"hook_id":"legacy","event":"SessionStart","command":"node hook.js","timeout_seconds":5,"additional_context_limit":65536}"#.utf8)
        )
        #expect(legacyTrustedHook.isAsync == false)

        let invalidAsync = Data(#"{"hooks":{"SessionStart":[{"hooks":[{"type":"command","command":"node hook.js","async":1}]}]}}"#.utf8)
        #expect(throws: NativeConnectorError.self) {
            _ = try NativeCodexHookBundleParser.parse(invalidAsync)
        }
        let unsupportedRewake = Data(#"{"hooks":{"SessionStart":[{"hooks":[{"type":"command","command":"node hook.js","asyncRewake":true}]}]}}"#.utf8)
        #expect(throws: NativeConnectorError.self) {
            _ = try NativeCodexHookBundleParser.parse(unsupportedRewake)
        }

        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("CodexHookEscape-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        #expect(throws: NativeConnectorError.self) {
            _ = try NativePluginHookBundleParser.load(
                contribution: .init(
                    componentKey: "escape",
                    dialect: "codex",
                    path: "../outside.json"
                ),
                installationRoot: root
            )
        }
    }

    @Test("manifest discovery aggregates every invalid candidate diagnostic")
    func manifestDiscoveryAggregatesDiagnostics() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("PluginManifestDiagnostics-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: root.appendingPathComponent(".codex-plugin", isDirectory: true),
            withIntermediateDirectories: true
        )
        defer { try? FileManager.default.removeItem(at: root) }
        try Data(#"{"schemaVersion":3,"name":false}"#.utf8)
            .write(to: root.appendingPathComponent("chatos.plugin.json"))
        try Data(#"{"name":"missing-version"}"#.utf8)
            .write(to: root.appendingPathComponent(".codex-plugin/plugin.json"))
        try Data("not-json".utf8).write(to: root.appendingPathComponent("plugin.json"))
        do {
            _ = try NativeAgentPluginCompatibilityImporter.normalizePackage(at: root)
            Issue.record("expected every invalid identity candidate to be rejected")
        } catch {
            #expect(error.localizedDescription.contains("chatos.plugin.json"))
            #expect(error.localizedDescription.contains(".codex-plugin/plugin.json"))
            #expect(error.localizedDescription.contains("plugin.json"))
            #expect(error.localizedDescription.contains("name 和 version"))
        }
    }

    @Test("a standalone root Skill inside a monorepo subdirectory imports through the unified source flow")
    func standaloneSkillSubdirectoryImports() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("StandaloneSkillSource-\(UUID().uuidString)", isDirectory: true)
        let plugin = root.appendingPathComponent("repository/packages/reviewer", isDirectory: true)
        try FileManager.default.createDirectory(at: plugin, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try Data("""
        ---
        name: reviewer
        description: Review a change carefully.
        ---
        Review the requested change and report concrete findings.
        """.utf8).write(to: plugin.appendingPathComponent("SKILL.md"))

        let stateURL = root.appendingPathComponent("state.json")
        var state = NativeConnectorPersistentState.empty
        state.user = .init(id: "owner-skill", username: "skill", displayName: "Skill", role: "user")
        state.deviceID = "device-skill"
        try NativeConnectorStateStore(stateURL: stateURL).save(state)
        let service = try NativeLocalConnectorService(
            configuration: .init(
                gatewayBaseURL: URL(string: "https://connector.example.test")!,
                stateURL: stateURL
            ),
            ticketProvider: CustomPluginRejectingTicketProvider()
        )
        let source = LocalConnectorPluginSourceDraft(
            kind: .localFolder,
            location: root.appendingPathComponent("repository").path,
            subdirectory: "packages/reviewer"
        )

        let inspection = try await service.inspectPluginSource(source)
        #expect(inspection.components == [.init(
            componentKey: "reviewer",
            displayName: "reviewer",
            kind: .skill,
            toolNames: []
        )])
        try await service.installPluginSource(
            source,
            expectedFingerprint: inspection.fingerprint
        )
        let installed = try await service.installedAgentPlugins(ownerUserID: "owner-skill")
        #expect(installed.first?.componentKey == NativeInstalledAgentPlugin.skillsOnlyComponentKey)
    }

    @Test("VS Code style servers accept a structured command array")
    func vscodeMCPConfigurationImports() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("VSCodeMCPImport-\(UUID().uuidString)", isDirectory: true)
        let source = root.appendingPathComponent("source", isDirectory: true)
        let config = source.appendingPathComponent(".vscode", isDirectory: true)
        try FileManager.default.createDirectory(at: config, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try Data("""
        {"servers":{"fixture":{"type":"stdio","command":["node","${PLUGIN_ROOT}/server.js"]}}}
        """.utf8).write(to: config.appendingPathComponent("mcp.json"))
        try Data("""
        const readline = require("node:readline");
        const lines = readline.createInterface({ input: process.stdin });
        lines.on("line", (line) => {
          const request = JSON.parse(line);
          if (request.id === undefined) return;
          let result = {};
          if (request.method === "initialize") {
            result = { protocolVersion: "2024-11-05", capabilities: {}, serverInfo: { name: "fixture", version: "1" } };
          } else if (request.method === "tools/list") {
            result = { tools: [{ name: "ping", inputSchema: { type: "object" } }] };
          }
          process.stdout.write(JSON.stringify({ jsonrpc: "2.0", id: request.id, result }) + "\\n");
        });
        """.utf8).write(to: source.appendingPathComponent("server.js"))

        let stateURL = root.appendingPathComponent("state.json")
        var state = NativeConnectorPersistentState.empty
        state.user = .init(id: "owner-vscode", username: "vscode", displayName: "VS Code", role: "user")
        state.deviceID = "device-vscode"
        try NativeConnectorStateStore(stateURL: stateURL).save(state)
        let service = try NativeLocalConnectorService(
            configuration: .init(
                gatewayBaseURL: URL(string: "https://connector.example.test")!,
                stateURL: stateURL
            ),
            ticketProvider: CustomPluginRejectingTicketProvider()
        )

        let inspection = try await service.inspectLocalPlugin(atPath: source.path)
        #expect(inspection.sourceSummary.contains("Standalone MCP"))
        #expect(inspection.components.first?.toolNames == ["ping"])
    }

    @Test("Git plugin sources reject insecure or credential-bearing URLs before acquisition")
    func gitPluginSourceValidation() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("GitPluginValidation-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let service = try NativeLocalConnectorService(
            configuration: .init(
                gatewayBaseURL: URL(string: "https://connector.example.test")!,
                stateURL: root.appendingPathComponent("state.json")
            ),
            ticketProvider: CustomPluginRejectingTicketProvider()
        )
        await #expect(throws: NativeConnectorError.self) {
            _ = try await service.inspectPluginSource(.init(
                kind: .gitRepository,
                location: "http://example.test/plugin.git"
            ))
        }
        await #expect(throws: NativeConnectorError.self) {
            _ = try await service.inspectPluginSource(.init(
                kind: .gitRepository,
                location: "https://token@example.test/plugin.git"
            ))
        }
    }
}
