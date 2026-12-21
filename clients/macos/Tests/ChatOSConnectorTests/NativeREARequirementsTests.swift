import ChatOSCore
import Foundation
import Testing
@testable import ChatOSConnector

struct NativeREARequirementsTests {
    typealias Requirements = NativeREARequirements

    private actor Listener {
        var running = false
        func set(_ value: Bool) { running = value }
    }

    private func requirements(
        permissions: Set<String> = ["network.client"], environment: [String: String] = [:],
        probe: @escaping @Sendable () async -> Bool = { Issue.record("Unexpected connection"); return false }
    ) throws -> Requirements {
        try #require(Requirements(
            package: "rea-agents", source: .customMCP, permissions: permissions,
            environment: environment, probe: probe
        ))
    }

    @Test func onlyTheInstalledNPMProviderGetsTheseChecks() {
        for (package, source) in [("other", LocalConnectorPluginSource.customMCP), ("rea-agents", .localPlugin)] {
            let unrelated = Requirements(package: package, source: source, permissions: [], environment: [:])
            #expect(unrelated == nil)
        }
    }

    @Test func disabledPermissionAndCustomEndpointNeverProbeTheHost() async throws {
        let restricted = try requirements(permissions: [])
        let denied = await restricted.preflight(tool: "open_jeb_project", arguments: .object([:]))
        #expect(denied == Requirements.permissionHint)
        let custom = try requirements(environment: ["REA_JEB_MCP_URL": "http://127.0.0.1:9082/mcp"])
        let deferred = await custom.preflight(tool: "open_jeb_project", arguments: .object([:]))
        #expect(deferred == nil)
        let reason = try await custom.healthIssue(tools: Requirements.jebTools) {
            .object(["isError": .bool(true), "content": .array([.string("private detail")])])
        }
        #expect(reason == Requirements.serviceHint)
    }

    @Test func scopedFailureAndRecoveryDoNotRequireANewSession() async throws {
        let listener = Listener()
        var checks = try requirements { await listener.running }
        await checks.checkDiscovery(tools: Requirements.jebTools)
        #expect(checks.hint(for: "open_jeb_project") == Requirements.offlineHint)
        let issue = try await checks.healthIssue(tools: Requirements.jebTools) {
            Issue.record("Offline check must not call the client")
            return .null
        }
        #expect(issue == Requirements.offlineHint)
        for name in Requirements.jebTools {
            let rejected = await checks.preflight(tool: name, arguments: .object([:]))
            #expect(rejected == issue)
        }
        let other = await checks.preflight(tool: "runtime_snapshot", arguments: .object([:]))
        #expect(other == nil)
        await listener.set(true)
        let recovered = await checks.preflight(tool: "open_jeb_project", arguments: .object([:]))
        #expect(recovered == nil)
        let malformed = try await checks.healthIssue(tools: Requirements.jebTools) { .object([:]) }
        #expect(malformed == Requirements.serviceHint)
        let healthy = try await checks.healthIssue(tools: Requirements.jebTools) {
            .object(["content": .array([.object(["type": .string("text"), "text": .string("ok")])])])
        }
        #expect(healthy == nil)
        await listener.set(false)
        let stopped = await checks.preflight(tool: "open_jeb_project", arguments: .object([:]))
        #expect(stopped == Requirements.offlineHint)
    }

    @Test func androidArgumentsAreCheckedWithoutReadingFiles() async throws {
        var checks = try requirements()
        await checks.checkDiscovery(tools: ["inspect_android_method", "other"])
        for path in ["example.CLASS", "/dir/test.jar", "Test.class"] {
            let args = NativeJSONValue.object(["path": .string(path)])
            let rejected = await checks.preflight(tool: "inspect_android_method", arguments: args)
            #expect(rejected == Requirements.androidHint)
            let unaffected = await checks.preflight(tool: "other", arguments: args)
            #expect(unaffected == nil)
        }
        let apk = await checks.preflight(
            tool: "inspect_android_method", arguments: .object(["path": .string("/dir.jar/Test.apk")])
        )
        #expect(apk == nil)
        let legacy = try await checks.healthIssue(tools: ["other"]) {
            Issue.record("No JEB tools published")
            return .null
        }
        #expect(legacy == nil)
    }
}
