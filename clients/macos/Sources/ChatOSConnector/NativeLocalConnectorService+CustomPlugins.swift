import ChatOSCore
import Foundation

struct NativeCustomPluginRuntimeHealth: Sendable, Equatable {
    var status: LocalConnectorPluginRuntimeStatus
    var toolCount: Int?
    var checkedAt: Date
    var error: String?
    var restrictedTools: [String] = []
}

extension NativeLocalConnectorService {
    public func inspectCustomMCP(_ draft: LocalConnectorCustomMCPDraft) async throws -> LocalConnectorPluginInspection {
        try await inspectCustomMCP(draft, replacingPluginID: nil)
    }

    public func installCustomMCP(_ draft: LocalConnectorCustomMCPDraft, expectedFingerprint: String) async throws {
        _ = try await installCustomMCP(draft, expectedFingerprint: expectedFingerprint, replacingPluginID: nil)
    }

    public func inspectPluginSource(_ source: LocalConnectorPluginSourceDraft) async throws -> LocalConnectorPluginInspection {
        try await inspectPluginSource(source, replacingPluginID: nil)
    }

    public func installPluginSource(_ source: LocalConnectorPluginSourceDraft, expectedFingerprint: String) async throws {
        _ = try await installPluginSource(source, expectedFingerprint: expectedFingerprint, replacingPluginID: nil)
    }

    public func inspectCustomMCP(
        _ draft: LocalConnectorCustomMCPDraft,
        replacingPluginID: String?
    ) async throws -> LocalConnectorPluginInspection {
        _ = try installedCustomPluginReplacement(replacingPluginID)
        let prepared = try await pluginInstaller.prepareCustomMCP(draft)
        defer { pluginInstaller.discardCustomPlugin(prepared) }
        return try await inspectPreparedCustomPlugin(customPluginUpdate(prepared, replacing: replacingPluginID))
    }

    @discardableResult
    func installCustomMCP(
        _ draft: LocalConnectorCustomMCPDraft,
        expectedFingerprint: String,
        replacingPluginID: String?
    ) async throws -> NativeInstalledPluginRecord {
        _ = try installedCustomPluginReplacement(replacingPluginID)
        let prepared = try await pluginInstaller.prepareCustomMCP(draft)
        var shouldDiscard = true
        defer {
            if shouldDiscard { pluginInstaller.discardCustomPlugin(prepared) }
        }
        let updated = try customPluginUpdate(prepared, replacing: replacingPluginID)
        let inspection = try await inspectPreparedCustomPlugin(updated)
        guard inspection.fingerprint == expectedFingerprint else {
            throw NativeConnectorError.pluginInstallation(
                "MCP package 或工具清单在确认后发生变化，请重新预检并确认"
            )
        }
        try await commitPreparedPlugin(updated)
        shouldDiscard = false
        return pluginInstaller.committedCustomPluginRecord(updated)
    }

    public func inspectLocalPlugin(atPath path: String) async throws -> LocalConnectorPluginInspection {
        let prepared = try pluginInstaller.prepareLocalPlugin(atPath: path)
        defer { pluginInstaller.discardCustomPlugin(prepared) }
        return try await inspectPreparedCustomPlugin(prepared)
    }

    public func installLocalPlugin(
        atPath path: String,
        expectedFingerprint: String
    ) async throws {
        let prepared = try pluginInstaller.prepareLocalPlugin(atPath: path)
        var shouldDiscard = true
        defer {
            if shouldDiscard { pluginInstaller.discardCustomPlugin(prepared) }
        }
        let inspection = try await inspectPreparedCustomPlugin(prepared)
        guard inspection.fingerprint == expectedFingerprint else {
            throw NativeConnectorError.pluginInstallation(
                "Plugin 文件或工具清单在确认后发生变化，请重新预检并确认"
            )
        }
        try await commitPreparedPlugin(prepared)
        shouldDiscard = false
    }

    public func inspectPluginSource(
        _ source: LocalConnectorPluginSourceDraft,
        replacingPluginID: String?
    ) async throws -> LocalConnectorPluginInspection {
        _ = try installedCustomPluginReplacement(replacingPluginID)
        let prepared = try await pluginInstaller.preparePluginSource(source)
        defer { pluginInstaller.discardCustomPlugin(prepared) }
        return try await inspectPreparedCustomPlugin(customPluginUpdate(prepared, replacing: replacingPluginID))
    }

    @discardableResult
    func installPluginSource(
        _ source: LocalConnectorPluginSourceDraft,
        expectedFingerprint: String,
        replacingPluginID: String?
    ) async throws -> NativeInstalledPluginRecord {
        _ = try installedCustomPluginReplacement(replacingPluginID)
        let prepared = try await pluginInstaller.preparePluginSource(source)
        var shouldDiscard = true
        defer {
            if shouldDiscard { pluginInstaller.discardCustomPlugin(prepared) }
        }
        let updated = try customPluginUpdate(prepared, replacing: replacingPluginID)
        let inspection = try await inspectPreparedCustomPlugin(updated)
        guard inspection.fingerprint == expectedFingerprint else {
            throw NativeConnectorError.pluginInstallation(
                "Plugin 来源或组件清单在确认后发生变化，请重新预检并确认"
            )
        }
        try await commitPreparedPlugin(updated)
        shouldDiscard = false
        return pluginInstaller.committedCustomPluginRecord(updated)
    }

    private func inspectPreparedCustomPlugin(
        _ prepared: NativePreparedCustomPlugin
    ) async throws -> LocalConnectorPluginInspection {
        try await inspectCustomPlugin(
            record: prepared.record,
            sourceSummary: prepared.sourceSummary,
            checkDependencies: false
        ).inspection
    }

    private func inspectCustomPlugin(
        record: NativeInstalledPluginRecord,
        sourceSummary: String,
        checkDependencies: Bool
    ) async throws -> (inspection: LocalConnectorPluginInspection, restricted: [String], issue: String?) {
        var restricted: [String] = []
        var dependencyIssue: String?
        let manifest = try Self.loadCustomPluginManifest(record: record)
        var permissionSnapshot = Set(manifest.permissions.map(\.permission))
        if !manifest.mcpServers.isEmpty || !manifest.hooks.isEmpty {
            permissionSnapshot.insert("process.spawn")
        }
        var components: [LocalConnectorPluginInspectionComponent] = []
        var fingerprintParts = [record.pluginID, record.artifactSHA256, sourceSummary]
        for componentKey in manifest.mcpServers.keys.sorted() {
            let launch = try NativePluginManifestLoader.prepare(
                record: record,
                manifest: manifest,
                componentKey: componentKey,
                serverKey: nil,
                adapterSessionID: "custom-plugin-inspection-\(UUID().uuidString)",
                ownerUserID: state.user?.id ?? "local-user",
                deviceID: state.deviceID ?? "local-device",
                workspaceRoot: nil,
                permissionSnapshot: permissionSnapshot,
                runtimeRootURL: pluginRuntimeRootURL
            )
            let client = NativePluginStdioClient(launch: launch)
            do {
                try await client.start()
                let initialized = try await client.initialize()
                let tools = try Self.validatedAgentPluginTools(initialized.tools)
                let toolNames = tools.compactMap { $0.jsonObject?["name"]?.jsonString }.sorted()
                guard toolNames.count == tools.count,
                      Set(toolNames).count == toolNames.count else {
                    throw NativePluginRuntimeError.invalidMCPResponse("MCP 工具名称缺失或重复")
                }
                if checkDependencies, let requirements = NativeREARequirements(launch: launch),
                   let issue = try await requirements.healthIssue(tools: Set(toolNames), inspectClient: {
                       try await client.callTool(
                           name: "inspect_jeb_client", arguments: .object([:]), timeout: .seconds(3)
                       )
                   }) {
                    restricted += toolNames.filter(NativeREARequirements.jebTools.contains)
                    dependencyIssue = issue
                }
                await client.terminate()
                components.append(.init(
                    componentKey: componentKey,
                    displayName: launch.displayName,
                    kind: .mcp,
                    toolNames: toolNames
                ))
                fingerprintParts.append(componentKey)
                fingerprintParts.append(contentsOf: tools.map(\.canonicalJSONString).sorted())
            } catch {
                await client.terminate()
                throw error
            }
        }
        let skillSnapshot = try PluginSkillSnapshot.load(
            installationRoot: URL(
                fileURLWithPath: record.installationPath,
                isDirectory: true
            ),
            relativeSkillDirectories: manifest.skills.map(\.path)
        )
        for skillName in skillSnapshot.skillNames.sorted() {
            components.append(.init(
                componentKey: skillName,
                displayName: skillName,
                kind: .skill,
                toolNames: []
            ))
            fingerprintParts.append("skill:\(skillName)")
        }
        let installationRoot = URL(
            fileURLWithPath: record.installationPath,
            isDirectory: true
        )
        for hook in manifest.hooks.sorted(by: { $0.componentKey < $1.componentKey }) {
            let bundle = try NativePluginHookBundleParser.load(
                contribution: hook,
                installationRoot: installationRoot
            )
            let runtimes = try bundle.requiredRuntimes.map { name in
                let executable = try NativePluginInstaller.resolveExecutable(named: name)
                return "\(name): \(executable.path)"
            }
            components.append(.init(
                componentKey: hook.componentKey,
                displayName: hook.componentKey,
                kind: .hook,
                toolNames: [],
                hookDialect: hook.dialect,
                hookEvents: bundle.events,
                hookAsyncEvents: bundle.asyncEvents,
                hookCommands: bundle.commands,
                hookRuntimes: runtimes
            ))
            fingerprintParts.append(contentsOf: [
                "hook:\(hook.componentKey)",
                hook.dialect,
                hook.path,
                bundle.contentSHA256,
                bundle.normalizedSHA256,
            ])
        }
        guard !components.isEmpty else {
            throw NativeConnectorError.pluginInstallation("Plugin 没有可安装的 Skill、MCP 或 Hook 组件")
        }
        let fingerprint = NativePluginInstaller.sha256Hex(
            fingerprintParts.joined(separator: "\n")
        )
        let inspection = LocalConnectorPluginInspection(
            fingerprint: fingerprint,
            displayName: manifest.interface?.displayName ?? manifest.name,
            version: manifest.version,
            sourceSummary: sourceSummary,
            components: components,
            requestedPermissions: Array(permissionSnapshot).sorted()
        )
        return (inspection, restricted, dependencyIssue)
    }

    func commitPreparedPlugin(
        _ prepared: NativePreparedCustomPlugin,
        marketplaceSources: [GatewayPluginSourceDTO]? = nil
    ) async throws {
        let record = pluginInstaller.committedCustomPluginRecord(prepared)
        let hookTrustRecords = try Self.makeHookTrustRecords(
            record: record,
            ownerUserID: state.user?.id ?? "local-user",
            contentRootURL: URL(
                fileURLWithPath: prepared.record.installationPath,
                isDirectory: true
            )
        )
        let commit = try pluginInstaller.commitCustomPlugin(prepared)
        do {
            try await persistPreparedPlugin(
                commit,
                hookTrustRecords: hookTrustRecords,
                marketplaceSources: marketplaceSources
            )
        } catch {
            do {
                try pluginInstaller.rollbackCustomPluginCommit(commit)
            } catch let rollbackError {
                throw NativeConnectorError.pluginInstallation(
                    "Plugin 安装失败且旧版本恢复失败：\(error.localizedDescription)；恢复错误：\(rollbackError.localizedDescription)"
                )
            }
            throw error
        }
    }

    private func persistPreparedPlugin(
        _ commit: NativeCommittedCustomPlugin,
        hookTrustRecords: [NativePluginHookTrustRecord],
        marketplaceSources: [GatewayPluginSourceDTO]?
    ) async throws {
        let record = commit.record
        var nextState = state
        var records = nextState.installedPluginRecords ?? [:]
        records[record.pluginID] = record
        nextState.installedPluginRecords = records
        var trustRecords = (nextState.pluginHookTrustRecords ?? [:]).filter {
            $0.value.pluginID != record.pluginID
        }
        for trust in hookTrustRecords {
            trustRecords[trust.bundleID] = trust
        }
        nextState.pluginHookTrustRecords = trustRecords
        nextState.installedPluginIDs.insert(record.pluginID)
        nextState.pluginPreferences[record.pluginID] = nextState.pluginPreferences[record.pluginID] ?? true
        if let marketplaceSources {
            _ = Self.reconcileInstalledPluginIdentities(
                state: &nextState,
                sources: marketplaceSources
            )
        }
        try customPluginStateSaver(nextState, stateStore)
        state = nextState
        customPluginRuntimeHealth[record.pluginID] = nil
        do {
            try pluginInstaller.finalizeCustomPluginCommit(commit)
        } catch {
            Self.logger.error(
                "Failed to remove finalized custom plugin transaction files: \(error.localizedDescription, privacy: .public)"
            )
        }
        await pluginPermissionSnapshots.invalidateAll()
        await pluginIntegritySnapshots.invalidateAll()
        await syncTrustedPluginHookBundles()
        await pluginConfigurationChangedHandler?()
    }

    func syncTrustedPluginHookBundles() async {
        pluginHookSyncGeneration &+= 1
        if let pluginHookSyncTask {
            await pluginHookSyncTask.value
            return
        }
        let task = Task { await self.runTrustedPluginHookSyncLoop() }
        pluginHookSyncTask = task
        await task.value
    }

    private func runTrustedPluginHookSyncLoop() async {
        var failedAttempts = 0
        while true {
            let generation = pluginHookSyncGeneration
            let succeeded = await reconcileTrustedPluginHookBundles(generation: generation)
            if generation != pluginHookSyncGeneration {
                failedAttempts = 0
                continue
            }
            if succeeded || failedAttempts == 2 {
                pluginHookSyncTask = nil
                return
            }
            failedAttempts += 1
            try? await Task.sleep(for: .milliseconds(100 * failedAttempts))
        }
    }

    private func reconcileTrustedPluginHookBundles(generation: UInt64) async -> Bool {
        guard let host = localAgentHostClient,
              let ownerUserID = state.user?.id else { return true }
        do {
            try backfillPluginHookTrustRecords(ownerUserID: ownerUserID)
        } catch {
            Self.logger.error(
                "Failed to reconcile trusted plugin hook records: \(error.localizedDescription, privacy: .public)"
            )
            return false
        }
        let client = NativeLocalAgentHookBundleClient(host: host)
        let trusted = (state.pluginHookTrustRecords ?? [:]).values.filter {
            (state.pluginPreferences[$0.pluginID] ?? true)
                && Self.isCurrentHookTrustRecord($0, state: state)
        }.sorted { $0.bundleID < $1.bundleID }
        for trust in trusted {
            do {
                try await client.publish(trust)
                guard generation == pluginHookSyncGeneration else { return false }
            } catch {
                Self.logger.error(
                    "Failed to publish trusted plugin hook bundle \(trust.bundleID, privacy: .public): \(error.localizedDescription, privacy: .public)"
                )
                return false
            }
        }
        do {
            guard generation == pluginHookSyncGeneration else { return false }
            try await client.setActive(
                ownerUserID: ownerUserID,
                bundleIDs: trusted.map(\.bundleID)
            )
            return true
        } catch {
            Self.logger.error(
                "Failed to reconcile active plugin hook bundles: \(error.localizedDescription, privacy: .public)"
            )
            return false
        }
    }

    private func backfillPluginHookTrustRecords(ownerUserID: String) throws {
        let records = state.installedPluginRecords ?? [:]
        var trusts = state.pluginHookTrustRecords ?? [:]
        var changed = false

        for record in records.values {
            let manifest = try Self.loadCustomPluginManifest(record: record)
            let expectedKeys = Set(manifest.hooks.map(\.componentKey))
            let pluginTrusts = trusts.values.filter { $0.pluginID == record.pluginID }
            let current = pluginTrusts.filter {
                Self.isCurrentHookTrustRecord($0, state: state)
            }
            if Set(current.map(\.componentKey)) == expectedKeys { continue }

            let isLegacyTaskPolicyRecord = manifest.workflow?.taskPolicy != nil
                && !pluginTrusts.isEmpty
                && Set(pluginTrusts.map(\.componentKey)) == expectedKeys
                && pluginTrusts.allSatisfy {
                    $0.taskPolicy == nil
                        && Self.isCurrentHookTrustRecord(
                            $0,
                            state: state,
                            ignoringTaskPolicy: true
                        )
                }
            let installedRoot = URL(fileURLWithPath: record.installationPath)
                .standardizedFileURL.path
            let isMarketplaceReleaseTransition = record.source == nil
                && !pluginTrusts.isEmpty
                && Set(pluginTrusts.map(\.componentKey)) == expectedKeys
                && pluginTrusts.allSatisfy {
                    $0.ownerUserID == ownerUserID
                        && $0.runnerPolicyVersion
                            == NativePluginHookTrustRecord.runnerPolicyVersion
                        && $0.releaseID != record.releaseID
                        && $0.artifactSHA256 != record.artifactSHA256
                        && $0.installationRoot != installedRoot
                }
            guard isLegacyTaskPolicyRecord || isMarketplaceReleaseTransition else { continue }

            try Self.verifyTrustedPluginInstallation(record)
            trusts = trusts.filter { $0.value.pluginID != record.pluginID }
            for trust in try Self.makeHookTrustRecords(
                record: record,
                ownerUserID: ownerUserID
            ) {
                trusts[trust.bundleID] = trust
            }
            changed = true
        }

        let installedIDs = Set(records.keys)
        let filtered = trusts.filter { installedIDs.contains($0.value.pluginID) }
        if filtered.count != trusts.count {
            trusts = filtered
            changed = true
        }
        guard changed else { return }

        var nextState = state
        nextState.pluginHookTrustRecords = trusts
        try customPluginStateSaver(nextState, stateStore)
        state = nextState
    }

    private static func makeHookTrustRecords(
        record: NativeInstalledPluginRecord,
        ownerUserID: String,
        contentRootURL: URL? = nil
    ) throws -> [NativePluginHookTrustRecord] {
        var contentRecord = record
        if let contentRootURL {
            contentRecord.installationPath = contentRootURL.path
        }
        let manifest = try loadCustomPluginManifest(record: contentRecord)
        guard !manifest.hooks.isEmpty else { return [] }
        let permissions = hookPermissionSnapshot(manifest)
        let permissionSHA = NativePluginInstaller.sha256Hex(permissions.joined(separator: "\n"))
        let root = URL(fileURLWithPath: record.installationPath, isDirectory: true)
        let contentRoot = contentRootURL ?? root
        let trustedAt = Int64((Date().timeIntervalSince1970 * 1_000).rounded(.down))
        let taskPolicy = manifest.workflow?.taskPolicy
        let taskPolicyBinding = try taskPolicyBinding(taskPolicy)
        return try manifest.hooks.sorted(by: { $0.componentKey < $1.componentKey }).map { hook in
            let bundle = try NativePluginHookBundleParser.load(
                contribution: hook,
                installationRoot: contentRoot
            )
            let commandSHA = hookCommandSHA(bundle.hooks)
            let binding = [
                ownerUserID,
                record.pluginID,
                record.releaseID,
                hook.componentKey,
                record.artifactSHA256,
                bundle.contentSHA256,
                bundle.normalizedSHA256,
                commandSHA,
                permissionSHA,
                taskPolicyBinding,
                String(NativePluginHookTrustRecord.runnerPolicyVersion),
                root.standardizedFileURL.path,
                String(trustedAt),
            ].joined(separator: "\u{0}")
            let bundleID = "hook-\(NativePluginInstaller.sha256Hex(binding))"
            return NativePluginHookTrustRecord(
                bundleID: bundleID,
                ownerUserID: ownerUserID,
                pluginID: record.pluginID,
                releaseID: record.releaseID,
                componentKey: hook.componentKey,
                artifactSHA256: record.artifactSHA256,
                contentSHA256: bundle.contentSHA256,
                normalizedHookSHA256: bundle.normalizedSHA256,
                commandSHA256: commandSHA,
                permissionSnapshotSHA256: permissionSHA,
                runnerPolicyVersion: NativePluginHookTrustRecord.runnerPolicyVersion,
                installationRoot: root.standardizedFileURL.path,
                permissions: permissions,
                taskPolicy: taskPolicy,
                hooks: bundle.hooks,
                trustedAtUnixMs: trustedAt
            )
        }
    }

    private static func isCurrentHookTrustRecord(
        _ trust: NativePluginHookTrustRecord,
        state: NativeConnectorPersistentState,
        ignoringTaskPolicy: Bool = false
    ) -> Bool {
        guard trust.runnerPolicyVersion == NativePluginHookTrustRecord.runnerPolicyVersion,
              trust.ownerUserID == (state.user?.id ?? "local-user"),
              let record = state.installedPluginRecords?[trust.pluginID],
              record.releaseID == trust.releaseID,
              record.artifactSHA256 == trust.artifactSHA256,
              URL(fileURLWithPath: record.installationPath).standardizedFileURL.path
                == trust.installationRoot,
              let manifest = try? loadCustomPluginManifest(record: record),
              let contribution = manifest.hooks.first(where: {
                  $0.componentKey == trust.componentKey
              }),
              let bundle = try? NativePluginHookBundleParser.load(
                  contribution: contribution,
                  installationRoot: URL(fileURLWithPath: trust.installationRoot, isDirectory: true)
              ) else {
            return false
        }
        let permissions = hookPermissionSnapshot(manifest)
        return bundle.contentSHA256 == trust.contentSHA256
            && bundle.normalizedSHA256 == trust.normalizedHookSHA256
            && bundle.hooks == trust.hooks
            && hookCommandSHA(bundle.hooks) == trust.commandSHA256
            && permissions == trust.permissions
            && (ignoringTaskPolicy || manifest.workflow?.taskPolicy == trust.taskPolicy)
            && NativePluginInstaller.sha256Hex(permissions.joined(separator: "\n"))
                == trust.permissionSnapshotSHA256
    }

    private static func hookPermissionSnapshot(_ manifest: NativePluginManifest) -> [String] {
        var permissions = Set(manifest.permissions.map(\.permission))
        permissions.insert("process.spawn")
        return permissions.sorted()
    }

    private static func hookCommandSHA(_ hooks: [NativePluginHookDefinition]) -> String {
        NativePluginInstaller.sha256Hex(
            hooks.map { "\($0.id)\u{0}\($0.command)" }.joined(separator: "\n")
        )
    }

    private static func taskPolicyBinding(
        _ policy: NativePluginManifest.TaskPolicy?
    ) throws -> String {
        guard let policy else { return "none" }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(policy)
        guard let serialized = String(data: data, encoding: .utf8) else {
            throw NativeConnectorError.pluginInstallation("Plugin task policy 无法规范化")
        }
        return NativePluginInstaller.sha256Hex(serialized)
    }

    func customInstalledPlugins(forceRefresh: Bool) async -> [LocalConnectorPlugin] {
        let records = (state.installedPluginRecords ?? [:]).values
            .filter {
                $0.source == .customMCP || $0.source == .localPlugin
                    || $0.source == .gitPlugin || $0.source == .npmPlugin || $0.source == .programMCP
            }
            .sorted { $0.pluginID < $1.pluginID }
        var result: [LocalConnectorPlugin] = []
        for record in records {
            let issue = await customPluginInstallationIssue(record, forceRefresh: forceRefresh)
            let manifest = issue == nil ? try? Self.loadCustomPluginManifestUnchecked(record: record) : nil
            let enabled = state.pluginPreferences[record.pluginID] ?? true
            let hasMCP = manifest?.mcpServers.isEmpty == false
            if issue != nil || !hasMCP {
                customPluginRuntimeHealth.removeValue(forKey: record.pluginID)
            } else if !enabled {
                customPluginRuntimeHealth[record.pluginID] = .init(
                    status: .disabled, toolCount: nil, checkedAt: Date(), error: nil
                )
            } else if forceRefresh {
                do {
                    let result = try await inspectCustomPlugin(
                        record: record,
                        sourceSummary: record.sourceSummary ?? "installed custom plugin",
                        checkDependencies: true
                    )
                    guard !Task.isCancelled, state.installedPluginRecords?[record.pluginID] == record,
                          state.pluginPreferences[record.pluginID] ?? true else { continue }
                    let total = result.inspection.components.reduce(0) { $0 + $1.toolNames.count }
                    customPluginRuntimeHealth[record.pluginID] = .init(
                        status: result.restricted.isEmpty ? .ready : (result.restricted.count == total ? .unavailable : .partial),
                        toolCount: total, checkedAt: Date(), error: result.issue, restrictedTools: result.restricted
                    )
                } catch {
                    guard !Task.isCancelled, state.installedPluginRecords?[record.pluginID] == record,
                          state.pluginPreferences[record.pluginID] ?? true else { continue }
                    customPluginRuntimeHealth[record.pluginID] = .init(
                        status: .unavailable, toolCount: nil, checkedAt: Date(),
                        error: error.localizedDescription
                    )
                }
            }
            let runtimeHealth = customPluginRuntimeHealth[record.pluginID]
            let permissions: [LocalConnectorPluginPermission]
            if let manifest {
                permissions = (try? await pluginPermissionSnapshots.permissions(
                    record: record,
                    manifest: manifest,
                    forceRefresh: forceRefresh
                )) ?? []
            } else {
                permissions = []
            }
            let category: String
            switch record.source {
            case .some(.programMCP): category = "Program MCP"
            case .some(.customMCP): category = "Custom MCP"
            case .some(.gitPlugin): category = "Git Plugin"
            case .some(.npmPlugin): category = "npm Plugin"
            default: category = "Local Plugin"
            }
            result.append(.init(
                pluginID: record.pluginID,
                packageName: manifest?.name,
                pluginKey: record.pluginKey,
                displayName: manifest?.interface?.displayName ?? manifest?.name ?? record.pluginID,
                description: manifest?.description ?? record.sourceSummary ?? "",
                category: category,
                publisher: "Local",
                latestVersion: record.version,
                installedVersion: record.version,
                installed: true,
                updateAvailable: false,
                installAvailable: false,
                enabled: enabled,
                hasUI: manifest.map { !$0.ui.isEmpty },
                permissions: permissions,
                installationIssue: issue,
                source: record.source ?? .localPlugin,
                runtimeStatus: hasMCP ? (runtimeHealth?.status ?? .notChecked) : nil,
                runtimeToolCount: runtimeHealth?.toolCount,
                runtimeRestrictedTools: runtimeHealth?.restrictedTools,
                runtimeLastCheckedAt: runtimeHealth?.checkedAt,
                runtimeError: runtimeHealth?.error
            ))
        }
        return result
    }

    private func customPluginInstallationIssue(
        _ record: NativeInstalledPluginRecord,
        forceRefresh: Bool
    ) async -> LocalConnectorPluginInstallationIssue? {
        switch await pluginIntegritySnapshots.status(record: record, forceRefresh: forceRefresh) {
        case .verified: nil
        case .missingRecord: .missingIntegrityRecord
        case .failed: .integrityCheckFailed
        }
    }

    private static func loadCustomPluginManifest(
        record: NativeInstalledPluginRecord
    ) throws -> NativePluginManifest {
        let installationURL = URL(fileURLWithPath: record.installationPath, isDirectory: true)
        try NativePluginInstallationIntegrity.verify(record: record, installationURL: installationURL)
        return try NativePluginManifestLoader.loadManifest(
            from: installationURL.appendingPathComponent("chatos.plugin.json")
        )
    }

    private static func loadCustomPluginManifestUnchecked(
        record: NativeInstalledPluginRecord
    ) throws -> NativePluginManifest {
        let installationURL = URL(fileURLWithPath: record.installationPath, isDirectory: true)
        let manifest = try NativePluginManifestLoader.loadManifest(
            from: installationURL.appendingPathComponent("chatos.plugin.json")
        )
        guard manifest.name.isEmpty == false, manifest.version == record.version else {
            throw NativeConnectorError.pluginInstallation("Plugin 权限清单与安装记录不一致")
        }
        return manifest
    }
}
