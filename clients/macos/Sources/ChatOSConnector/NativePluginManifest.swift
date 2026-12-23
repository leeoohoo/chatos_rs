import Foundation

enum NativeBrowserPluginIdentity {
    static let packageName = "chatos-browser-cdp"
    static let componentKey = "browser-cdp-mcp"
    static let marketplaceKey = "chatos-browser-cdp@chatos-marketplace"
}

enum NativeWebDesignPluginIdentity {
    static let packageName = "chatos-web-design-studio"
    static let componentKey = "web-design-mcp"
    static let marketplaceKey = "chatos-web-design-studio@chatos-marketplace"
}

enum NativeDocumentPluginIdentity {
    static let packageName = "chatos-document-mcp"
    static let componentKey = "document-mcp"
    static let marketplaceKey = "chatos-document-mcp@chatos-marketplace"
}

struct NativePreparedPluginLaunch: Sendable {
    var record: NativeInstalledPluginRecord
    var manifest: NativePluginManifest
    var componentKey: String
    var server: NativePluginManifest.MCPServer
    var executableURL: URL
    var arguments: [String]
    var environment: [String: String]
    var installationURL: URL
    var visualSessionURL: URL
    var artifactURL: URL
    var displayName: String
    var permissionSnapshot: Set<String> = []
    var workspaceRoot: URL? = nil
    var readOnlyProject = false
}

enum NativePluginManifestLoader {
    static let maximumManifestBytes = 2 * 1_024 * 1_024

    static func loadManifest(from url: URL) throws -> NativePluginManifest {
        let manifest = try JSONDecoder().decode(
            NativePluginManifest.self,
            from: NativeBoundedFileReader.read(
                url,
                maximumBytes: maximumManifestBytes
            )
        )
        guard macOSCompatible(manifest.dependencies.supportedPlatforms) else {
            throw NativePluginRuntimeError.invalidManifest("Plugin 不支持当前 Mac")
        }
        try validateWorkflow(manifest)
        return manifest
    }

    private static func validateWorkflow(_ manifest: NativePluginManifest) throws {
        guard let policy = manifest.workflow?.taskPolicy else { return }
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "_-"))
        guard !policy.policyID.isEmpty,
              policy.policyID.utf8.count <= 256,
              policy.policyID.unicodeScalars.allSatisfy(allowed.contains),
              (1...64).contains(policy.planningTask.requiredBuiltinKinds.count),
              Set(policy.planningTask.requiredBuiltinKinds).count
                == policy.planningTask.requiredBuiltinKinds.count,
              policy.planningTask.requiredBuiltinKinds.allSatisfy({ kind in
                  !kind.isEmpty && kind.utf8.count <= 256
                    && kind.unicodeScalars.allSatisfy(allowed.contains)
              }) else {
            throw NativePluginRuntimeError.invalidManifest("Plugin workflow.taskPolicy 无效")
        }
        // shortcut: the first runtime-contract release is transported with the trusted Hook
        // bundle; split it into a standalone policy bundle when non-Hook workflows are added.
        guard !manifest.hooks.isEmpty else {
            throw NativePluginRuntimeError.invalidManifest(
                "当前版本的 workflow.taskPolicy 需要至少一个 Hook 组件"
            )
        }
    }

    static func macOSCompatible(_ platforms: [String]) -> Bool {
        #if arch(arm64)
        let currentPlatform = "macos-arm64"
        #elseif arch(x86_64)
        let currentPlatform = "macos-x64"
        #else
        let currentPlatform = "macos"
        #endif
        return platforms.isEmpty || platforms.contains { value in
            let platform = value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            return platform == "macos" || platform == currentPlatform
        }
    }

    static func prepare(
        record: NativeInstalledPluginRecord,
        componentKey requestedComponentKey: String,
        serverKey: String?,
        adapterSessionID: String,
        ownerUserID: String,
        deviceID: String,
        workspaceID: String? = nil,
        workspaceRoot: URL?,
        projectID: String? = nil,
        projectName: String? = nil,
        permissionSnapshot: Set<String>,
        runtimeRootURL: URL
    ) throws -> NativePreparedPluginLaunch {
        let installationURL = URL(fileURLWithPath: record.installationPath, isDirectory: true)
            .standardizedFileURL
        let manifestURL = installationURL.appendingPathComponent("chatos.plugin.json")
        let manifest = try loadManifest(from: manifestURL)
        return try prepare(
            record: record,
            manifest: manifest,
            componentKey: requestedComponentKey,
            serverKey: serverKey,
            adapterSessionID: adapterSessionID,
            ownerUserID: ownerUserID,
            deviceID: deviceID,
            workspaceID: workspaceID,
            workspaceRoot: workspaceRoot,
            projectID: projectID,
            projectName: projectName,
            permissionSnapshot: permissionSnapshot,
            runtimeRootURL: runtimeRootURL
        )
    }

    /// Prepares a launch from a manifest that the caller already loaded for the same installed
    /// record. This avoids reading and decoding the immutable installed manifest once per MCP
    /// component while retaining all launch-time record, schema, component and permission checks.
    static func prepare(
        record: NativeInstalledPluginRecord,
        manifest: NativePluginManifest,
        componentKey requestedComponentKey: String,
        serverKey: String?,
        adapterSessionID: String,
        ownerUserID: String,
        deviceID: String,
        workspaceID: String? = nil,
        workspaceRoot: URL?,
        projectID: String? = nil,
        projectName: String? = nil,
        permissionSnapshot: Set<String>,
        runtimeRootURL: URL,
        readOnlyProject: Bool = false
    ) throws -> NativePreparedPluginLaunch {
        let installationURL = URL(fileURLWithPath: record.installationPath, isDirectory: true)
            .standardizedFileURL
        guard manifest.schemaVersion == 3,
              manifest.version == record.version else {
            throw NativePluginRuntimeError.invalidManifest("Plugin manifest 与已安装 Release 不一致")
        }
        guard permissionSnapshot.contains("process.spawn") else {
            throw NativePluginRuntimeError.permissionDenied("Plugin 缺少 process.spawn 权限")
        }
        let componentKey = serverKey?.nonEmptyTrimmed ?? requestedComponentKey
        guard let server = manifest.mcpServers[componentKey], server.type == "stdio" else {
            throw NativePluginRuntimeError.invalidManifest("没有找到对应的 stdio MCP 组件")
        }
        let requiredPermissions = manifest.permissions.filter {
            $0.required && ($0.components.isEmpty || $0.components.contains(componentKey))
        }
        if readOnlyProject, requiredPermissions.contains(where: { $0.permission == "workspace.write" }) {
            throw NativePluginRuntimeError.permissionDenied("此 Plugin 需要项目写权限，当前任务只允许读取项目")
        }
        guard requiredPermissions.allSatisfy({ permissionSnapshot.contains($0.permission) }) else {
            throw NativePluginRuntimeError.permissionDenied("Plugin 必需权限尚未授权")
        }
        guard Self.safeExecutableName(server.bin) else {
            throw NativePluginRuntimeError.invalidManifest("Plugin 可执行文件名无效")
        }
        let declaredExecutableURL = installationURL
            .appendingPathComponent("bin", isDirectory: true)
            .appendingPathComponent(server.bin, isDirectory: false)
            .standardizedFileURL
        let expectedPrefix = installationURL.path + "/"
        let values = try declaredExecutableURL.resourceValues(forKeys: [
            .isRegularFileKey, .isSymbolicLinkKey, .isExecutableKey,
        ])
        guard declaredExecutableURL.path.hasPrefix(expectedPrefix),
              values.isRegularFile == true,
              values.isSymbolicLink != true,
              values.isExecutable == true else {
            throw NativePluginRuntimeError.invalidManifest("Plugin MCP 可执行文件不可用")
        }
        // Keep the declared launcher for Open Computer Use. Its macOS launcher
        // starts the signed app through LaunchServices and proxies MCP over a
        // local socket, so Accessibility and Screen Recording are evaluated
        // against Open Computer Use.app instead of the ChatOS parent process.
        let executableURL = declaredExecutableURL

        let pluginHash = Self.sha256(record.pluginID)
        let releaseHash = Self.sha256(record.releaseID)
        let sessionHash = Self.sha256(adapterSessionID)
        let userHash = Self.sha256(ownerUserID)
        let visualSessionURL = runtimeRootURL
            .appendingPathComponent("visual-sessions/users", isDirectory: true)
            .appendingPathComponent(userHash, isDirectory: true)
            .appendingPathComponent(pluginHash, isDirectory: true)
            .appendingPathComponent(releaseHash, isDirectory: true)
            .appendingPathComponent(sessionHash, isDirectory: true)
        let runtimeContext = try NativePluginRuntimeContextResolver.resolve(
            manifest: manifest,
            componentKey: componentKey,
            runtimeRootURL: runtimeRootURL,
            pluginID: record.pluginID,
            host: .init(
                ownerUserID: ownerUserID,
                deviceID: deviceID,
                workspaceID: workspaceID,
                workspaceRoot: workspaceRoot,
                projectID: projectID,
                projectName: projectName
            )
        )
        let dataURL = runtimeContext.dataURL
        let cacheURL = runtimeContext.cacheURL
        let artifactURL = runtimeRootURL
            .appendingPathComponent("artifacts/users", isDirectory: true)
            .appendingPathComponent(userHash, isDirectory: true)
            .appendingPathComponent(sessionHash, isDirectory: true)
        let grantURL = runtimeRootURL
            .appendingPathComponent("file-grants/users", isDirectory: true)
            .appendingPathComponent(userHash, isDirectory: true)
            .appendingPathComponent(sessionHash, isDirectory: true)
        for directory in [visualSessionURL, dataURL, cacheURL, artifactURL, grantURL] {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        }
        let host = NativeJSONValue.object([
            "protocol_version": .number(1),
            "adapter_session_id": .string(adapterSessionID),
            "plugin_id": .string(record.pluginID),
            "component_key": .string(componentKey),
        ])
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(host).write(
            to: visualSessionURL.appendingPathComponent("host.json"),
            options: .atomic
        )

        var environment = server.env.mapValues {
            Self.expandingCompatibilityVariables(
                $0,
                installationPath: installationURL.path,
                dataPath: dataURL.path
            )
        }
        environment.merge([
            "CHATOS_PLUGIN_ROOT": installationURL.path,
            "CHATOS_PLUGIN_DATA_DIR": dataURL.path,
            "CHATOS_PLUGIN_CACHE_DIR": cacheURL.path,
            "CHATOS_PLUGIN_ARTIFACT_DIR": artifactURL.path,
            "CHATOS_PLUGIN_FILE_GRANT_DIR": grantURL.path,
            "CHATOS_PLUGIN_VISUAL_SESSION_DIR": visualSessionURL.path,
            "CHATOS_PLUGIN_ID": record.pluginID,
            "CHATOS_PLUGIN_COMPONENT_KEY": componentKey,
            "CHATOS_PLUGIN_RUNTIME_SESSION_ID": adapterSessionID,
            "PLUGIN_ROOT": installationURL.path,
            "PLUGIN_DATA": dataURL.path,
            "CLAUDE_PLUGIN_ROOT": installationURL.path,
            "CLAUDE_PLUGIN_DATA": dataURL.path,
        ], uniquingKeysWith: { _, runtime in runtime })
        environment.merge(runtimeContext.environment, uniquingKeysWith: { _, runtime in runtime })
        if manifest.name == NativeBrowserPluginIdentity.packageName,
           componentKey == NativeBrowserPluginIdentity.componentKey {
            // Older hosts drop isolated before calling the MCP. Only advertise it on capable hosts.
            environment["CHATOS_BROWSER_ISOLATED_SESSION"] = "1"
        }
#if os(macOS)
        if manifest.name == "open-computer-use", server.bin == "open-computer-use" {
            let managedAppRoot = dataURL
                .appendingPathComponent("managed-app", isDirectory: true)
                .path
            environment["VISUAL_COMPUTER_USE_MANAGED_APP_ROOT"] = managedAppRoot
            environment["OPEN_COMPUTER_USE_MANAGED_APP_ROOT"] = managedAppRoot
        }
#endif
        return .init(
            record: record,
            manifest: manifest,
            componentKey: componentKey,
            server: server,
            executableURL: executableURL,
            arguments: server.args.map {
                Self.expandingCompatibilityVariables(
                    $0,
                    installationPath: installationURL.path,
                    dataPath: dataURL.path
                )
            },
            environment: environment,
            installationURL: installationURL,
            visualSessionURL: visualSessionURL,
            artifactURL: artifactURL,
            displayName: server.agent?.displayName.nonEmptyTrimmed
                ?? manifest.interface?.displayName?.nonEmptyTrimmed
                ?? manifest.name,
            permissionSnapshot: permissionSnapshot,
            workspaceRoot: workspaceRoot,
            readOnlyProject: readOnlyProject
        )
    }

    private static func safeExecutableName(_ value: String) -> Bool {
        !value.isEmpty && value.count <= 128 && !value.contains("/") && value != "." && value != ".."
    }

    private static func expandingCompatibilityVariables(
        _ value: String,
        installationPath: String,
        dataPath: String
    ) -> String {
        var result = value
        for token in ["${PLUGIN_ROOT}", "$PLUGIN_ROOT", "${CLAUDE_PLUGIN_ROOT}", "$CLAUDE_PLUGIN_ROOT"] {
            result = result.replacingOccurrences(of: token, with: installationPath)
        }
        for token in ["${PLUGIN_DATA}", "$PLUGIN_DATA", "${CLAUDE_PLUGIN_DATA}", "$CLAUDE_PLUGIN_DATA"] {
            result = result.replacingOccurrences(of: token, with: dataPath)
        }
        return result
    }

    static func sha256(_ value: String) -> String {
        NativePluginHash.sha256(Data(value.utf8))
    }
}

private extension String {
    var nonEmptyTrimmed: String? {
        let value = trimmingCharacters(in: .whitespacesAndNewlines)
        return value.isEmpty ? nil : value
    }
}
