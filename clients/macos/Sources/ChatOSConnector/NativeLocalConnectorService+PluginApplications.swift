import ChatOSCore
import Foundation

extension NativeLocalConnectorService {
    public func fetchPluginApplications(ownerUserID: String) async throws -> [LocalConnectorPluginApplication] {
        guard state.user?.id == ownerUserID else { throw CancellationError() }
        let applications = try await fetchPluginApplications()
        guard state.user?.id == ownerUserID else { throw CancellationError() }
        return applications
    }

    public func fetchPluginApplications() async throws -> [LocalConnectorPluginApplication] {
        let records = state.installedPluginRecords ?? [:]
        var applications: [LocalConnectorPluginApplication] = []
        for record in records.values where state.pluginPreferences[record.pluginID] ?? true {
            guard await pluginIntegritySnapshots.status(record: record) == .verified,
                  let manifest = try? installedPluginManifest(record: record) else { continue }
            applications.append(contentsOf: manifest.ui.compactMap { contribution in
                guard contribution.surface == "workbench" else { return nil }
                return pluginApplication(
                    record: record,
                    manifest: manifest,
                    contribution: contribution
                )
            })
        }
        return applications.sorted {
            if $0.displayName != $1.displayName {
                return $0.displayName.localizedStandardCompare($1.displayName) == .orderedAscending
            }
            return $0.id < $1.id
        }
    }

    public func launchPluginApplication(
        pluginID: String,
        componentKey: String,
        context: LocalConnectorPluginApplicationContext?,
        expectedOwnerUserID: String
    ) async throws -> LocalConnectorPluginApplicationLaunch {
        guard state.user?.id == expectedOwnerUserID else { throw CancellationError() }
        guard state.pluginPreferences[pluginID] ?? true else {
            throw NativeConnectorError.pluginInstallation("Plugin 已停用")
        }
        guard let record = state.installedPluginRecords?[pluginID] else {
            throw NativeConnectorError.pluginInstallation("Plugin 尚未安装")
        }
        try Self.verifyTrustedPluginInstallation(record)
        let manifest = try installedPluginManifest(record: record)
        guard let contribution = manifest.ui.first(where: {
            $0.componentKey == componentKey && $0.surface == "workbench"
        }) else {
            throw NativeConnectorError.pluginInstallation("Plugin 没有这个应用页面")
        }
        let application = pluginApplication(
            record: record,
            manifest: manifest,
            contribution: contribution
        )
        let resolvedPath: NativeResolvedProjectPath?
        if let root = context?.projectRoot?.pluginContextValue {
            resolvedPath = try resolveProjectPath(root)
        } else {
            resolvedPath = nil
        }
        guard let ownerUserID = state.user?.id, let deviceID = state.deviceID else {
            throw NativeConnectorError.notPaired
        }
        return try await pluginApplicationRuntime.launch(
            record: record,
            manifest: manifest,
            contribution: contribution,
            runtimeRootURL: pluginRuntimeRootURL,
            application: application,
            hostContext: .init(
                ownerUserID: ownerUserID,
                deviceID: deviceID,
                workspaceID: resolvedPath?.workspace.id,
                workspaceRoot: resolvedPath?.absoluteURL,
                projectID: context?.projectID?.pluginContextValue,
                projectName: context?.projectName?.pluginContextValue
            )
        )
    }

    private func pluginApplication(
        record: NativeInstalledPluginRecord,
        manifest: NativePluginManifest,
        contribution: NativePluginManifest.UIContribution
    ) -> LocalConnectorPluginApplication {
        let installationURL = URL(fileURLWithPath: record.installationPath, isDirectory: true)
            .standardizedFileURL
        let iconPath = manifest.interface?.logo?.path
        let iconURL = iconPath.flatMap { path -> URL? in
            let normalized = path.hasPrefix("./") ? String(path.dropFirst(2)) : path
            guard !normalized.isEmpty,
                  !normalized.hasPrefix("/"),
                  !normalized.split(separator: "/").contains("..") else { return nil }
            let url = installationURL.appendingPathComponent(normalized).standardizedFileURL
            guard url.path.hasPrefix(installationURL.path + "/"),
                  FileManager.default.fileExists(atPath: url.path) else { return nil }
            return url
        }
        let contributionTitle = contribution.title?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let interfaceTitle = manifest.interface?.displayName?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        var bridgeCapabilities = contribution.bridgeCapabilities
        // Both callers verify the installed release before constructing its app descriptor.
        // These methods belong to the built-in Scout adapter, not to the marketplace bridge API.
        if record.pluginID.caseInsensitiveCompare(NativeDesignScoutIdentity.pluginID) == .orderedSame,
           record.pluginKey == NativeDesignScoutIdentity.marketplaceKey,
           manifest.name == "chatos-web-design-scout",
           contribution.componentKey == NativeDesignScoutIdentity.applicationKey,
           contribution.runtime != nil, bridgeCapabilities.contains("host.context.read") {
            bridgeCapabilities.append(contentsOf: NativeDesignScoutIdentity.bridgeCapabilities)
        }
        return .init(
            pluginID: record.pluginID,
            componentKey: contribution.componentKey,
            displayName: contributionTitle.flatMap { $0.isEmpty ? nil : $0 }
                ?? interfaceTitle.flatMap { $0.isEmpty ? nil : $0 }
                ?? manifest.name,
            description: manifest.description,
            brandColor: manifest.interface?.brandColor,
            iconURL: iconURL,
            requiresLocalRuntime: contribution.runtime != nil,
            contextScope: manifest.runtimeContext?.applies(to: contribution.componentKey) == true
                ? manifest.runtimeContext?.scope
                : nil,
            missingContext: manifest.runtimeContext?.applies(to: contribution.componentKey) == true
                ? manifest.runtimeContext?.missingContext
                : nil,
            bridgeCapabilities: bridgeCapabilities
        )
    }
}
