import Darwin
import Foundation

enum NativePluginNetworkAccess: Sendable, Equatable {
    case disabled
    case loopbackServer
}

struct NativePluginProcessLaunch: Sendable {
    var record: NativeInstalledPluginRecord
    var executableURL: URL
    var arguments: [String]
    var environment: [String: String]
    var installationURL: URL
    var writableDirectories: [URL]
    var writablePaths: [URL]
    var executableDirectories: [URL]
    var workspaceRoot: URL?
    var permissionSnapshot: Set<String>
    var networkAccess: NativePluginNetworkAccess
    var homeDirectory: URL?
    var managedBrowserAccess: Bool
    var readOnlyProject: Bool

    init(
        record: NativeInstalledPluginRecord,
        executableURL: URL,
        arguments: [String],
        environment: [String: String],
        installationURL: URL,
        writableDirectories: [URL],
        writablePaths: [URL] = [],
        executableDirectories: [URL] = [],
        workspaceRoot: URL?,
        permissionSnapshot: Set<String>,
        networkAccess: NativePluginNetworkAccess,
        homeDirectory: URL? = nil,
        managedBrowserAccess: Bool = false,
        readOnlyProject: Bool = false
    ) {
        self.record = record
        self.executableURL = executableURL
        self.arguments = arguments
        self.environment = environment
        self.installationURL = installationURL
        self.writableDirectories = writableDirectories
        self.writablePaths = writablePaths
        self.executableDirectories = executableDirectories
        self.workspaceRoot = workspaceRoot
        self.permissionSnapshot = permissionSnapshot
        self.networkAccess = networkAccess
        self.homeDirectory = homeDirectory
        self.managedBrowserAccess = managedBrowserAccess
        self.readOnlyProject = readOnlyProject
    }

    init(stdio launch: NativePreparedPluginLaunch) {
        let writableKeys = [
            "CHATOS_PLUGIN_DATA_DIR", "CHATOS_PLUGIN_CACHE_DIR", "CHATOS_PLUGIN_ARTIFACT_DIR",
            "CHATOS_PLUGIN_FILE_GRANT_DIR", "CHATOS_PLUGIN_VISUAL_SESSION_DIR",
        ]
        var writableDirectories = writableKeys.compactMap { launch.environment[$0] }
            .map { URL(fileURLWithPath: $0, isDirectory: true) }
        // Some Plugins use an atomic sibling directory (for example `<scope>.lock`)
        // while opening their isolated data/cache scope. Grant only those exact
        // sidecar paths; granting the whole `scopes/project` parent would let one
        // project-scoped process access sibling project state.
        let writablePaths = ["CHATOS_PLUGIN_DATA_DIR", "CHATOS_PLUGIN_CACHE_DIR"]
            .compactMap { launch.environment[$0] }
            .map { URL(fileURLWithPath: $0 + ".lock", isDirectory: true) }
        var executableDirectories = [
            launch.environment["VISUAL_COMPUTER_USE_MANAGED_APP_ROOT"],
            launch.environment["OPEN_COMPUTER_USE_MANAGED_APP_ROOT"],
        ].compactMap { $0 }
            .map { URL(fileURLWithPath: $0, isDirectory: true) }
        let isBrowserPlugin = launch.record.pluginKey == NativeBrowserPluginIdentity.marketplaceKey
            && launch.manifest.name == NativeBrowserPluginIdentity.packageName
            && launch.componentKey == NativeBrowserPluginIdentity.componentKey
        let isWebDesignPlugin = launch.record.pluginKey
            == NativeWebDesignPluginIdentity.marketplaceKey
            && launch.manifest.name == NativeWebDesignPluginIdentity.packageName
            && launch.componentKey == NativeWebDesignPluginIdentity.componentKey
        let isDocumentPlugin = launch.record.pluginKey
            == NativeDocumentPluginIdentity.marketplaceKey
            && launch.manifest.name == NativeDocumentPluginIdentity.packageName
            && launch.componentKey == NativeDocumentPluginIdentity.componentKey
        let hasManagedBrowserPermission = launch.permissionSnapshot.contains(
            "browser.managed.launch"
        )
        let requiresManagedBrowser = hasManagedBrowserPermission
            || isBrowserPlugin || isWebDesignPlugin || isDocumentPlugin
        let requiresLoopbackServer = hasManagedBrowserPermission
            || isBrowserPlugin || isWebDesignPlugin
        if requiresManagedBrowser {
            // Chromium mirrors profile caches from Application Support into Library/Caches.
            writableDirectories.append(contentsOf: Self.browserCacheWritableDirectories(
                environment: launch.environment
            ))
        }
        let browserHome = isBrowserPlugin
            && launch.permissionSnapshot.contains("browser.chrome.attach")
            ? FileManager.default.homeDirectoryForCurrentUser
            : nil
        if let browserHome {
            writableDirectories.append(contentsOf: Self.browserBridgeWritableDirectories(
                homeDirectory: browserHome
            ))
        }
        if requiresManagedBrowser {
            executableDirectories.append(contentsOf: Self.installedBrowserApplications())
        }
        if launch.permissionSnapshot.contains("system.developer-tools.read"),
           let cachePath = launch.environment["CHATOS_PLUGIN_CACHE_DIR"] {
            executableDirectories.append(URL(fileURLWithPath: cachePath, isDirectory: true))
        }
        self.init(
            record: launch.record,
            executableURL: launch.executableURL,
            arguments: launch.arguments,
            environment: launch.environment,
            installationURL: launch.installationURL,
            writableDirectories: writableDirectories,
            writablePaths: writablePaths,
            executableDirectories: executableDirectories,
            workspaceRoot: launch.workspaceRoot,
            permissionSnapshot: launch.permissionSnapshot,
            networkAccess: requiresLoopbackServer ? .loopbackServer : .disabled,
            homeDirectory: browserHome,
            managedBrowserAccess: requiresManagedBrowser,
            readOnlyProject: launch.readOnlyProject
        )
    }

    static func browserCacheWritableDirectories(
        environment: [String: String],
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> [URL] {
        let applicationSupport = homeDirectory
            .appendingPathComponent("Library/Application Support", isDirectory: true)
            .standardizedFileURL.path + "/"
        let cacheRoot = homeDirectory
            .appendingPathComponent("Library/Caches", isDirectory: true)
        return ["CHATOS_PLUGIN_DATA_DIR", "CHATOS_PLUGIN_CACHE_DIR"].compactMap { key in
            guard let path = environment[key] else { return nil }
            let standardizedPath = URL(fileURLWithPath: path, isDirectory: true)
                .standardizedFileURL.path
            guard standardizedPath.hasPrefix(applicationSupport) else { return nil }
            return cacheRoot.appendingPathComponent(
                String(standardizedPath.dropFirst(applicationSupport.count)),
                isDirectory: true
            )
        }
    }

    private static func browserBridgeWritableDirectories(
        homeDirectory: URL
    ) -> [URL] {
        let applicationSupport = homeDirectory
            .appendingPathComponent("Library/Application Support", isDirectory: true)
        return [
            applicationSupport.appendingPathComponent("Chatos/browser-bridge", isDirectory: true),
            applicationSupport.appendingPathComponent(
                "Google/Chrome/NativeMessagingHosts",
                isDirectory: true
            ),
            applicationSupport.appendingPathComponent(
                "Chromium/NativeMessagingHosts",
                isDirectory: true
            ),
            applicationSupport.appendingPathComponent(
                "Microsoft Edge/NativeMessagingHosts",
                isDirectory: true
            ),
        ]
    }

    private static func installedBrowserApplications() -> [URL] {
        [
            "/Applications/Google Chrome.app",
            "/Applications/Google Chrome for Testing.app",
            "/Applications/Chromium.app",
            "/Applications/Microsoft Edge.app",
            "/Applications/Firefox.app",
        ].compactMap { path in
            guard FileManager.default.fileExists(atPath: path) else { return nil }
            return URL(fileURLWithPath: path, isDirectory: true)
        }
    }
}

struct NativeSandboxedPluginProcess: Sendable {
    var executableURL: URL
    var arguments: [String]
    var environment: [String: String]
}

enum NativePluginProcessLauncher {
    static func prepare(_ launch: NativePluginProcessLaunch) throws -> NativeSandboxedPluginProcess {
        try NativePluginInstallationIntegrity.verify(
            record: launch.record,
            installationURL: launch.installationURL
        )
        for directory in launch.writableDirectories {
            try FileManager.default.createDirectory(
                at: directory,
                withIntermediateDirectories: true
            )
        }
        for path in launch.writablePaths {
            try FileManager.default.createDirectory(
                at: path.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
        }
        let sandboxExecutable = NativePluginSandboxProfile.executableURL
        var environment = NativePluginProcessEnvironment.make(
            overrides: launch.environment,
            homeDirectory: launch.homeDirectory?.path
        )
        if launch.permissionSnapshot.contains("system.developer-tools.read") {
            // swift-driver normally launches compiler jobs through another
            // sandbox-exec process. Seatbelt rejects nested initialization when
            // the Plugin already runs inside ChatOS's sandbox, so make the
            // compiler rely on the existing outer boundary instead.
            environment["ADDITIONAL_SWIFT_DRIVER_FLAGS"] = "-disable-sandbox"
        }
        if launch.permissionSnapshot.contains("process.spawn"),
           let processList = NativePluginProcessEnvironment.bundledProcessListExecutable() {
            environment["PATH"] = [
                processList.deletingLastPathComponent().path,
                environment["PATH"],
            ].compactMap { $0 }.joined(separator: ":")
        }
        environment["CHATOS_PLUGIN_SANDBOX"] = "macos-seatbelt"
        return .init(
            executableURL: sandboxExecutable,
            arguments: [sandboxExecutable.path]
                + (try NativePluginSandboxProfile.arguments(for: launch)),
            environment: environment
        )
    }
}

enum NativePluginSandboxProfile {
    static let executableURL = URL(fileURLWithPath: "/usr/bin/sandbox-exec")

    static func arguments(for launch: NativePluginProcessLaunch) throws -> [String] {
        guard FileManager.default.isExecutableFile(atPath: executableURL.path) else {
            throw NativePluginRuntimeError.permissionDenied(
                "当前 macOS 无法提供 Plugin 进程隔离"
            )
        }
        let profile = try profile(for: launch)
        return ["-p", profile, launch.executableURL.path] + launch.arguments
    }

    private static func profile(for launch: NativePluginProcessLaunch) throws -> String {
        var rules = [
            "(version 1)",
            "(deny default)",
            "(import \"system.sb\")",
            "(allow process-exec (subpath \"/System\") (subpath \"/usr\") (subpath \"/bin\") (subpath \"/opt/homebrew\") (subpath \"/usr/local\") \(literal(launch.installationURL.path)))",
            "(allow process-fork)",
            "(allow signal (target same-sandbox))",
            "(allow sysctl-read)",
            "(allow mach-lookup (global-name \"com.apple.cfprefsd.agent\") (global-name \"com.apple.system.logger\") (global-name \"com.apple.system.notification_center\") (global-name \"com.apple.securityd\") (global-name \"com.apple.system.opendirectoryd.libinfo\") (global-name \"com.apple.FSEvents\"))",
            "(allow file-read-metadata)",
            "(allow file-read* (subpath \"/System\") (subpath \"/usr\") (subpath \"/bin\") (subpath \"/opt/homebrew\") (subpath \"/usr/local\") (subpath \"/Library/Apple\") \(literal(launch.installationURL.path)))",
        ]
        if launch.permissionSnapshot.contains("process.spawn") {
            // PTY-backed process tools (including REA process capture) open the
            // multiplexor, configure its dynamically allocated slave, and query
            // their own PID while posix_spawn prepares the helper process.
            rules.append("(allow pseudo-tty)")
            rules.append("(allow process-info-listpids)")
            rules.append("(allow process-info-pidinfo (target same-sandbox))")
            rules.append("(allow file-read* file-write* file-ioctl (literal \"/dev/ptmx\") (regex #\"^/dev/ttys[0-9a-f]+$\"))")
            if let processList = NativePluginProcessEnvironment.bundledProcessListExecutable() {
                rules.append("(allow file-read* \(literal(processList.path)))")
                rules.append("(allow process-exec \(literal(processList.path)))")
            }
        }
        for directory in launch.writableDirectories {
            rules.append("(allow file-read* file-write* \(literal(directory.path)))")
        }
        for path in launch.writablePaths {
            rules.append("(allow file-read* file-write* \(literal(path.path)))")
        }
        for directory in launch.executableDirectories {
            rules.append("(allow file-read* \(literal(directory.path)))")
            rules.append("(allow process-exec \(literal(directory.path)))")
        }
        let computerPermissions: Set<String> = [
            "computer.control", "computer.accessibility", "computer.screen-recording",
        ]
        let hasComputerPermission = !launch.permissionSnapshot.isDisjoint(
            with: computerPermissions
        )
        if launch.managedBrowserAccess || hasComputerPermission {
            rules.append("(allow user-preference-read)")
            // ScreenCaptureKit returns captured frames as IOSurface-backed
            // objects from replayd. Permit only the IOSurface root client
            // needed to decode that response; do not grant general IOKit or
            // GPU user-client access to the Plugin process.
            rules.append("(allow iokit-open-user-client (iokit-user-client-class \"IOSurfaceRootUserClient\"))")
        }
        if hasComputerPermission {
            rules.append("(allow mach-lookup (global-name \"com.apple.tccd\") (global-name \"com.apple.tccd.system\") (global-name \"com.apple.windowserver.active\") (global-name \"com.apple.WindowServer\") (global-name \"com.apple.CARenderServer\") (global-name \"com.apple.coreservices.launchservicesd\") (global-name \"com.apple.dock.fullscreen\") (global-name \"com.apple.replayd\") (global-name-regex #\"^com[.]apple[.]pasteboard[.][0-9]+$\") (global-name-regex #\"^com[.]apple[.]distributed_notifications.*$\"))")
        }
        if launch.permissionSnapshot.contains("computer.control") {
            // VisionKit sends the selected screenshot crop to the local text
            // analysis service. No network access or general GPU access is needed.
            rules.append("(allow mach-lookup (global-name \"com.apple.mediaanalysisd.service.public\"))")
        }
        if launch.managedBrowserAccess {
            // Chromium's macOS process singleton always places its Unix socket in
            // DARWIN_USER_TEMP_DIR, even when TMPDIR and --user-data-dir point at
            // the Plugin cache. Restrict the exception to Chromium's randomized
            // singleton directories rather than exposing the user's whole temp root.
            // Seatbelt evaluates the canonical vnode path (`/private/var/...`),
            // while Foundation commonly reports the same directory through the
            // `/var/...` compatibility symlink. A regex built from the latter
            // never matches Chromium's ProcessSingleton directory and Chrome
            // exits with code 21 before DevTools starts.
            let temporaryRoot = Self.canonicalPath(
                Self.darwinUserDirectory(_CS_DARWIN_USER_TEMP_DIR)
                    ?? FileManager.default.temporaryDirectory.path
            )
            let browserTemporaryPath = Self.regexLiteral(temporaryRoot)
            rules.append("(allow file-read* file-write* (regex #\"^\(browserTemporaryPath)/[.]?(com[.]google[.](Chrome([.]forTesting)?|chrome[.]for[.]testing)|org[.]chromium[.]Chromium|com[.]microsoft[.](Edge|edgemac))[.][^/]+(/.*)?$\"))")
            if let userDirectory = Self.darwinUserDirectory(_CS_DARWIN_USER_DIR) {
                let codeSignCloneRoot = URL(fileURLWithPath: userDirectory, isDirectory: true)
                    .deletingLastPathComponent()
                    .appendingPathComponent("X", isDirectory: true).path
                let browserCodeSignPath = Self.regexLiteral(
                    Self.canonicalPath(codeSignCloneRoot)
                )
                rules.append("(allow file-read* file-write* (regex #\"^\(browserCodeSignPath)/(com[.]google[.](Chrome([.]forTesting)?|chrome[.]for[.]testing)|org[.]chromium[.]Chromium|com[.]microsoft[.](Edge|edgemac))[.]code_sign_clone(/.*)?$\"))")
            }
            rules.append("(allow network* (local unix-socket))")
            // The host Seatbelt profile remains the security boundary. Chromium's
            // nested sandbox cannot initialize inside it, so allow only the macOS
            // app services and browser-owned Mach names needed during startup.
            rules.append("(allow iokit-open)")
            rules.append("""
                (allow mach-lookup
                  (global-name "com.apple.coreservices.launchservicesd")
                  (global-name "com.apple.lsd.mapdb")
                  (global-name "com.apple.lsd.modifydb")
                  (global-name "com.apple.CoreServices.coreservicesd")
                  (global-name "com.apple.windowserver.active")
                  (global-name "com.apple.WindowServer")
                  (global-name "com.apple.CARenderServer")
                  (global-name "com.apple.hiservices-xpcservice")
                  (global-name "com.apple.dock.server")
                  (global-name "com.apple.dock.fullscreen")
                  (global-name "com.apple.window_proxies")
                  (global-name "com.apple.windowmanager.server")
                  (global-name "com.apple.distributed_notifications@Uv3")
                  (global-name "com.apple.system.notification_center")
                  (global-name "com.apple.runningboard")
                  (global-name "com.apple.fonts")
                  (global-name "com.apple.logd")
                  (global-name "com.apple.touchbarserver.mig")
                  (global-name "com.apple.tccd.system")
                  (global-name "com.apple.system.opendirectoryd.api")
                  (global-name-prefix "org.chromium.")
                  (global-name-regex #"^(com[.]google[.](Chrome([.]forTesting)?|chrome[.]for[.]testing)|org[.]chromium[.]Chromium|com[.]microsoft[.]edgemac)[.].+$"))
                """)
            rules.append("""
                (allow mach-register
                  (local-name-prefix "")
                  (global-name-prefix "org.chromium.")
                  (global-name-regex #"^(com[.]google[.](Chrome([.]forTesting)?|chrome[.]for[.]testing)|org[.]chromium[.]Chromium|com[.]microsoft[.]edgemac)[.].+$"))
                """)
            rules.append("(allow ipc-posix-shm-read-data (ipc-posix-name \"apple.shm.notification_center\"))")
        }
        if let workspace = launch.workspaceRoot?.standardizedFileURL.resolvingSymlinksInPath().path {
            if launch.permissionSnapshot.contains("workspace.write") {
                rules.append("(allow file-read* file-write* \(literal(workspace)))")
            } else if launch.permissionSnapshot.contains("workspace.read") {
                rules.append("(allow file-read* \(literal(workspace)))")
            }
        }
        if launch.networkAccess == .loopbackServer {
            rules.append("(allow network-inbound (local ip \"localhost:*\"))")
            rules.append("(allow network-outbound (remote ip \"localhost:*\"))")
        }
        if launch.permissionSnapshot.contains("network.client") {
            rules.append("(allow network-outbound)")
        }
        if launch.permissionSnapshot.contains("system.developer-tools.read") {
            for directory in [
                "/Applications/Xcode.app",
                "/Library/Developer/CommandLineTools",
            ] {
                rules.append("(allow file-read* \(literal(directory)))")
                rules.append("(allow process-exec \(literal(directory)))")
            }
            // xcrun uses DARWIN_USER_TEMP_DIR for a short-lived SDK lookup cache even
            // when the child process has an isolated TMPDIR. Keep this exception to
            // xcrun's randomized cache files instead of exposing the user's temp tree.
            let temporaryRoot = Self.canonicalPath(
                FileManager.default.temporaryDirectory.path
            )
            let escapedTemporaryRoot = Self.regexLiteral(temporaryRoot)
            rules.append("(allow file-read* file-write* (regex #\"^\(escapedTemporaryRoot)/xcrun_db(-[^/]+)?$\"))")
            // xcodebuild checks the machine-wide license record before xcrun can
            // compile REA's process ownership helper. Without this narrow read,
            // xcodebuild reports exit 69 as if the license had not been accepted.
            rules.append("(allow file-read-data (literal \"/Library/Preferences/com.apple.dt.Xcode.plist\"))")
            // Swift writes imported SDK modules below the Darwin per-user cache
            // while compiling REA's ownership helper. Scope the exception to the
            // compiler's ModuleCache instead of exposing the full cache root.
            if let cacheRoot = Self.darwinUserDirectory(_CS_DARWIN_USER_CACHE_DIR) {
                let moduleCache = URL(fileURLWithPath: cacheRoot, isDirectory: true)
                    .appendingPathComponent("clang", isDirectory: true)
                    .appendingPathComponent("ModuleCache", isDirectory: true)
                    .path
                rules.append("(allow file-read* file-write* \(literal(moduleCache)))")
            }
        }
        if launch.readOnlyProject, let workspace = launch.workspaceRoot {
            // This also protects the project if a plugin runtime directory overlaps it.
            rules.append("(deny file-write* \(literal(workspace.path)))")
        }
        // All sockets beyond explicitly declared loopback or outbound access remain denied.
        return rules.joined(separator: "\n")
    }

    static func canonicalPath(_ path: String) -> String {
        var candidate = URL(fileURLWithPath: path).standardizedFileURL
        var missingComponents: [String] = []
        while true {
            var resolved = [CChar](repeating: 0, count: Int(PATH_MAX))
            if candidate.path.withCString({ realpath($0, &resolved) }) != nil {
                let ancestor = String(
                    decoding: resolved.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) },
                    as: UTF8.self
                )
                return missingComponents.reversed().reduce(ancestor) { partial, component in
                    URL(fileURLWithPath: partial, isDirectory: true)
                        .appendingPathComponent(component).path
                }
            }
            let parent = candidate.deletingLastPathComponent()
            guard parent.path != candidate.path else { return candidate.path }
            missingComponents.append(candidate.lastPathComponent)
            candidate = parent
        }
    }

    static func darwinUserDirectory(_ key: Int32) -> String? {
        let requiredLength = confstr(key, nil, 0)
        guard requiredLength > 0 else { return nil }
        var buffer = [CChar](repeating: 0, count: requiredLength)
        guard confstr(key, &buffer, requiredLength) > 0 else {
            return nil
        }
        return String(
            decoding: buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) },
            as: UTF8.self
        )
    }

    private static func literal(_ path: String) -> String {
        let canonical = canonicalPath(path)
        let escaped = canonical
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        return "(subpath \"\(escaped)\")"
    }

    private static func regexLiteral(_ path: String) -> String {
        NSRegularExpression.escapedPattern(for: path)
            .replacingOccurrences(of: "\"", with: "\\\"")
    }
}
