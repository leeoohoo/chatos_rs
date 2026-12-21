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
        #expect(imported.manifest.version == "0.1.8")
        #expect(imported.manifest.workflow?.taskPolicy == nil)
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

        let catalog = try await refreshedOfflineCatalog(restoredService)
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

    @Test("optional JEB dependencies affect only advertised tools and never the installation fingerprint")
    func partialREAInstallation() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let stateURL = root.appendingPathComponent("state.json")
        try Self.writeInitialState(to: stateURL, ownerUserID: "owner-rea")
        let service = try NativeLocalConnectorService(
            configuration: .init(gatewayBaseURL: URL(string: "https://connector.example.test")!, stateURL: stateURL),
            ticketProvider: CustomPluginRejectingTicketProvider(),
            pluginInstallerFactory: { NativePluginInstaller(rootURL: $0, npmInstall: Self.installOfflineREAFixture(in:)) }
        )
        let draft = LocalConnectorCustomMCPDraft(
            displayName: "Test", componentKey: "custom-rea", packageName: "rea-agents",
            packageVersion: "6.5.0", binaryName: "rea", arguments: ["mcp", "--test-jeb"], accessProfile: .restricted
        )
        let inspection = try await service.inspectCustomMCP(draft)
        try await service.installCustomMCP(draft, expectedFingerprint: inspection.fingerprint)
        let untouched = await service.customInstalledPlugins(forceRefresh: false)
        #expect(untouched.first?.runtimeStatus == .notChecked)
        let catalog = try await refreshedOfflineCatalog(service)
        let plugin = try #require(catalog.first)
        #expect(plugin.runtimeStatus == .partial)
        #expect(plugin.runtimeError == NativeREARequirements.permissionHint)
        #expect(plugin.runtimeToolCount == 5)
        #expect(plugin.runtimeRestrictedTools == ["inspect_jeb_client", "open_jeb_project"])
        let info = await service.installerInstalledPlugins(query: nil)
        guard case let .object(fields) = info.first else { Issue.record("Missing installation"); return }
        #expect(fields["last_runtime_status"] == .string("partial"))
        #expect(fields["restricted_tools"] == .array([.string("inspect_jeb_client"), .string("open_jeb_project")]))
        try await service.updatePluginEnabled(id: plugin.pluginID, enabled: false)
        let disabled = await service.customInstalledPlugins(forceRefresh: true)
        #expect(disabled.first?.runtimeStatus == .disabled)
        #expect(disabled.first?.runtimeError == nil)
        try await service.updatePluginEnabled(id: plugin.pluginID, enabled: true)
        let reenabled = await service.customInstalledPlugins(forceRefresh: false)
        #expect(reenabled.first?.runtimeStatus == .notChecked)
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

        let catalog = try await refreshedOfflineCatalog(service)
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
            if (process.argv.includes("--test-jeb")) {
              for (const name of ["inspect_jeb_client", "open_jeb_project"]) {
                result.tools.push({name, inputSchema: { type: "object", properties: {} }});
              }
            }
          }
          process.stdout.write(JSON.stringify({ jsonrpc: "2.0", id: request.id, result }) + "\\n");
        });
        """.utf8).write(
            to: executableRoot.appendingPathComponent("rea.js"),
            options: .atomic
        )
    }

    func refreshedOfflineCatalog(_ service: NativeLocalConnectorService) async throws -> [LocalConnectorPlugin] {
        // These fixtures reject pairing. Probe the local runtime before reading the offline catalog.
        _ = await service.customInstalledPlugins(forceRefresh: true)
        return try await service.fetchPlugins()
    }

    private func recordPluginID(in stateURL: URL) throws -> String {
        let restored = try NativeConnectorStateStore(stateURL: stateURL).load()
        return try #require(restored.installedPluginRecords?.values.first?.pluginID)
    }

    static func writeInitialState(to stateURL: URL, ownerUserID: String) throws {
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

    static func writeNativeHookFixture(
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

    static func requireNoCustomPluginTransactionResidue(in pluginsRoot: URL) throws {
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

enum CustomPluginPersistenceFixtureError: Error {
    case rejected
}

struct CustomPluginRejectingTicketProvider: LocalConnectorPairingTicketProviding {
    func issueLocalConnectorPairingTicket() async throws -> String {
        throw URLError(.userAuthenticationRequired)
    }
}

actor HookBundleHostStub: LocalAgentHostClientServicing {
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
