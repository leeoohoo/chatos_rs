import ChatOSCore
import Foundation
import Testing
@testable import ChatOSConnector

struct NativeConnectorStateStoreTests {
    @Test("corrupt connector state aborts startup before plugin cleanup")
    func corruptStateDoesNotBecomeEmptyState() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let stateURL = directory.appendingPathComponent("state.json")
        let corruptState = Data("{not-json".utf8)
        let orphan = directory.appendingPathComponent("Plugins/orphan", isDirectory: true)
        try FileManager.default.createDirectory(at: orphan, withIntermediateDirectories: true)
        try corruptState.write(to: stateURL)

        #expect(throws: DecodingError.self) {
            try NativeLocalConnectorService(
                configuration: .init(
                    gatewayBaseURL: URL(string: "https://connector.example.test")!,
                    stateURL: stateURL
                ),
                ticketProvider: ConnectorStateRejectingTicketProvider()
            )
        }
        #expect(try Data(contentsOf: stateURL) == corruptState)
        #expect(FileManager.default.fileExists(atPath: orphan.path))
    }

    @Test("offline Plugin catalog keeps installed Marketplace records visible")
    func offlinePluginCatalogRetainsMarketplaceInstallations() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        let installation = directory
            .appendingPathComponent("Plugins/marketplace/1.2.3", isDirectory: true)
        try FileManager.default.createDirectory(at: installation, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try Data("""
        {
          "schemaVersion": 3,
          "name": "offline-marketplace",
          "version": "1.2.3",
          "description": "Installed Marketplace fixture.",
          "interface": {"displayName": "Offline Marketplace"},
          "mcpServers": {},
          "skills": []
        }
        """.utf8).write(to: installation.appendingPathComponent("chatos.plugin.json"))

        let stateURL = directory.appendingPathComponent("state.json")
        let record = try nativePluginTestRecord(
            installationURL: installation,
            pluginID: "marketplace-plugin",
            releaseID: "marketplace-release",
            version: "1.2.3"
        )
        var state = NativeConnectorPersistentState.empty
        state.installedPluginIDs = [record.pluginID]
        state.installedPluginRecords = [record.pluginID: record]
        try NativeConnectorStateStore(stateURL: stateURL).save(state)
        let service = try NativeLocalConnectorService(
            configuration: .init(
                gatewayBaseURL: URL(string: "https://connector.example.test")!,
                stateURL: stateURL
            ),
            ticketProvider: ConnectorStateRejectingTicketProvider()
        )

        let plugins = try await service.fetchPlugins(refresh: false)

        let plugin = try #require(plugins.first)
        #expect(plugins.count == 1)
        #expect(plugin.pluginID == record.pluginID)
        #expect(plugin.displayName == "Offline Marketplace")
        #expect(plugin.description == "Installed Marketplace fixture.")
        #expect(plugin.installedVersion == "1.2.3")
        #expect(plugin.installed)
        #expect(plugin.source == .marketplace)
        #expect(plugin.installationIssue == nil)
    }

    @Test("explicit Plugin refresh surfaces Marketplace failures instead of pretending it succeeded")
    func explicitPluginRefreshSurfacesMarketplaceFailure() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let installation = directory
            .appendingPathComponent("Plugins/marketplace/1.2.3", isDirectory: true)
        try FileManager.default.createDirectory(at: installation, withIntermediateDirectories: true)
        try Data("""
        {
          "schemaVersion": 3,
          "name": "offline-marketplace",
          "version": "1.2.3",
          "description": "Installed Marketplace fixture.",
          "interface": {"displayName": "Offline Marketplace"},
          "mcpServers": {},
          "skills": []
        }
        """.utf8).write(to: installation.appendingPathComponent("chatos.plugin.json"))

        let stateURL = directory.appendingPathComponent("state.json")
        let record = try nativePluginTestRecord(
            installationURL: installation,
            pluginID: "marketplace-plugin",
            releaseID: "marketplace-release",
            version: "1.2.3"
        )
        var state = NativeConnectorPersistentState.empty
        state.installedPluginIDs = [record.pluginID]
        state.installedPluginRecords = [record.pluginID: record]
        try NativeConnectorStateStore(stateURL: stateURL).save(state)
        let service = try NativeLocalConnectorService(
            configuration: .init(
                gatewayBaseURL: URL(string: "https://connector.example.test")!,
                stateURL: stateURL
            ),
            ticketProvider: ConnectorStateRejectingTicketProvider()
        )

        await #expect(throws: (any Error).self) {
            _ = try await service.fetchPlugins(refresh: true)
        }
    }

    @Test
    func dynamicGatewayRequestsBypassCachedMarketplaceResponses() {
        let request = NativeConnectorGateway.dynamicRequest(
            url: URL(string: "https://connector.jgoool.com/api/plugin-management/plugins/install-sources")!
        )

        #expect(request.cachePolicy == .reloadIgnoringLocalAndRemoteCacheData)
        #expect(request.value(forHTTPHeaderField: "Cache-Control") == "no-cache, no-store")
        #expect(request.value(forHTTPHeaderField: "Pragma") == "no-cache")
    }

    @Test
    func stateRoundTripsWithoutLosingSecurityOrPluginSettings() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = NativeConnectorStateStore(stateURL: directory.appendingPathComponent("state.json"))
        var state = NativeConnectorPersistentState.empty
        state.deploymentIdentifier = "production"
        state.gatewayBaseURL = "https://connector.jgoool.com"
        state.deviceID = "device-1"
        state.deviceName = "Test Mac"
        state.gatewayConnectionEnabled = false
        state.developerMode = true
        state.sandboxEnabled = false
        state.permissionProfileID = ":read-only"
        state.networkAccess = "restricted"
        state.installedPluginIDs = ["plugin-a"]
        state.commandApprovalModelConfigID = "approval-model"
        state.commandApprovalThinkingLevel = "high"
        state.installedPluginRecords = [
            "plugin-a": .init(
                pluginID: "plugin-a",
                releaseID: "release-a",
                version: "1.2.3",
                artifactSHA256: String(repeating: "a", count: 64),
                installationPath: "/tmp/plugin-a/1.2.3",
                installedAt: "2026-08-25T00:00:00Z",
                pluginKey: "plugin-a@official"
            ),
        ]
        state.pluginPreferences = ["plugin-a": false]
        state.localAgentCapabilityRevisionsByModelConfigID = [
            "model-gpt": "managed-prompt-revision-7",
        ]
        state.localAgentPromptBundleVersion = 7
        state.localAgentTaskSkillChecksum = "sha256:task-skill-7"
        state.workspaces = [
            .init(id: "workspace-1", alias: "Project", absoluteRoot: "/tmp/project", fingerprint: "abc")
        ]

        try store.save(state)
        let restored = try store.load()

        #expect(restored.deploymentIdentifier == "production")
        #expect(restored.gatewayBaseURL == "https://connector.jgoool.com")
        #expect(restored.deviceID == "device-1")
        #expect(restored.deviceName == "Test Mac")
        #expect(restored.gatewayConnectionEnabled == false)
        #expect(restored.developerMode)
        #expect(!restored.sandboxEnabled)
        #expect(restored.permissionProfileID == ":read-only")
        #expect(restored.networkAccess == "restricted")
        #expect(restored.installedPluginIDs == ["plugin-a"])
        #expect(restored.commandApprovalModelConfigID == "approval-model")
        #expect(restored.commandApprovalThinkingLevel == "high")
        #expect(restored.installedPluginRecords?["plugin-a"]?.version == "1.2.3")
        #expect(restored.installedPluginRecords?["plugin-a"]?.pluginKey == "plugin-a@official")
        #expect(restored.pluginPreferences["plugin-a"] == false)
        #expect(
            restored.localAgentCapabilityRevisionsByModelConfigID?["model-gpt"]
                == "managed-prompt-revision-7"
        )
        #expect(restored.localAgentPromptBundleVersion == 7)
        #expect(restored.localAgentTaskSkillChecksum == "sha256:task-skill-7")
        #expect(restored.workspaces.first?.absoluteRoot == "/tmp/project")
    }

    @Test
    func connectorPairingIsScopedToOneDeployment() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let stateURL = directory.appendingPathComponent("state.json")
        var state = NativeConnectorPersistentState.empty
        state.deploymentIdentifier = "local"
        state.gatewayBaseURL = "http://127.0.0.1:9080/api/connector"
        state.deviceID = "device-local"
        try NativeConnectorStateStore(stateURL: stateURL).save(state)

        let service = try NativeLocalConnectorService(
            configuration: .init(
                gatewayBaseURL: URL(string: "https://connector.jgoool.com")!,
                stateURL: stateURL,
                deploymentIdentifier: "production"
            ),
            ticketProvider: ConnectorStateRejectingTicketProvider()
        )

        let matches = await service.pairingMatchesCurrentDeployment
        #expect(!matches)
    }

    @Test
    func loginCanRenewOnlyTheMatchingAccountsExistingDevice() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let stateURL = directory.appendingPathComponent("state.json")
        var state = NativeConnectorPersistentState.empty
        state.deploymentIdentifier = "production"
        state.gatewayBaseURL = "https://connector.jgoool.com"
        state.deviceID = "device-existing"
        state.user = .init(id: "alice", username: "alice", displayName: "Alice", role: "user")
        try NativeConnectorStateStore(stateURL: stateURL).save(state)

        let service = try NativeLocalConnectorService(
            configuration: .init(
                gatewayBaseURL: URL(string: "https://connector.jgoool.com")!,
                stateURL: stateURL,
                deploymentIdentifier: "production"
            ),
            ticketProvider: ConnectorStateRejectingTicketProvider()
        )

        #expect(await service.canReuseExistingPairing(ownerUserID: "alice"))
        #expect(!(await service.canReuseExistingPairing(ownerUserID: "bob")))
    }

    @Test
    func missingOrForbiddenServerDeviceIsRecreatedButOtherFailuresAreNot() {
        #expect(NativeLocalConnectorService.deviceMustBeRecreated(
            after: .server(status: 404, message: "missing")
        ))
        #expect(NativeLocalConnectorService.deviceMustBeRecreated(
            after: .server(status: 403, message: "forbidden")
        ))
        #expect(!NativeLocalConnectorService.deviceMustBeRecreated(
            after: .server(status: 500, message: "offline")
        ))
        #expect(!NativeLocalConnectorService.deviceMustBeRecreated(after: .notPaired))
    }

    @Test
    func stalePluginIdentityMigratesToRepublishedCatalogEntryByArtifact() throws {
        var state = NativeConnectorPersistentState.empty
        state.installedPluginIDs = ["old-plugin-id"]
        state.pluginPreferences = ["old-plugin-id": false]
        state.installedPluginRecords = [
            "old-plugin-id": .init(
                pluginID: "old-plugin-id",
                releaseID: "old-release-id",
                version: "0.1.6",
                artifactSHA256: String(repeating: "a", count: 64),
                installationPath: "/tmp/browser/0.1.6",
                installedAt: "2026-08-25T00:00:00Z"
            ),
        ]
        let source = GatewayPluginSourceDTO(
            catalog: GatewayPluginCatalogDTO(
                id: "current-plugin-id",
                displayName: "Browser CDP",
                name: "chatos-browser-cdp",
                description: nil,
                publisher: nil,
                interface: nil
            ),
            release: GatewayPluginReleaseDTO(
                id: "current-release-id",
                version: "0.1.6",
                artifactSHA256: String(repeating: "a", count: 64),
                npmPackage: nil
            ),
            preference: nil
        )

        let changed = NativeLocalConnectorService.reconcileInstalledPluginIdentities(
            state: &state,
            sources: [source]
        )

        #expect(changed)
        #expect(state.installedPluginIDs == ["current-plugin-id"])
        #expect(state.installedPluginRecords?["old-plugin-id"] == nil)
        #expect(state.installedPluginRecords?["current-plugin-id"]?.pluginID == "current-plugin-id")
        #expect(state.installedPluginRecords?["current-plugin-id"]?.releaseID == "current-release-id")
        #expect(state.pluginPreferences["old-plugin-id"] == nil)
        #expect(state.pluginPreferences["current-plugin-id"] == false)
    }

    @Test
    func stablePluginKeySelectsTheCorrectCatalogEntryWhenArtifactsCollide() throws {
        var state = NativeConnectorPersistentState.empty
        state.installedPluginIDs = ["old-computer-use-id"]
        state.installedPluginRecords = [
            "old-computer-use-id": .init(
                pluginID: "old-computer-use-id",
                releaseID: "old-release-id",
                version: "0.8.11",
                artifactSHA256: String(repeating: "c", count: 64),
                installationPath: "/tmp/computer-use/0.8.11",
                installedAt: "2026-08-25T00:00:00Z",
                pluginKey: "open-computer-use@chatos-marketplace"
            ),
        ]
        let sources = [
            GatewayPluginSourceDTO(
                catalog: GatewayPluginCatalogDTO(
                    id: "unrelated-plugin-id",
                    displayName: "Unrelated",
                    name: "unrelated",
                    description: nil,
                    publisher: nil,
                    interface: nil,
                    pluginKey: "unrelated@chatos-marketplace"
                ),
                release: GatewayPluginReleaseDTO(
                    id: "unrelated-release-id",
                    version: "0.8.11",
                    artifactSHA256: String(repeating: "c", count: 64),
                    npmPackage: nil
                ),
                preference: nil
            ),
            GatewayPluginSourceDTO(
                catalog: GatewayPluginCatalogDTO(
                    id: "current-computer-use-id",
                    displayName: "Computer Use",
                    name: "open-computer-use",
                    description: nil,
                    publisher: nil,
                    interface: nil,
                    pluginKey: "open-computer-use@chatos-marketplace"
                ),
                release: GatewayPluginReleaseDTO(
                    id: "current-release-id",
                    version: "0.8.11",
                    artifactSHA256: String(repeating: "c", count: 64),
                    npmPackage: nil
                ),
                preference: nil
            ),
        ]

        let changed = NativeLocalConnectorService.reconcileInstalledPluginIdentities(
            state: &state,
            sources: sources
        )

        #expect(changed)
        #expect(state.installedPluginIDs == ["current-computer-use-id"])
        #expect(state.installedPluginRecords?["current-computer-use-id"]?.releaseID == "current-release-id")
        #expect(
            state.installedPluginRecords?["current-computer-use-id"]?.pluginKey
                == "open-computer-use@chatos-marketplace"
        )
    }

    @Test
    func currentInstallRemovesLegacyDuplicateByInstalledPackageName() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let legacyInstall = directory.appendingPathComponent("0.8.11", isDirectory: true)
        try FileManager.default.createDirectory(at: legacyInstall, withIntermediateDirectories: true)
        let legacyManifest = """
        {
          "schemaVersion": 3,
          "name": "open-computer-use",
          "version": "0.8.11",
          "mcpServers": {},
          "skills": []
        }
        """
        try Data(legacyManifest.utf8).write(
            to: legacyInstall.appendingPathComponent("chatos.plugin.json")
        )

        var state = NativeConnectorPersistentState.empty
        state.installedPluginIDs = ["legacy-id", "current-id"]
        state.pluginPreferences = ["legacy-id": false, "current-id": true]
        state.installedPluginRecords = [
            "legacy-id": .init(
                pluginID: "legacy-id",
                releaseID: "legacy-release",
                version: "0.8.11",
                artifactSHA256: String(repeating: "a", count: 64),
                installationPath: legacyInstall.path,
                installedAt: "2026-08-25T00:00:00Z"
            ),
            "current-id": .init(
                pluginID: "current-id",
                releaseID: "current-release",
                version: "0.8.12",
                artifactSHA256: String(repeating: "b", count: 64),
                installationPath: "/tmp/computer-use/0.8.12",
                installedAt: "2026-09-01T00:00:00Z",
                pluginKey: "open-computer-use@chatos-marketplace"
            ),
        ]
        let source = GatewayPluginSourceDTO(
            catalog: GatewayPluginCatalogDTO(
                id: "current-id",
                displayName: "Visual Computer Use",
                name: "open-computer-use",
                description: nil,
                publisher: nil,
                interface: nil,
                pluginKey: "open-computer-use@chatos-marketplace"
            ),
            release: GatewayPluginReleaseDTO(
                id: "current-release",
                version: "0.8.12",
                artifactSHA256: String(repeating: "b", count: 64),
                npmPackage: nil
            ),
            preference: nil
        )

        let changed = NativeLocalConnectorService.reconcileInstalledPluginIdentities(
            state: &state,
            sources: [source]
        )

        #expect(changed)
        #expect(state.installedPluginIDs == ["current-id"])
        #expect(state.installedPluginRecords?["legacy-id"] == nil)
        #expect(state.installedPluginRecords?["current-id"]?.version == "0.8.12")
        #expect(state.pluginPreferences["legacy-id"] == nil)
        #expect(state.pluginPreferences["current-id"] == true)
    }

    @Test
    func activityHistoryRoundTripsIndependentlyFromConnectorState() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = NativeConnectorActivityHistoryStore(
            historyURL: directory.appendingPathComponent("activity-history.json")
        )
        let history = NativeConnectorActivityHistory(
            approvals: [.init(
                id: "approval-1", command: "pwd", cwd: "/tmp", source: "test",
                mode: .requestApproval, decision: "accept", risk: "low",
                reason: nil, createdAt: "2026-10-19T00:00:00Z"
            )],
            commands: [.init(
                id: "command-1", source: "test", workspaceAlias: "Project", cwd: "/tmp",
                display: "pwd", status: "completed", exitCode: 0, stdoutPreview: "/tmp",
                stderrPreview: nil, error: nil, startedAt: "2026-10-19T00:00:00Z"
            )]
        )

        try await store.save(history)

        #expect(try store.load() == history)
    }
}

struct ConnectorStateRejectingTicketProvider: LocalConnectorPairingTicketProviding {
    func issueLocalConnectorPairingTicket() async throws -> String {
        throw URLError(.notConnectedToInternet)
    }
}

actor ApprovalDecisionRecorder {
    var decision: NativeApprovalDecision?

    func record(_ decision: NativeApprovalDecision) {
        self.decision = decision
    }
}
