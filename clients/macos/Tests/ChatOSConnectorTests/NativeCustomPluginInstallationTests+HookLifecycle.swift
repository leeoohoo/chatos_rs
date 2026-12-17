import ChatOSCore
import Darwin
import Foundation
import Testing
@testable import ChatOSConnector

extension NativeCustomPluginInstallationTests {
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

        let catalog = try await refreshedOfflineCatalog(service)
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
}
