@testable import ChatOSConnector
import ChatOSCore
import Darwin
import Foundation
import Testing

extension NativePluginRuntimeTests {
    @Test("Computer Use receives only the macOS UI services required by its declared permission")
    func computerUseSandboxIncludesRequiredUIServices() throws {
        let installation = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: installation, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: installation) }
        let record = try nativePluginTestRecord(
            installationURL: installation,
            pluginID: "computer-use-plugin"
        )
        let permitted = NativePluginProcessLaunch(
            record: record,
            executableURL: URL(fileURLWithPath: "/bin/sh"),
            arguments: [],
            environment: [:],
            installationURL: installation,
            writableDirectories: [],
            workspaceRoot: nil,
            permissionSnapshot: ["process.spawn", "computer.control"],
            networkAccess: .disabled
        )
        let permittedProfile = try #require(
            NativePluginSandboxProfile.arguments(for: permitted).dropFirst().first
        )
        #expect(permittedProfile.contains("(allow user-preference-read)"))
        #expect(permittedProfile.contains("com.apple.CARenderServer"))
        #expect(permittedProfile.contains("com.apple.coreservices.launchservicesd"))
        #expect(permittedProfile.contains("com.apple.dock.fullscreen"))
        #expect(permittedProfile.contains("com.apple.replayd"))
        #expect(permittedProfile.contains("(global-name \"com.apple.mediaanalysisd.service.public\")"))
        #expect(!permittedProfile.contains("(allow network-outbound"))
        #expect(permittedProfile.contains("IOSurfaceRootUserClient"))
        #expect(!permittedProfile.contains("IOGPUDeviceUserClient"))
        #expect(permittedProfile.contains("com[.]apple[.]pasteboard"))
        #expect(permittedProfile.contains("com[.]apple[.]distributed_notifications"))

        var denied = permitted
        denied.permissionSnapshot = ["process.spawn"]
        let deniedProfile = try #require(
            NativePluginSandboxProfile.arguments(for: denied).dropFirst().first
        )
        #expect(!deniedProfile.contains("(allow user-preference-read)"))
        #expect(!deniedProfile.contains("com.apple.CARenderServer"))
        #expect(!deniedProfile.contains("com.apple.replayd"))
        #expect(!deniedProfile.contains("com.apple.mediaanalysisd"))
        #expect(!deniedProfile.contains("IOSurfaceRootUserClient"))
        #expect(!deniedProfile.contains("com[.]apple[.]pasteboard"))

        for permission in ["computer.accessibility", "computer.screen-recording"] {
            denied.permissionSnapshot = ["process.spawn", permission]
            let profile = try #require(NativePluginSandboxProfile.arguments(for: denied).dropFirst().first)
            #expect(!profile.contains("com.apple.mediaanalysisd"))
        }
    }

    @Test("developer analysis sandbox access requires explicit manifest permissions")
    func developerAnalysisSandboxIsPermissionGated() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        let installation = root.appendingPathComponent("plugin", isDirectory: true)
        let executable = installation
            .appendingPathComponent("bin", isDirectory: true)
            .appendingPathComponent("analysis-mcp")
        try FileManager.default.createDirectory(
            at: executable.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        defer { try? FileManager.default.removeItem(at: root) }
        try Data("#!/bin/sh\n".utf8).write(to: executable)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o755],
            ofItemAtPath: executable.path
        )
        let manifest = try JSONDecoder().decode(
            NativePluginManifest.self,
            from: Data("""
            {
              "schemaVersion":3,
              "name":"analysis-mcp",
              "version":"1.0.0",
              "mcpServers":{"analysis":{"type":"stdio","bin":"analysis-mcp"}},
              "permissions":[
                {"permission":"process.spawn","required":true},
                {"permission":"network.client","required":true},
                {"permission":"system.developer-tools.read","required":true},
                {"permission":"browser.managed.launch","required":true}
              ]
            }
            """.utf8)
        )
        let record = try nativePluginTestRecord(
            installationURL: installation,
            pluginID: "developer-analysis-plugin",
            version: "1.0.0"
        )
        let permissions: Set<String> = [
            "process.spawn",
            "network.client",
            "system.developer-tools.read",
            "browser.managed.launch",
        ]
        let prepared = try NativePluginManifestLoader.prepare(
            record: record,
            manifest: manifest,
            componentKey: "analysis",
            serverKey: nil,
            adapterSessionID: "analysis-session",
            ownerUserID: "user-1",
            deviceID: "device-1",
            workspaceRoot: nil,
            permissionSnapshot: permissions,
            runtimeRootURL: root.appendingPathComponent("runtime", isDirectory: true)
        )
        let permitted = NativePluginProcessLaunch(stdio: prepared)
        #expect(permitted.networkAccess == .loopbackServer)
        let installedBrowserPaths = [
            "/Applications/Google Chrome.app", "/Applications/Google Chrome for Testing.app",
            "/Applications/Chromium.app",
            "/Applications/Microsoft Edge.app", "/Applications/Firefox.app",
        ].filter(FileManager.default.fileExists(atPath:))
        #expect(Set(permitted.executableDirectories.map(\.path)).isSuperset(of: installedBrowserPaths))
        let permittedProfile = try #require(
            NativePluginSandboxProfile.arguments(for: permitted).dropFirst().first
        )
        #expect(permittedProfile.contains("(allow pseudo-tty)"))
        #expect(permittedProfile.contains("(allow process-info-listpids)"))
        #expect(permittedProfile.contains("(allow process-info-pidinfo (target same-sandbox))"))
        #expect(permittedProfile.contains("(literal \"/dev/ptmx\")"))
        #expect(permittedProfile.contains("^/dev/ttys[0-9a-f]+$"))
        #expect(permittedProfile.contains("(allow network-outbound)"))
        #expect(permittedProfile.contains(
            NativePluginSandboxProfile.canonicalPath("/Applications/Xcode.app")
        ))
        #expect(permittedProfile.contains("/Library/Developer/CommandLineTools"))
        let preparedCache = try #require(prepared.environment["CHATOS_PLUGIN_CACHE_DIR"])
        let canonicalPreparedCache = NativePluginSandboxProfile.canonicalPath(preparedCache)
        #expect(permittedProfile.contains("(allow process-exec (subpath \"\(canonicalPreparedCache)\"))"))
        let temporaryRoot = NativePluginSandboxProfile.canonicalPath(
            FileManager.default.temporaryDirectory.path
        )
        let escapedTemporaryRoot = NSRegularExpression.escapedPattern(for: temporaryRoot)
            .replacingOccurrences(of: "\"", with: "\\\"")
        #expect(permittedProfile.contains(
            "^\(escapedTemporaryRoot)/xcrun_db(-[^/]+)?$"
        ))
        #expect(permittedProfile.contains(
            "(allow file-read-data (literal \"/Library/Preferences/com.apple.dt.Xcode.plist\"))"
        ))
        let permittedProcess = try NativePluginProcessLauncher.prepare(permitted)
        #expect(
            permittedProcess.environment["ADDITIONAL_SWIFT_DRIVER_FLAGS"]
                == "-disable-sandbox"
        )
        let cacheLength = confstr(_CS_DARWIN_USER_CACHE_DIR, nil, 0)
        guard cacheLength > 0 else {
            Issue.record("DARWIN_USER_CACHE_DIR is unavailable")
            return
        }
        var cacheBuffer = [CChar](repeating: 0, count: cacheLength)
        #expect(confstr(_CS_DARWIN_USER_CACHE_DIR, &cacheBuffer, cacheLength) > 0)
        let cachePath = String(
            decoding: cacheBuffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) },
            as: UTF8.self
        )
        let moduleCache = URL(fileURLWithPath: cachePath, isDirectory: true)
            .appendingPathComponent("clang", isDirectory: true)
            .appendingPathComponent("ModuleCache", isDirectory: true)
            .path
        let canonicalModuleCache = NativePluginSandboxProfile.canonicalPath(moduleCache)
        #expect(permittedProfile.contains("(subpath \"\(canonicalModuleCache)\")"))
        #expect(!permittedProfile.contains("(subpath \"\(temporaryRoot)\")"))

        let restricted = NativePluginProcessLaunch(
            record: record,
            executableURL: executable,
            arguments: [],
            environment: [:],
            installationURL: installation,
            writableDirectories: [],
            workspaceRoot: nil,
            permissionSnapshot: ["process.spawn"],
            networkAccess: .disabled
        )
        let restrictedProfile = try #require(
            NativePluginSandboxProfile.arguments(for: restricted).dropFirst().first
        )
        #expect(restrictedProfile.contains("(allow pseudo-tty)"))
        #expect(restrictedProfile.contains("(allow process-info-listpids)"))
        #expect(restrictedProfile.contains("(allow process-info-pidinfo (target same-sandbox))"))
        #expect(restrictedProfile.contains("(literal \"/dev/ptmx\")"))
        #expect(restrictedProfile.contains("^/dev/ttys[0-9a-f]+$"))
        #expect(!restrictedProfile.contains("(allow network-outbound)"))
        #expect(!restrictedProfile.contains("/Applications/Xcode.app"))
        #expect(!restrictedProfile.contains("/Library/Developer/CommandLineTools"))
        #expect(!restrictedProfile.contains("/Library/Preferences/com.apple.dt.Xcode.plist"))
        #expect(!restrictedProfile.contains(canonicalModuleCache))
        #expect(!restrictedProfile.contains("xcrun_db-"))
        let restrictedProcess = try NativePluginProcessLauncher.prepare(restricted)
        #expect(restrictedProcess.environment["ADDITIONAL_SWIFT_DRIVER_FLAGS"] == nil)

        let withoutSpawn = NativePluginProcessLaunch(
            record: record,
            executableURL: executable,
            arguments: [],
            environment: [:],
            installationURL: installation,
            writableDirectories: [],
            workspaceRoot: nil,
            permissionSnapshot: [],
            networkAccess: .disabled
        )
        let withoutSpawnProfile = try #require(
            NativePluginSandboxProfile.arguments(for: withoutSpawn).dropFirst().first
        )
        #expect(!withoutSpawnProfile.contains("(allow pseudo-tty)"))
        #expect(!withoutSpawnProfile.contains("process-info-pidinfo"))
        #expect(!withoutSpawnProfile.contains("process-info-listpids"))
        #expect(!withoutSpawnProfile.contains("/dev/ptmx"))
        #expect(!withoutSpawnProfile.contains("/dev/ttys"))
    }

    @Test("Web Design receives isolated temporary storage and managed browser access")
    func webDesignPluginLaunchSupportsVisualVerification() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        let installation = root.appendingPathComponent("plugin", isDirectory: true)
        let executable = installation
            .appendingPathComponent("bin", isDirectory: true)
            .appendingPathComponent("chatos-web-design-studio")
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(
            at: executable.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try Data("#!/bin/sh\n".utf8).write(to: executable)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o755],
            ofItemAtPath: executable.path
        )
        let manifest = try JSONDecoder().decode(
            NativePluginManifest.self,
            from: Data("""
            {
              "schemaVersion":3,
              "name":"chatos-web-design-studio",
              "version":"3.0.25",
              "mcpServers":{
                "web-design-mcp":{
                  "type":"stdio",
                  "bin":"chatos-web-design-studio",
                  "args":["mcp"]
                }
              },
              "permissions":[
                {"permission":"process.spawn","required":true},
                {"permission":"artifact.create","required":true}
              ],
              "runtimeContext":{
                "scope":"project",
                "components":["web-design-mcp"],
                "required":[],
                "optional":["project.id","workspace.id","workspace.root"],
                "storageIsolation":"project",
                "missingContext":"device"
              }
            }
            """.utf8)
        )
        let record = NativeInstalledPluginRecord(
            pluginID: "web-design-plugin",
            releaseID: "release-1",
            version: "3.0.25",
            artifactSHA256: String(repeating: "b", count: 64),
            installationPath: installation.path,
            installedAt: "2026-10-07T00:00:00Z",
            pluginKey: NativeWebDesignPluginIdentity.marketplaceKey,
            packageFileSHA256: try NativePluginInstallationIntegrity.snapshot(
                installationURL: installation,
                maximumFiles: 100,
                maximumBytes: 1_024 * 1_024
            )
        )
        let prepared = try NativePluginManifestLoader.prepare(
            record: record,
            manifest: manifest,
            componentKey: NativeWebDesignPluginIdentity.componentKey,
            serverKey: nil,
            adapterSessionID: "web-design-session",
            ownerUserID: "user-1",
            deviceID: "device-1",
            workspaceID: "workspace-1",
            workspaceRoot: root.appendingPathComponent("workspace", isDirectory: true),
            projectID: "project-1",
            permissionSnapshot: ["process.spawn", "artifact.create"],
            runtimeRootURL: root.appendingPathComponent("runtime", isDirectory: true)
        )

        let launch = NativePluginProcessLaunch(stdio: prepared)
        #expect(launch.networkAccess == .loopbackServer)
        #expect(launch.homeDirectory == nil)
        let dataDirectory = try #require(prepared.environment["CHATOS_PLUGIN_DATA_DIR"])
        let cacheDirectory = try #require(prepared.environment["CHATOS_PLUGIN_CACHE_DIR"])
        #expect(launch.writablePaths.map(\.path).contains(dataDirectory + ".lock"))
        #expect(launch.writablePaths.map(\.path).contains(cacheDirectory + ".lock"))
        let process = try NativePluginProcessLauncher.prepare(launch)
        #expect(process.environment["HOME"] == prepared.environment["CHATOS_PLUGIN_DATA_DIR"])
        #expect(process.environment["TMPDIR"] == prepared.environment["CHATOS_PLUGIN_CACHE_DIR"])
        #expect(process.environment["CHATOS_PLUGIN_SANDBOX"] == "macos-seatbelt")
        #expect(launch.managedBrowserAccess)
        let sandboxProfile = try #require(process.arguments.dropFirst(2).first)
        #expect(sandboxProfile.contains("com.apple.FSEvents"))
        #expect(sandboxProfile.contains(dataDirectory + ".lock") && sandboxProfile.contains(cacheDirectory + ".lock"))
        #expect(sandboxProfile.contains("(allow iokit-open)") && sandboxProfile.contains("(allow network* (local unix-socket))"))
        #expect(sandboxProfile.contains("com[.]google[.](Chrome"))
        let browserServices = ["com.apple.lsd.mapdb", "com.apple.hiservices-xpcservice", "com.apple.runningboard",
                               "com.apple.tccd.system", "(global-name-prefix \"org.chromium.\")",
                               "(local-name-prefix \"\")", "apple.shm.notification_center", "code_sign_clone", "chrome[.]for[.]testing"]
        #expect(browserServices.allSatisfy { sandboxProfile.contains($0) })
        #expect(!sandboxProfile.contains("(global-name \"com.apple.tccd\")") && !sandboxProfile.contains("com.apple.replayd"))
        let temporaryRoot = NativePluginSandboxProfile.canonicalPath(try #require(
            NativePluginSandboxProfile.darwinUserDirectory(_CS_DARWIN_USER_TEMP_DIR)
        ))
        let escapedTemporaryRoot = NSRegularExpression.escapedPattern(for: temporaryRoot)
            .replacingOccurrences(of: "\"", with: "\\\"")
        #expect(sandboxProfile.contains(
            "^\(escapedTemporaryRoot)/[.]?(com[.]google[.](Chrome([.]forTesting)?|chrome[.]for[.]testing)|org[.]chromium[.]Chromium|com[.]microsoft[.](Edge|edgemac))"
        ))
        #expect(!sandboxProfile.contains("(subpath \"\(temporaryRoot)\")"))
    }
}
