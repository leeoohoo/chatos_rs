import ChatOSCore
import Darwin
import Foundation
import Testing
@testable import ChatOSConnector

struct NativeCustomPluginInstallationTests {
    @Test("the bundled Plan Loop plugin imports with its skills and lifecycle Hook")
    func bundledPlanLoopPluginIsCompatible() throws {
        var repositoryRoot = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        for _ in 0..<4 { repositoryRoot.deleteLastPathComponent() }
        let source = repositoryRoot.appendingPathComponent("plugins/plan-loop", isDirectory: true)
        let staging = FileManager.default.temporaryDirectory
            .appendingPathComponent("PlanLoopPlugin-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: staging) }
        try FileManager.default.copyItem(at: source, to: staging)

        let imported = try NativeAgentPluginCompatibilityImporter.normalizePackage(at: staging)
        #expect(imported.manifest.name == "plan-loop")
        #expect(imported.manifest.skills.map(\.path) == [
            "skills/plan-loop",
            "skills/plan-loop-planner",
            "skills/plan-loop-recovery",
        ])
        let hook = try #require(imported.manifest.hooks.first)
        #expect(hook.componentKey == "plan-loop-hooks")
        #expect(hook.dialect == "chatos_v1")
        let policy = try #require(imported.manifest.workflow?.taskPolicy)
        #expect(policy.policyID == "plan-first")
        #expect(policy.requireMainChatTaskRoute)
        #expect(policy.requireConfirmedPlanBeforeExecution)
        #expect(policy.planningTask.requiresExecution)
        #expect(Set(policy.planningTask.requiredBuiltinKinds) == [
            "CodeMaintainerRead",
            "RequirementSurveyRead",
            "RequirementSurveyWrite",
        ])
        let bundle = try NativePluginHookBundleParser.load(
            contribution: hook,
            installationRoot: staging
        )
        #expect(bundle.events == ["SessionStart", "UserPromptSubmit"])
        #expect(bundle.requiredRuntimes.isEmpty)
    }

    @Test("unknown update IDs fail before fetching or preparing packages and explain how to correct a new install")
    func rejectsUnknownReplacementBeforePackagePreparation() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("InstallerMissingTarget-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let stateURL = root.appendingPathComponent("state.json")
        try Self.writeInitialState(to: stateURL, ownerUserID: "missing-target-owner")
        let service = try NativeLocalConnectorService(
            configuration: .init(gatewayBaseURL: URL(string: "https://connector.example.test")!, stateURL: stateURL),
            ticketProvider: CustomPluginRejectingTicketProvider(),
            pluginInstallerFactory: {
                NativePluginInstaller(rootURL: $0, npmInstall: { _ in
                    Issue.record("Invalid replacement must not invoke npm")
                    throw URLError(.cancelled)
                }, repositoryClient: .init(fetch: { _, _ in
                    Issue.record("Invalid replacement must not fetch a release")
                    throw URLError(.cancelled)
                }))
            }
        )
        let source = LocalConnectorPluginSourceDraft(
            kind: .githubRelease, location: "https://github.com/test/program", exactVersion: "v1.0.0",
            program: .init(displayName: "fixture", componentKey: "fixture", executablePath: "fixture",
                           arguments: ["mcp"], accessProfile: .restricted, assetName: "fixture.zip",
                           archiveSHA256: String(repeating: "a", count: 64))
        )
        let npm = LocalConnectorCustomMCPDraft(
            displayName: "fixture", componentKey: "fixture", packageName: "fixture", packageVersion: "1.0.0",
            binaryName: "fixture", arguments: [], accessProfile: .restricted
        )
        for id in ["REPLACE", "deleted-plugin-id"] {
            for action in 0..<4 {
                do {
                    switch action {
                    case 0: _ = try await service.inspectPluginSource(source, replacingPluginID: id)
                    case 1: _ = try await service.installPluginSource(source, expectedFingerprint: "unused", replacingPluginID: id)
                    case 2: _ = try await service.inspectCustomMCP(npm, replacingPluginID: id)
                    default: _ = try await service.installCustomMCP(npm, expectedFingerprint: "unused", replacingPluginID: id)
                    }
                    Issue.record("An unknown replacement target must fail")
                } catch NativeConnectorError.pluginInstallation(let message) {
                    #expect(message.contains("replacing_plugin_id"))
                    #expect(message.contains("null"))
                    #expect(message.contains("plugin_installer_list_installed"))
                    #expect(!message.contains("原来源类型"))
                }
            }
        }
        #expect(await service.installerPluginRecords().isEmpty)
    }

    @Test("installer updates a moved source in place, binds preflight to the target, and preserves disabled state")
    func installerSourceUpdateKeepsIdentity() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("InstallerUpdate-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let stateURL = root.appendingPathComponent("state.json")
        try Self.writeInitialState(to: stateURL, ownerUserID: "update-owner")
        let service = try NativeLocalConnectorService(
            configuration: .init(gatewayBaseURL: URL(string: "https://connector.example.test")!, stateURL: stateURL),
            ticketProvider: CustomPluginRejectingTicketProvider(),
            pluginInstallerFactory: { NativePluginInstaller(rootURL: $0, npmInstall: Self.installOfflineREAFixture(in:)) }
        )
        let original = root.appendingPathComponent("original")
        let moved = root.appendingPathComponent("moved")
        try Self.writeNativeHookFixture(at: original, version: "1.0.0", command: "node hooks/stable.js", permissions: [])
        try Self.writeNativeHookFixture(at: moved, version: "2.0.0", command: "node hooks/stable.js", permissions: [])
        let firstSource = LocalConnectorPluginSourceDraft(kind: .localFolder, location: original.path)
        let first = try await service.inspectPluginSource(firstSource)
        try await service.installPluginSource(firstSource, expectedFingerprint: first.fingerprint)
        let oldRecord = try #require(await service.installerPluginRecords().values.first)
        let wrapper = LocalConnectorCustomMCPDraft(
            displayName: "Wrong wrapper", componentKey: "rea", packageName: "rea-agents",
            packageVersion: "6.5.0", binaryName: "rea", arguments: ["mcp"], accessProfile: .restricted
        )
        await #expect(throws: NativeConnectorError.self) {
            _ = try await service.inspectCustomMCP(wrapper, replacingPluginID: oldRecord.pluginID)
        }
        #expect(await service.installerPluginRecords().count == 1)
        try await service.updatePluginEnabled(id: oldRecord.pluginID, enabled: false)
        let newSource = LocalConnectorPluginSourceDraft(kind: .localFolder, location: moved.path)
        let untargeted = try await service.inspectPluginSource(newSource)
        let targeted = try await service.inspectPluginSource(newSource, replacingPluginID: oldRecord.pluginID)
        #expect(untargeted.fingerprint != targeted.fingerprint)
        await #expect(throws: NativeConnectorError.self) {
            try await service.installPluginSource(newSource, expectedFingerprint: untargeted.fingerprint, replacingPluginID: oldRecord.pluginID)
        }
        #expect(await service.installerPluginRecord(id: oldRecord.pluginID)?.version == "1.0.0")
        try await service.installPluginSource(newSource, expectedFingerprint: targeted.fingerprint, replacingPluginID: oldRecord.pluginID)
        let records = await service.installerPluginRecords()
        #expect(records.count == 1)
        let updated = try #require(records[oldRecord.pluginID])
        #expect(updated.version == "2.0.0")
        #expect(updated.sourceDraft == newSource)
        #expect(!FileManager.default.fileExists(atPath: oldRecord.installationPath))
        let info = await service.installerPluginInfo(updated)
        #expect(info["enabled"] == .bool(false))
        #expect(await service.installerInstalledPlugins(query: "hook-upgrade").count == 1)
        let persisted = try NativeConnectorStateStore(stateURL: stateURL).load()
        #expect(persisted.installedPluginRecords?[oldRecord.pluginID]?.sourceDraft == newSource)
        try Self.requireNoCustomPluginTransactionResidue(in: root.appendingPathComponent("Plugins"))
    }

    @Test("installer recovers legacy scoped npm Plugin sources without requesting screenshots")
    func installerRecoversLegacyNPMPackage() throws {
        let record = NativeInstalledPluginRecord(
            pluginID: "legacy-ponytail", releaseID: "old-release", version: "5.3.2",
            artifactSHA256: "fixture", installationPath: "/unused", installedAt: "fixture",
            source: .npmPlugin,
            sourceSummary: "Codex Plugin · npm Agent Plugin · @dietrichgebert/ponytail@5.3.2"
        )
        let source = try #require(NativeLocalConnectorService.installerSourceDraft(record))
        #expect(source.kind == .npmPackage)
        #expect(source.location == "@dietrichgebert/ponytail")
        #expect(source.exactVersion == "5.3.2")
        #expect(source.subdirectory == nil)
    }

    @Test("custom MCP access profiles grant only their declared permission sets")
    func accessProfilePermissionsAreExplicit() {
        let restricted = NativeCustomMCPAccessPolicy.permissions(for: .restricted).map(\.id)
        let network = NativeCustomMCPAccessPolicy.permissions(for: .networkClient).map(\.id)
        let developer = NativeCustomMCPAccessPolicy.permissions(for: .developerAnalysis).map(\.id)

        #expect(restricted == ["process.spawn"])
        #expect(network == ["process.spawn", "network.client"])
        #expect(Set(developer) == Set([
            "process.spawn",
            "network.client",
            "system.developer-tools.read",
            "browser.managed.launch",
            "artifact.create",
            "workspace.read",
        ]))
        #expect(!restricted.contains("network.client"))
        #expect(!restricted.contains("system.developer-tools.read"))
        #expect(!restricted.contains("browser.managed.launch"))
    }

    @Test("custom npm MCP requires an exact package version before invoking npm")
    func exactVersionIsRequired() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("CustomMCPValidation-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let installer = NativePluginInstaller(rootURL: root)
        let draft = LocalConnectorCustomMCPDraft(
            displayName: "Unsafe floating version",
            componentKey: "unsafe-version",
            packageName: "rea-agents",
            packageVersion: "latest",
            binaryName: "rea",
            arguments: ["mcp"],
            accessProfile: .restricted
        )
        await #expect(throws: NativeConnectorError.self) {
            _ = try await installer.prepareCustomMCP(draft)
        }
        #expect(!FileManager.default.fileExists(atPath: root.path))
    }

    @Test("npm operations use concurrent process groups and cancellation stays operation-scoped")
    func npmOperationsAreConcurrentAndCancellationIsScoped() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("NPMProcessIsolation-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let parentPIDURL = root.appendingPathComponent("parent.pid")
        let childPIDURL = root.appendingPathComponent("child.pid")
        let longRunning = Task {
            try await runNPMFixture(
                arguments: [
                    "-c",
                    "trap '' TERM; echo $$ > '\(parentPIDURL.path)'; sleep 30 & echo $! > '\(childPIDURL.path)'; wait",
                ],
                timeout: 30
            )
        }
        for _ in 0..<200
            where !FileManager.default.fileExists(atPath: parentPIDURL.path)
                || !FileManager.default.fileExists(atPath: childPIDURL.path) {
            try await Task.sleep(for: .milliseconds(10))
        }
        let parentPIDText = try String(contentsOf: parentPIDURL, encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let childPIDText = try String(contentsOf: childPIDURL, encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let parentPID = try #require(pid_t(parentPIDText))
        let childPID = try #require(pid_t(childPIDText))

        let clock = ContinuousClock()
        let startedAt = clock.now
        let survivor = Task {
            try await runNPMFixture(
                arguments: ["-c", "sleep 1; printf isolated"],
                timeout: 5
            )
        }
        let canceller = Task {
            try await Task.sleep(for: .milliseconds(200))
            longRunning.cancel()
        }
        let survivorOutput = try await survivor.value
        #expect(String(decoding: survivorOutput, as: UTF8.self) == "isolated")
        #expect(clock.now - startedAt < .seconds(2))
        _ = try await canceller.value
        do {
            _ = try await longRunning.value
            Issue.record("expected the owned npm process group to be cancelled")
        } catch is CancellationError {
            // Expected: cancellation of this operation must not affect the survivor above.
        } catch {
            Issue.record("expected CancellationError, got \(error)")
        }
        for _ in 0..<100 where installerProcessExists(parentPID) || installerProcessExists(childPID) {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(!installerProcessExists(parentPID))
        #expect(!installerProcessExists(childPID))
    }

    @Test("npm process output remains bounded after moving to blocking lanes")
    func npmProcessOutputRemainsBounded() async throws {
        do {
            _ = try await runNPMFixture(
                arguments: ["-c", "/usr/bin/yes x | /usr/bin/head -c 2200000"],
                timeout: 5,
                overflowMessage: "fixture output overflow"
            )
            Issue.record("expected oversized npm output to be rejected")
        } catch let error as NativeConnectorError {
            #expect(error.localizedDescription.contains("fixture output overflow"))
        }
    }

    @Test("npm process timeout terminates its complete process group")
    func npmProcessTimeoutTerminatesProcessGroup() async throws {
        let clock = ContinuousClock()
        let startedAt = clock.now
        do {
            _ = try await runNPMFixture(
                arguments: ["-c", "sleep 30"],
                timeout: 0.1,
                timeoutMessage: "fixture timed out"
            )
            Issue.record("expected the npm fixture to time out")
        } catch let error as NativeConnectorError {
            #expect(error.localizedDescription.contains("fixture timed out"))
        }
        #expect(clock.now - startedAt < .seconds(3))
    }

    @Test("offline REA fixture completes npm preflight, install, persistence and Main Chat discovery")
    func offlineREAInstallation() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("OfflineREAInstallation-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let stateURL = root.appendingPathComponent("state.json")
        var state = NativeConnectorPersistentState.empty
        state.user = .init(
            id: "owner-offline-rea",
            username: "offline-rea",
            displayName: "Offline REA",
            role: "user"
        )
        state.deviceID = "device-offline-rea"
        try NativeConnectorStateStore(stateURL: stateURL).save(state)
        let configuration = NativeConnectorConfiguration(
            gatewayBaseURL: URL(string: "https://connector.example.test")!,
            stateURL: stateURL
        )
        let service = try NativeLocalConnectorService(
            configuration: configuration,
            ticketProvider: CustomPluginRejectingTicketProvider(),
            pluginInstallerFactory: { installationRoot in
                NativePluginInstaller(
                    rootURL: installationRoot,
                    npmInstall: Self.installOfflineREAFixture(in:)
                )
            }
        )
        let draft = LocalConnectorCustomMCPDraft(
            displayName: "REA",
            description: "Deterministic reverse-engineering fixture.",
            componentKey: "rea",
            packageName: "rea-agents",
            packageVersion: "6.5.0",
            binaryName: "rea",
            arguments: ["mcp"],
            accessProfile: .developerAnalysis
        )

        let inspection = try await service.inspectCustomMCP(draft)
        #expect(inspection.version == "6.5.0")
        #expect(inspection.components == [.init(
            componentKey: "rea",
            displayName: "REA",
            kind: .mcp,
            toolNames: ["binary_session", "runtime_snapshot", "web_session"]
        )])
        try await service.installCustomMCP(
            draft,
            expectedFingerprint: inspection.fingerprint
        )

        let restoredService = try NativeLocalConnectorService(
            configuration: configuration,
            ticketProvider: CustomPluginRejectingTicketProvider()
        )
        let mainChatComponents = try await restoredService.installedAgentPlugins(
            ownerUserID: "owner-offline-rea"
        )
        #expect(mainChatComponents.count == 1)
        #expect(mainChatComponents.first?.componentKey == "rea")
        #expect(mainChatComponents.first?.displayName == "REA")

        let catalog = try await restoredService.fetchPlugins(refresh: true)
        let installedPluginID = try recordPluginID(in: stateURL)
        let visibleREA = try #require(catalog.first(where: { $0.pluginID == installedPluginID }))
        #expect(visibleREA.runtimeStatus == .ready)
        #expect(visibleREA.runtimeToolCount == 3)
        #expect(visibleREA.runtimeError == nil)

        let restored = try NativeConnectorStateStore(stateURL: stateURL).load()
        let record = try #require(restored.installedPluginRecords?[installedPluginID])
        #expect(record.source == .customMCP)
        #expect(record.version == "6.5.0")
        #expect(NativePluginInstallationIntegrity.status(record: record) == .verified)
        let manifest = try NativePluginManifestLoader.loadManifest(
            from: URL(fileURLWithPath: record.installationPath, isDirectory: true)
                .appendingPathComponent("chatos.plugin.json")
        )
        #expect(Set(manifest.permissions.map(\.permission)).isSuperset(of: [
            "process.spawn",
            "network.client",
            "system.developer-tools.read",
            "browser.managed.launch",
            "artifact.create",
            "workspace.read",
        ]))
    }

    private func runNPMFixture(
        arguments: [String],
        timeout: TimeInterval,
        overflowMessage: String = "fixture overflow",
        timeoutMessage: String = "fixture timeout"
    ) async throws -> Data {
        try await NativePluginInstaller.runNPMProcess(
            executableURL: URL(fileURLWithPath: "/bin/sh"),
            arguments: arguments,
            currentDirectoryURL: nil,
            timeout: timeout,
            stderrLimit: 256 * 1_024,
            overflowMessage: overflowMessage,
            timeoutMessage: timeoutMessage,
            failureLabel: "fixture"
        )
    }

    private func installerProcessExists(_ processID: pid_t) -> Bool {
        Darwin.kill(processID, 0) == 0 || errno == EPERM
    }

    @Test("local Plugin import rejects symbolic links")
    func localPluginSymlinkIsRejected() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("LocalPluginValidation-\(UUID().uuidString)", isDirectory: true)
        let source = root.appendingPathComponent("source", isDirectory: true)
        let installs = root.appendingPathComponent("installs", isDirectory: true)
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try Data("""
        {"schemaVersion":3,"name":"fixture","version":"1.0.0","mcpServers":{"fixture":{"type":"stdio","bin":"fixture"}}}
        """.utf8).write(to: source.appendingPathComponent("chatos.plugin.json"))
        try FileManager.default.createSymbolicLink(
            at: source.appendingPathComponent("escape"),
            withDestinationURL: URL(fileURLWithPath: "/tmp")
        )
        let installer = NativePluginInstaller(rootURL: installs)
        #expect(throws: (any Error).self) {
            _ = try installer.prepareLocalPlugin(atPath: source.path)
        }
    }

    @Test("local Plugin requires matching preflight fingerprint and fails closed after drift")
    func localPluginFingerprintAndDriftChecks() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("LocalPluginE2E-\(UUID().uuidString)", isDirectory: true)
        let source = root.appendingPathComponent("source", isDirectory: true)
        let bin = source.appendingPathComponent("bin", isDirectory: true)
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try Data("""
        {
          "schemaVersion": 3,
          "name": "local-fixture",
          "version": "1.0.0",
          "description": "Local fixture",
          "interface": {"displayName": "Local Fixture"},
          "mcpServers": {"local-fixture": {"type":"stdio","bin":"fixture","agent":{"displayName":"Local Fixture","description":"Fixture"}}},
          "permissions": [{"permission":"process.spawn","required":true,"components":["local-fixture"]}]
        }
        """.utf8).write(to: source.appendingPathComponent("chatos.plugin.json"))
        let executable = bin.appendingPathComponent("fixture")
        try Data("""
        #!/usr/bin/env node
        const readline = require("node:readline");
        const lines = readline.createInterface({ input: process.stdin });
        lines.on("line", (line) => {
          const request = JSON.parse(line);
          if (request.id === undefined) return;
          let result = {};
          if (request.method === "initialize") {
            result = { protocolVersion: "2024-11-05", capabilities: {}, serverInfo: { name: "fixture", version: "1" } };
          } else if (request.method === "tools/list") {
            result = { tools: [{ name: "ping", description: "Ping", inputSchema: { type: "object", properties: {} } }] };
          }
          process.stdout.write(JSON.stringify({ jsonrpc: "2.0", id: request.id, result }) + "\\n");
        });
        """.utf8).write(to: executable)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executable.path)

        let stateURL = root.appendingPathComponent("state.json")
        var state = NativeConnectorPersistentState.empty
        state.user = .init(id: "owner-local", username: "local", displayName: "Local", role: "user")
        state.deviceID = "device-local"
        try NativeConnectorStateStore(stateURL: stateURL).save(state)
        let service = try NativeLocalConnectorService(
            configuration: .init(
                gatewayBaseURL: URL(string: "https://connector.example.test")!,
                stateURL: stateURL
            ),
            ticketProvider: CustomPluginRejectingTicketProvider()
        )

        let inspection = try await service.inspectLocalPlugin(atPath: source.path)
        #expect(inspection.components.first?.toolNames == ["ping"])
        await #expect(throws: NativeConnectorError.self) {
            try await service.installLocalPlugin(
                atPath: source.path,
                expectedFingerprint: String(repeating: "0", count: 64)
            )
        }
        try await service.installLocalPlugin(
            atPath: source.path,
            expectedFingerprint: inspection.fingerprint
        )
        var installed = try await service.installedAgentPlugins(ownerUserID: "owner-local")
        #expect(installed.map(\.componentKey) == ["local-fixture"])

        let catalog = try await service.fetchPlugins(refresh: true)
        let visible = try #require(catalog.first(where: { $0.displayName == "Local Fixture" }))
        #expect(visible.runtimeStatus == .ready)
        #expect(visible.runtimeToolCount == 1)
        #expect(visible.runtimeLastCheckedAt != nil)
        #expect(visible.runtimeError == nil)

        let restored = try NativeConnectorStateStore(stateURL: stateURL).load()
        let record = try #require(restored.installedPluginRecords?.values.first)
        try Data("tampered".utf8).write(
            to: URL(fileURLWithPath: record.installationPath)
                .appendingPathComponent("chatos.plugin.json"),
            options: .atomic
        )
        installed = try await service.installedAgentPlugins(ownerUserID: "owner-local")
        #expect(installed.isEmpty)
    }

    @Test("portable Agent Plugin skill-only packages import and become selectable")
    func portableSkillOnlyPluginImports() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("PortableAgentPlugin-\(UUID().uuidString)", isDirectory: true)
        let source = root.appendingPathComponent("source", isDirectory: true)
        let skill = source.appendingPathComponent("skills/hello", isDirectory: true)
        try FileManager.default.createDirectory(at: skill, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try Data("""
        {
          "$schema": "https://agent-plugins.org/schemas/1.0.0/plugin.schema.json",
          "name": "portable-hello",
          "version": "1.2.3",
          "description": "Portable skill fixture",
          "extensions": {"com.openai": {"interface": {"displayName": "Portable Hello"}}}
        }
        """.utf8).write(to: source.appendingPathComponent("plugin.json"))
        try Data("""
        ---
        name: hello
        description: Greet the user using the portable plugin workflow.
        ---
        Greet the user warmly.
        """.utf8).write(to: skill.appendingPathComponent("SKILL.md"))

        let stateURL = root.appendingPathComponent("state.json")
        var state = NativeConnectorPersistentState.empty
        state.user = .init(id: "owner-portable", username: "portable", displayName: "Portable", role: "user")
        state.deviceID = "device-portable"
        try NativeConnectorStateStore(stateURL: stateURL).save(state)
        let service = try NativeLocalConnectorService(
            configuration: .init(
                gatewayBaseURL: URL(string: "https://connector.example.test")!,
                stateURL: stateURL
            ),
            ticketProvider: CustomPluginRejectingTicketProvider()
        )

        let inspection = try await service.inspectLocalPlugin(atPath: source.path)
        #expect(inspection.displayName == "Portable Hello")
        #expect(inspection.version == "1.2.3")
        #expect(inspection.sourceSummary.contains("Agent Plugin"))
        #expect(inspection.components == [.init(
            componentKey: "hello",
            displayName: "hello",
            kind: .skill,
            toolNames: []
        )])
        try await service.installLocalPlugin(
            atPath: source.path,
            expectedFingerprint: inspection.fingerprint
        )
        let installed = try await service.installedAgentPlugins(ownerUserID: "owner-portable")
        #expect(installed.count == 1)
        #expect(installed.first?.componentKey == NativeInstalledAgentPlugin.skillsOnlyComponentKey)
        #expect(installed.first?.displayName == "Portable Hello")

        let catalog = try await service.fetchPlugins(refresh: true)
        let visible = try #require(catalog.first(where: { $0.displayName == "Portable Hello" }))
        #expect(visible.runtimeStatus == nil)
        #expect(visible.runtimeToolCount == nil)
    }

    @Test("Codex compatibility plugins import their .mcp.json stdio servers")
    func codexPluginMCPImports() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("CodexPluginImport-\(UUID().uuidString)", isDirectory: true)
        let source = root.appendingPathComponent("source", isDirectory: true)
        let manifestFolder = source.appendingPathComponent(".codex-plugin", isDirectory: true)
        try FileManager.default.createDirectory(at: manifestFolder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try Data("""
        {"name":"codex-fixture","version":"2.0.0","description":"Codex fixture","displayName":"Codex Fixture"}
        """.utf8).write(to: manifestFolder.appendingPathComponent("plugin.json"))
        try Data("""
        {"mcpServers":{"fixture":{"command":"node","args":["${PLUGIN_ROOT}/server.js"]}}}
        """.utf8).write(to: source.appendingPathComponent(".mcp.json"))
        try Data("""
        const readline = require("node:readline");
        const lines = readline.createInterface({ input: process.stdin });
        lines.on("line", (line) => {
          const request = JSON.parse(line);
          if (request.id === undefined) return;
          let result = {};
          if (request.method === "initialize") {
            result = { protocolVersion: "2024-11-05", capabilities: {}, serverInfo: { name: "codex-fixture", version: "2" } };
          } else if (request.method === "tools/list") {
            result = { tools: [{ name: "ping", description: "Ping", inputSchema: { type: "object", properties: {} } }] };
          }
          process.stdout.write(JSON.stringify({ jsonrpc: "2.0", id: request.id, result }) + "\\n");
        });
        """.utf8).write(to: source.appendingPathComponent("server.js"))

        let stateURL = root.appendingPathComponent("state.json")
        var state = NativeConnectorPersistentState.empty
        state.user = .init(id: "owner-codex", username: "codex", displayName: "Codex", role: "user")
        state.deviceID = "device-codex"
        try NativeConnectorStateStore(stateURL: stateURL).save(state)
        let service = try NativeLocalConnectorService(
            configuration: .init(
                gatewayBaseURL: URL(string: "https://connector.example.test")!,
                stateURL: stateURL
            ),
            ticketProvider: CustomPluginRejectingTicketProvider()
        )

        let inspection = try await service.inspectLocalPlugin(atPath: source.path)
        #expect(inspection.sourceSummary.contains("Codex Plugin"))
        #expect(inspection.components.first?.kind == .mcp)
        #expect(inspection.components.first?.toolNames == ["ping"])
    }

    @Test("a weak root manifest cannot hide a valid Codex Hook manifest")
    func codexHookManifestFallbackAndPreflight() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("CodexHookImport-\(UUID().uuidString)", isDirectory: true)
        let source = root.appendingPathComponent("source", isDirectory: true)
        let manifestFolder = source.appendingPathComponent(".codex-plugin", isDirectory: true)
        let hookFolder = source.appendingPathComponent("hooks", isDirectory: true)
        try FileManager.default.createDirectory(at: manifestFolder, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: hookFolder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try Data(#"{"name":"shadow-only"}"#.utf8)
            .write(to: source.appendingPathComponent("plugin.json"))
        try Data("""
        {
          "name": "generic-hook-fixture",
          "version": "5.3.2",
          "hooks": "./hooks/codex-hooks.json",
          "interface": {"displayName": "Generic Hook Fixture"}
        }
        """.utf8).write(to: manifestFolder.appendingPathComponent("plugin.json"))
        let command = "node -e \"process.stdout.write('{}')\""
        let hookDocument: [String: Any] = ["hooks": [
            "SessionStart": [[
                "matcher": "startup|resume|clear|compact",
                "hooks": [[
                    "type": "command",
                    "command": command,
                    "timeout": 5,
                    "async": true,
                    "statusMessage": "Loading mode",
                ]],
            ]],
            "SubagentStart": [["hooks": [[
                "type": "command", "command": "node subagent.js",
            ]]]],
            "UserPromptSubmit": [["hooks": [[
                "type": "command", "command": "node tracker.js",
            ]]]],
        ]]
        try JSONSerialization.data(withJSONObject: hookDocument, options: [.sortedKeys])
            .write(to: hookFolder.appendingPathComponent("codex-hooks.json"))

        let stateURL = root.appendingPathComponent("state.json")
        var state = NativeConnectorPersistentState.empty
        state.user = .init(id: "owner-hook", username: "hook", displayName: "Hook", role: "user")
        state.deviceID = "device-hook"
        try NativeConnectorStateStore(stateURL: stateURL).save(state)
        let service = try NativeLocalConnectorService(
            configuration: .init(
                gatewayBaseURL: URL(string: "https://connector.example.test")!,
                stateURL: stateURL
            ),
            ticketProvider: CustomPluginRejectingTicketProvider()
        )

        let inspection = try await service.inspectLocalPlugin(atPath: source.path)
        #expect(inspection.displayName == "Generic Hook Fixture")
        #expect(inspection.version == "5.3.2")
        #expect(inspection.sourceSummary.contains("Codex Plugin"))
        #expect(inspection.sourceSummary.contains(".codex-plugin/plugin.json"))
        let hook = try #require(inspection.components.first(where: { $0.kind == .hook }))
        #expect(hook.hookDialect == "codex")
        #expect(hook.hookEvents == ["SessionStart", "SubagentStart", "UserPromptSubmit"])
        #expect(hook.hookAsyncEvents == ["SessionStart"])
        #expect(hook.hookCommands.count == 3)
        #expect(hook.hookCommands.first == command)
        #expect(hook.hookRuntimes.count == 1)
        #expect(hook.hookRuntimes.first?.hasPrefix("node: /") == true)
        #expect(inspection.requestedPermissions == ["process.spawn", "workspace.read"])

        try await service.installLocalPlugin(
            atPath: source.path,
            expectedFingerprint: inspection.fingerprint
        )
        let trustedState = try NativeConnectorStateStore(stateURL: stateURL).load()
        let trust = try #require(trustedState.pluginHookTrustRecords?.values.first)
        #expect(trust.ownerUserID == "owner-hook")
        #expect(trust.artifactSHA256.count == 64)
        #expect(trust.normalizedHookSHA256.count == 64)
        #expect(trust.commandSHA256.count == 64)
        #expect(trust.permissionSnapshotSHA256.count == 64)
        #expect(trust.permissions == ["process.spawn", "workspace.read"])
        #expect(trust.hooks.count == 3)
        #expect(trust.hooks.filter(\.isAsync).map(\.event) == ["SessionStart"])

        let host = HookBundleHostStub()
        await service.setLocalAgentCompanionServices(
            host: host,
            conversation: nil,
            messageTasks: nil,
            askUser: nil
        )
        let published = await host.publishedBundles()
        #expect(published.count == 1)
        #expect(published.first?["bundle_id"] == trust.bundleID)
        #expect(published.first?["artifact_sha256"] == trust.artifactSHA256)
        #expect(await host.publishedAsyncFlags() == [true, false, false])
        #expect(await host.activeBundleIDs() == [trust.bundleID])

        try Data(#"{"hooks":{"SessionStart":[{"hooks":[{"type":"command","command":"node changed.js"}]}]}}"#.utf8)
            .write(to: URL(fileURLWithPath: trust.installationRoot, isDirectory: true)
                .appendingPathComponent("hooks/codex-hooks.json"))
        let postTamperHost = HookBundleHostStub()
        await service.setLocalAgentCompanionServices(
            host: postTamperHost,
            conversation: nil,
            messageTasks: nil,
            askUser: nil
        )
        #expect(await postTamperHost.publishedBundles().isEmpty)
        #expect(await postTamperHost.activeBundleIDs().isEmpty)

        let catalog = try await service.fetchPlugins(refresh: true)
        let installed = try #require(catalog.first(where: { $0.pluginID == trust.pluginID }))
        #expect(installed.installationIssue != nil)
    }

    @Test("Hook upgrades replace trust, bind permission changes, and uninstall cleans all state")
    func hookUpgradeTrustAndUninstallLifecycle() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("HookUpgradeLifecycle-\(UUID().uuidString)", isDirectory: true)
        let source = root.appendingPathComponent("source", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let stateURL = root.appendingPathComponent("state.json")
        try Self.writeInitialState(to: stateURL, ownerUserID: "owner-hook-upgrade")
        let configuration = NativeConnectorConfiguration(
            gatewayBaseURL: URL(string: "https://connector.example.test")!,
            stateURL: stateURL
        )
        let service = try NativeLocalConnectorService(
            configuration: configuration,
            ticketProvider: CustomPluginRejectingTicketProvider()
        )

        try Self.writeNativeHookFixture(
            at: source,
            version: "1.0.0",
            command: "node hooks/first.js",
            permissions: ["workspace.read"]
        )
        let firstInspection = try await service.inspectLocalPlugin(atPath: source.path)
        try await service.installLocalPlugin(
            atPath: source.path,
            expectedFingerprint: firstInspection.fingerprint
        )
        let firstState = try NativeConnectorStateStore(stateURL: stateURL).load()
        let firstRecord = try #require(firstState.installedPluginRecords?.values.first)
        let firstTrust = try #require(firstState.pluginHookTrustRecords?.values.first)

        let host = HookBundleHostStub()
        await service.setLocalAgentCompanionServices(
            host: host,
            conversation: nil,
            messageTasks: nil,
            askUser: nil
        )
        #expect(await host.activeBundleIDs() == [firstTrust.bundleID])

        try Self.writeNativeHookFixture(
            at: source,
            version: "2.0.0",
            command: "node hooks/second.js",
            permissions: ["workspace.read", "network.client"]
        )
        let secondInspection = try await service.inspectLocalPlugin(atPath: source.path)
        try await service.installLocalPlugin(
            atPath: source.path,
            expectedFingerprint: secondInspection.fingerprint
        )

        let secondState = try NativeConnectorStateStore(stateURL: stateURL).load()
        let secondRecord = try #require(secondState.installedPluginRecords?[firstRecord.pluginID])
        let secondTrust = try #require(secondState.pluginHookTrustRecords?.values.first)
        #expect(secondState.pluginHookTrustRecords?.count == 1)
        #expect(secondRecord.version == "2.0.0")
        #expect(secondRecord.releaseID != firstRecord.releaseID)
        #expect(secondRecord.artifactSHA256 != firstRecord.artifactSHA256)
        #expect(secondTrust.bundleID != firstTrust.bundleID)
        #expect(secondTrust.commandSHA256 != firstTrust.commandSHA256)
        #expect(secondTrust.permissionSnapshotSHA256 != firstTrust.permissionSnapshotSHA256)
        #expect(secondTrust.permissions == ["network.client", "process.spawn", "workspace.read"])
        #expect(!FileManager.default.fileExists(atPath: firstRecord.installationPath))
        #expect(FileManager.default.fileExists(atPath: secondRecord.installationPath))
        #expect(await host.activeBundleIDs() == [secondTrust.bundleID])
        try Self.requireNoCustomPluginTransactionResidue(
            in: stateURL.deletingLastPathComponent().appendingPathComponent("Plugins")
        )

        var policyDriftState = secondState
        var policyDriftTrust = secondTrust
        policyDriftTrust.runnerPolicyVersion &+= 1
        policyDriftState.pluginHookTrustRecords = [policyDriftTrust.bundleID: policyDriftTrust]
        try NativeConnectorStateStore(stateURL: stateURL).save(policyDriftState)
        let policyDriftService = try NativeLocalConnectorService(
            configuration: configuration,
            ticketProvider: CustomPluginRejectingTicketProvider()
        )
        let policyDriftHost = HookBundleHostStub()
        await policyDriftService.setLocalAgentCompanionServices(
            host: policyDriftHost,
            conversation: nil,
            messageTasks: nil,
            askUser: nil
        )
        #expect(await policyDriftHost.publishedBundles().isEmpty)
        #expect(await policyDriftHost.activeBundleIDs().isEmpty)

        try NativeConnectorStateStore(stateURL: stateURL).save(secondState)
        let uninstallService = try NativeLocalConnectorService(
            configuration: configuration,
            ticketProvider: CustomPluginRejectingTicketProvider()
        )
        let uninstallHost = HookBundleHostStub()
        await uninstallService.setLocalAgentCompanionServices(
            host: uninstallHost,
            conversation: nil,
            messageTasks: nil,
            askUser: nil
        )
        try await uninstallService.uninstallPlugin(id: firstRecord.pluginID)
        let uninstalledState = try NativeConnectorStateStore(stateURL: stateURL).load()
        #expect(uninstalledState.installedPluginRecords?[firstRecord.pluginID] == nil)
        #expect(uninstalledState.pluginHookTrustRecords?.isEmpty != false)
        #expect(!uninstalledState.installedPluginIDs.contains(firstRecord.pluginID))
        #expect(!FileManager.default.fileExists(atPath: secondRecord.installationPath))
        #expect(await uninstallHost.activeBundleIDs().isEmpty)
    }

    @Test("Hook sync retries the complete desired set instead of activating a partial set")
    func hookSyncDoesNotActivatePartialSetAfterTransientPublishFailure() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("HookAtomicSync-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let stateURL = root.appendingPathComponent("state.json")
        try Self.writeInitialState(to: stateURL, ownerUserID: "owner-hook-atomic-sync")
        let service = try NativeLocalConnectorService(
            configuration: .init(
                gatewayBaseURL: URL(string: "https://connector.example.test")!,
                stateURL: stateURL
            ),
            ticketProvider: CustomPluginRejectingTicketProvider()
        )
        for index in 1...2 {
            let source = root.appendingPathComponent("source-\(index)", isDirectory: true)
            try Self.writeNativeHookFixture(
                at: source,
                name: "hook-atomic-sync-\(index)",
                version: "1.0.0",
                command: "node hooks/hook-\(index).js",
                permissions: ["workspace.read"]
            )
            let inspection = try await service.inspectLocalPlugin(atPath: source.path)
            try await service.installLocalPlugin(
                atPath: source.path,
                expectedFingerprint: inspection.fingerprint
            )
        }
        let expected = try #require(
            NativeConnectorStateStore(stateURL: stateURL).load().pluginHookTrustRecords
        ).keys.sorted()
        #expect(expected.count == 2)

        let host = HookBundleHostStub(failFirstPutRequests: 1)
        await service.setLocalAgentCompanionServices(
            host: host,
            conversation: nil,
            messageTasks: nil,
            askUser: nil
        )

        #expect(await host.activeBundleIDs() == expected)
        #expect(await host.activationHistory() == [expected])
    }

    @Test("Marketplace Hook upgrades repair a stale previous-Release trust binding")
    func marketplaceHookUpgradeRepairsStaleReleaseTrust() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("MarketplaceHookUpgrade-\(UUID().uuidString)", isDirectory: true)
        let source = root.appendingPathComponent("source", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let stateURL = root.appendingPathComponent("state.json")
        try Self.writeInitialState(to: stateURL, ownerUserID: "owner-marketplace-hook")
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
            command: "node hooks/first.js",
            permissions: ["workspace.read"]
        )
        let inspection = try await initialService.inspectLocalPlugin(atPath: source.path)
        try await initialService.installLocalPlugin(
            atPath: source.path,
            expectedFingerprint: inspection.fingerprint
        )
        var staleState = try NativeConnectorStateStore(stateURL: stateURL).load()
        let oldRecord = try #require(staleState.installedPluginRecords?.values.first)
        let oldTrust = try #require(staleState.pluginHookTrustRecords?.values.first)

        try Self.writeNativeHookFixture(
            at: source,
            version: "2.0.0",
            command: "node hooks/second.js",
            permissions: ["workspace.read", "network.client"]
        )
        let pluginDirectory = URL(
            fileURLWithPath: oldRecord.installationPath,
            isDirectory: true
        ).deletingLastPathComponent()
        try FileManager.default.removeItem(at: pluginDirectory)
        try FileManager.default.createDirectory(
            at: pluginDirectory,
            withIntermediateDirectories: true
        )
        let newInstallation = pluginDirectory.appendingPathComponent("2.0.0", isDirectory: true)
        try FileManager.default.copyItem(at: source, to: newInstallation)
        let files = try NativePluginInstallationIntegrity.snapshot(
            installationURL: newInstallation,
            maximumFiles: 100,
            maximumBytes: 1_024 * 1_024
        )
        let newRecord = NativeInstalledPluginRecord(
            pluginID: oldRecord.pluginID,
            releaseID: "marketplace-release-2",
            version: "2.0.0",
            artifactSHA256: NativePluginInstaller.snapshotFingerprint(files),
            installationPath: newInstallation.path,
            installedAt: "2026-11-26T09:18:27Z",
            pluginKey: "fixture@chatos-marketplace",
            packageFileSHA256: files
        )
        staleState.installedPluginRecords?[oldRecord.pluginID] = newRecord
        try NativeConnectorStateStore(stateURL: stateURL).save(staleState)

        let repairedService = try NativeLocalConnectorService(
            configuration: configuration,
            ticketProvider: CustomPluginRejectingTicketProvider()
        )
        let host = HookBundleHostStub()
        await repairedService.setLocalAgentCompanionServices(
            host: host,
            conversation: nil,
            messageTasks: nil,
            askUser: nil
        )

        let repairedState = try NativeConnectorStateStore(stateURL: stateURL).load()
        let repairedTrust = try #require(repairedState.pluginHookTrustRecords?.values.first)
        #expect(repairedState.pluginHookTrustRecords?.count == 1)
        #expect(repairedTrust.bundleID != oldTrust.bundleID)
        #expect(repairedTrust.releaseID == newRecord.releaseID)
        #expect(repairedTrust.artifactSHA256 == newRecord.artifactSHA256)
        #expect(repairedTrust.installationRoot == newRecord.installationPath)
        #expect(repairedTrust.commandSHA256 != oldTrust.commandSHA256)
        #expect(repairedTrust.permissions == ["network.client", "process.spawn", "workspace.read"])
        #expect(await host.activeBundleIDs() == [repairedTrust.bundleID])
    }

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

    @Test(
        "REA 6.5.0 completes inspect, fingerprinted install, persistence and Main Chat component discovery",
        .enabled(if: ProcessInfo.processInfo.environment["CHATOS_REA_INTEGRATION"] == "1")
    )
    func reaEndToEndInstallation() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("REAInstallation-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let stateURL = root.appendingPathComponent("state.json")
        var state = NativeConnectorPersistentState.empty
        state.user = .init(id: "owner-rea", username: "rea", displayName: "REA", role: "user")
        state.deviceID = "device-rea"
        try NativeConnectorStateStore(stateURL: stateURL).save(state)
        let service = try NativeLocalConnectorService(
            configuration: .init(
                gatewayBaseURL: URL(string: "https://connector.example.test")!,
                stateURL: stateURL
            ),
            ticketProvider: CustomPluginRejectingTicketProvider()
        )
        let restrictedDraft = LocalConnectorCustomMCPDraft(
            displayName: "REA",
            description: "Reverse engineer anything from your terminal or agent with one CLI and MCP server.",
            componentKey: "rea",
            packageName: "rea-agents",
            packageVersion: "6.5.0",
            binaryName: "rea",
            arguments: ["mcp"],
            accessProfile: .restricted
        )
        let restrictedInspection = try await service.inspectCustomMCP(restrictedDraft)
        try await service.installCustomMCP(
            restrictedDraft,
            expectedFingerprint: restrictedInspection.fingerprint
        )

        let draft = LocalConnectorCustomMCPDraft(
            displayName: "REA",
            description: "Reverse engineer anything from your terminal or agent with one CLI and MCP server.",
            componentKey: "rea",
            packageName: "rea-agents",
            packageVersion: "6.5.0",
            binaryName: "rea",
            arguments: ["mcp"],
            accessProfile: .developerAnalysis
        )

        let inspection = try await service.inspectCustomMCP(draft)
        let component = try #require(inspection.components.first)
        #expect(inspection.version == "6.5.0")
        #expect(component.componentKey == "rea")
        #expect(component.toolNames.count >= 200)
        #expect(component.toolNames.count <= NativeLocalConnectorService.maximumAgentPluginToolCount)
        #expect(component.toolNames.contains("binary_session"))

        try await service.installCustomMCP(
            draft,
            expectedFingerprint: inspection.fingerprint
        )
        let installed = try await service.installedAgentPlugins(ownerUserID: "owner-rea")
        #expect(installed.count == 1)
        #expect(installed.first?.componentKey == "rea")
        #expect(installed.first?.displayName == "REA")

        let catalog = try await service.fetchPlugins(refresh: true)
        let installedPluginID = try recordPluginID(in: stateURL)
        let visibleREA = try #require(catalog.first(where: { $0.pluginID == installedPluginID }))
        #expect(visibleREA.runtimeStatus == .ready)
        #expect((visibleREA.runtimeToolCount ?? 0) >= 200)
        #expect(visibleREA.runtimeLastCheckedAt != nil)
        #expect(visibleREA.runtimeError == nil)

        let restored = try NativeConnectorStateStore(stateURL: stateURL).load()
        let record = try #require(restored.installedPluginRecords?.values.first)
        #expect(record.source == .customMCP)
        #expect(record.version == "6.5.0")
        #expect(NativePluginInstallationIntegrity.status(record: record) == .verified)
        let manifest = try NativePluginManifestLoader.loadManifest(
            from: URL(fileURLWithPath: record.installationPath, isDirectory: true)
                .appendingPathComponent("chatos.plugin.json")
        )
        #expect(Set(manifest.permissions.map(\.permission)).contains(
            "system.developer-tools.read"
        ))
    }

    private static func installOfflineREAFixture(in packageRoot: URL) async throws {
        let request = try JSONSerialization.jsonObject(
            with: Data(contentsOf: packageRoot.appendingPathComponent("package.json"))
        ) as? [String: Any]
        let dependencies = request?["dependencies"] as? [String: String]
        guard dependencies == ["rea-agents": "6.5.0"] else {
            throw NativeConnectorError.pluginInstallation(
                "离线 npm fixture 收到了非固定版本的安装请求"
            )
        }
        let dependencyRoot = packageRoot
            .appendingPathComponent("node_modules/rea-agents", isDirectory: true)
        let executableRoot = dependencyRoot.appendingPathComponent("dist", isDirectory: true)
        try FileManager.default.createDirectory(
            at: executableRoot,
            withIntermediateDirectories: true
        )
        try Data("""
        {
          "name": "rea-agents",
          "version": "6.5.0",
          "description": "Offline REA integration fixture",
          "bin": {"rea": "dist/rea.js"}
        }
        """.utf8).write(
            to: dependencyRoot.appendingPathComponent("package.json"),
            options: .atomic
        )
        try Data("""
        const readline = require("node:readline");
        const lines = readline.createInterface({ input: process.stdin });
        lines.on("line", (line) => {
          const request = JSON.parse(line);
          if (request.id === undefined) return;
          let result = {};
          if (request.method === "initialize") {
            result = {
              protocolVersion: "2024-11-05",
              capabilities: { tools: {} },
              serverInfo: { name: "rea", version: "6.5.0" }
            };
          } else if (request.method === "tools/list") {
            result = { tools: [
              { name: "binary_session", description: "Inspect a binary", inputSchema: { type: "object", properties: {} } },
              { name: "runtime_snapshot", description: "Inspect a runtime", inputSchema: { type: "object", properties: {} } },
              { name: "web_session", description: "Inspect a browser session", inputSchema: { type: "object", properties: {} } }
            ] };
          }
          process.stdout.write(JSON.stringify({ jsonrpc: "2.0", id: request.id, result }) + "\\n");
        });
        """.utf8).write(
            to: executableRoot.appendingPathComponent("rea.js"),
            options: .atomic
        )
    }

    private func recordPluginID(in stateURL: URL) throws -> String {
        let restored = try NativeConnectorStateStore(stateURL: stateURL).load()
        return try #require(restored.installedPluginRecords?.values.first?.pluginID)
    }

    private static func writeInitialState(to stateURL: URL, ownerUserID: String) throws {
        var state = NativeConnectorPersistentState.empty
        state.user = .init(
            id: ownerUserID,
            username: ownerUserID,
            displayName: ownerUserID,
            role: "user"
        )
        state.deviceID = "device-\(ownerUserID)"
        try NativeConnectorStateStore(stateURL: stateURL).save(state)
    }

    private static func writeNativeHookFixture(
        at source: URL,
        name: String = "hook-upgrade-fixture",
        version: String,
        command: String,
        permissions: [String]
    ) throws {
        if FileManager.default.fileExists(atPath: source.path) {
            try FileManager.default.removeItem(at: source)
        }
        let hooks = source.appendingPathComponent("hooks", isDirectory: true)
        try FileManager.default.createDirectory(at: hooks, withIntermediateDirectories: true)
        let permissionRecords = permissions.map { permission in
            [
                "permission": permission,
                "required": true,
                "components": ["lifecycle"],
            ] as [String: Any]
        }
        let manifest: [String: Any] = [
            "schemaVersion": 3,
            "name": name,
            "version": version,
            "description": "Hook upgrade transaction fixture",
            "hooks": [[
                "componentKey": "lifecycle",
                "dialect": "codex",
                "path": "hooks/hooks.json",
            ]],
            "permissions": permissionRecords,
        ]
        try JSONSerialization.data(withJSONObject: manifest, options: [.sortedKeys])
            .write(to: source.appendingPathComponent("chatos.plugin.json"), options: .atomic)
        let hookDocument: [String: Any] = [
            "hooks": [
                "SessionStart": [[
                    "hooks": [[
                        "type": "command",
                        "command": command,
                    ]],
                ]],
            ],
        ]
        try JSONSerialization.data(withJSONObject: hookDocument, options: [.sortedKeys])
            .write(to: hooks.appendingPathComponent("hooks.json"), options: .atomic)
        let scriptName = command.split(separator: "/").last.map(String.init) ?? "hook.js"
        try Data("process.stdout.write('{}')\n".utf8)
            .write(to: hooks.appendingPathComponent(scriptName), options: .atomic)
    }

    private static func requireNoCustomPluginTransactionResidue(in pluginsRoot: URL) throws {
        let children = try FileManager.default.contentsOfDirectory(
            at: pluginsRoot,
            includingPropertiesForKeys: nil
        )
        #expect(!children.contains(where: { $0.lastPathComponent.hasPrefix(".backup-custom-") }))
        let stagingRoot = pluginsRoot.appendingPathComponent(".custom-staging", isDirectory: true)
        if FileManager.default.fileExists(atPath: stagingRoot.path) {
            #expect(try FileManager.default.contentsOfDirectory(atPath: stagingRoot.path).isEmpty)
        }
    }
}

private enum CustomPluginPersistenceFixtureError: Error {
    case rejected
}

private struct CustomPluginRejectingTicketProvider: LocalConnectorPairingTicketProviding {
    func issueLocalConnectorPairingTicket() async throws -> String {
        throw URLError(.userAuthenticationRequired)
    }
}

private actor HookBundleHostStub: LocalAgentHostClientServicing {
    private var bundles: [[String: String]] = []
    private var activeIDs: [String] = []
    private var activations: [[String]] = []
    private var asyncFlags: [Bool] = []
    private var remainingPutFailures: Int

    init(failFirstPutRequests: Int = 0) {
        remainingPutFailures = failFirstPutRequests
    }

    func start(ownerUserID: String) async throws {}
    func stop() async {}

    func request(command: Data) async throws -> Data {
        let object = try #require(
            JSONSerialization.jsonObject(with: command) as? [String: Any]
        )
        if object["type"] as? String == "set_active_plugin_hook_bundles" {
            let bundleIDs = object["bundle_ids"] as? [String] ?? []
            activeIDs = bundleIDs.sorted()
            activations.append(activeIDs)
            return try JSONSerialization.data(withJSONObject: [
                "type": "active_plugin_hook_bundles_updated",
                "active_bundle_ids": activeIDs,
            ])
        }
        guard object["type"] as? String == "put_plugin_hook_bundle",
              let bundle = object["bundle"] as? [String: Any],
              let bundleID = bundle["bundle_id"] as? String else {
            throw NativeConnectorError.pluginInstallation("unexpected Hook Host command")
        }
        if remainingPutFailures > 0 {
            remainingPutFailures -= 1
            throw NativeConnectorError.pluginInstallation("transient Hook Host write failure")
        }
        bundles.append([
            "bundle_id": bundleID,
            "artifact_sha256": bundle["artifact_sha256"] as? String ?? "",
        ])
        asyncFlags = (bundle["hooks"] as? [[String: Any]] ?? []).map {
            $0["is_async"] as? Bool ?? false
        }
        return try JSONSerialization.data(withJSONObject: [
            "type": "plugin_hook_bundle",
            "bundle": ["bundle_id": bundleID],
        ])
    }

    func publishedBundles() -> [[String: String]] { bundles }
    func activeBundleIDs() -> [String] { activeIDs }
    func activationHistory() -> [[String]] { activations }
    func publishedAsyncFlags() -> [Bool] { asyncFlags }
}
