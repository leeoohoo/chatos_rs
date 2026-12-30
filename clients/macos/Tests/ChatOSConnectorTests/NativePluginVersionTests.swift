import ChatOSCore
import Testing
@testable import ChatOSConnector

struct NativePluginVersionTests {
    @Test
    func pluginUpdateStateUsesInstalledReleaseVersionAndArtifact() {
        let installed = NativeInstalledPluginRecord(
            pluginID: "plugin-a",
            releaseID: "release-1",
            version: "0.1.2",
            artifactSHA256: String(repeating: "a", count: 64),
            installationPath: "/tmp/plugin-a/0.1.2",
            installedAt: "2026-09-04T00:00:00Z"
        )
        #expect(!NativeLocalConnectorService.pluginUpdateAvailable(
            installed: installed,
            release: .init(
                id: "release-1",
                version: "0.1.2",
                artifactSHA256: String(repeating: "a", count: 64),
                npmPackage: nil
            )
        ))
        #expect(!NativeLocalConnectorService.pluginUpdateAvailable(
            installed: installed,
            release: .init(
                id: "release-republished",
                version: "0.1.2",
                artifactSHA256: String(repeating: "a", count: 64),
                npmPackage: nil
            )
        ))
        #expect(NativeLocalConnectorService.pluginUpdateAvailable(
            installed: installed,
            release: .init(
                id: "release-2",
                version: "0.1.3",
                artifactSHA256: String(repeating: "b", count: 64),
                npmPackage: nil
            )
        ))
        #expect(!NativeLocalConnectorService.pluginUpdateAvailable(
            installed: installed,
            release: .init(
                id: "release-missing-version",
                version: nil,
                artifactSHA256: String(repeating: "b", count: 64),
                npmPackage: nil
            )
        ))
    }

    @Test
    func macOSPlatformGateRejectsWindowsOnlyPlugins() {
        #expect(NativePluginManifestLoader.macOSCompatible([]))
        #expect(NativePluginManifestLoader.macOSCompatible(["macos"]))
        #if arch(arm64)
        #expect(NativePluginManifestLoader.macOSCompatible(["macos-arm64"]))
        #elseif arch(x86_64)
        #expect(NativePluginManifestLoader.macOSCompatible(["macos-x64"]))
        #endif
        #expect(!NativePluginManifestLoader.macOSCompatible(["windows-x64", "windows-arm64"]))
    }

    @Test
    func pluginUpdateDetectsMultiDigitMinorVersionIncrease() {
        let installed = NativeInstalledPluginRecord(
            pluginID: "plugin-a",
            releaseID: "release-1",
            version: "0.10.0",
            artifactSHA256: String(repeating: "a", count: 64),
            installationPath: "/tmp/plugin-a/0.10.0",
            installedAt: "2026-09-07T00:00:00Z"
        )

        #expect(NativeLocalConnectorService.pluginUpdateAvailable(
            installed: installed,
            release: .init(
                id: "release-2",
                version: "0.11.0",
                artifactSHA256: String(repeating: "b", count: 64),
                npmPackage: nil
            )
        ))
    }
}
