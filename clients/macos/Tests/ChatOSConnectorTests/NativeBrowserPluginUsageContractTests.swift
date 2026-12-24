import ChatOSAgentRuntime
@testable import ChatOSConnector
import ChatOSCore
import Foundation
import XCTest

enum NativeBrowserPluginUsageFixture {
    static func installedRecord(at installation: URL) throws -> NativeInstalledPluginRecord {
        let statePath = try XCTUnwrap(ProcessInfo.processInfo.environment["CHATOS_PLUGIN_TEST_STATE_PATH"],
                                     "Activated installed-plugin tests require the original installation record")
        let state = try NativeConnectorStateStore(stateURL: URL(fileURLWithPath: statePath)).load()
        return try XCTUnwrap(state.installedPluginRecords?.values.first {
            URL(fileURLWithPath: $0.installationPath).standardizedFileURL == installation.standardizedFileURL
        }, "No matching installation integrity record; do not fabricate trust for an installed package")
    }
    static let openArguments = NativeJSONValue.object([
        "session_name": .string("ChatOS isolated browser usage test"),
    ])
    static let navigationArguments = NativeJSONValue.object([
        "timeout_ms": .number(30_000),
        "url": .string("https://example.com"),
    ])
}

final class NativeBrowserPluginUsageContractTests: XCTestCase {
    private func cdpArguments(
        _ request: NativeJSONValue,
        pluginKey: String? = NativeBrowserPluginIdentity.marketplaceKey,
        componentKey: String = NativeBrowserPluginIdentity.componentKey
    ) -> NativeJSONValue {
        NativeLocalConnectorService.browserCDPArguments(request, pluginKey: pluginKey, componentKey: componentKey)
    }

    func testBlockedURLsPreservesAllowExceptionsOrderAndLegacyGlobs() throws {
        let input = #"""
        {"method":"Network.setBlockedURLs","target":"page","params":{"urls":["*"],"urlPatterns":[
            {"urlPattern":"https://example.test:*/*","block":false},
            {"urlPattern":"https://other.test/private/*","block":true},
            {"urlPattern":"*","block":true,"extra":42}
        ]}}
        """#
        let expected = input.replacingOccurrences(of: #""urlPattern":"*""#, with: #""urlPattern":"*://*:*/*""#)
        let request = try JSONDecoder().decode(NativeJSONValue.self, from: Data(input.utf8))
        let resolved = cdpArguments(request)
        XCTAssertEqual(resolved, try JSONDecoder().decode(NativeJSONValue.self, from: Data(expected.utf8)))
        XCTAssertEqual(cdpArguments(resolved), resolved)
        XCTAssertEqual(cdpArguments(request, pluginKey: "other"), request)
        XCTAssertEqual(cdpArguments(request, componentKey: "other"), request)
    }

    func testBlockedURLsLeavesAllowWildcardsMalformedRulesAndOtherMethodsUntouched() throws {
        for input in [
            #"{"method":"Network.setBlockedURLs","params":{"urlPatterns":[{"urlPattern":"*","block":false},{"urlPattern":"*"},{"urlPattern":"*","block":"true"},null]}}"#,
            #"{"method":"Network.setBlockedURLs","params":{"urlPatterns":[]}}"#,
            #"{"method":"Network.setBlockedURLs","params":{"urls":["*"]}}"#,
            #"{"method":"Fetch.enable","params":{"patterns":[{"urlPattern":"*"}]}}"#,
            #"{"method":"Other.method","params":{"urlPatterns":[{"urlPattern":"*","block":true}]}}"#,
        ] {
            let request = try JSONDecoder().decode(NativeJSONValue.self, from: Data(input.utf8))
            XCTAssertEqual(cdpArguments(request), request)
        }
    }

    func repositoryBrowserLaunch(at root: URL) throws -> (NativePreparedPluginLaunch, URL) {
        guard let executable = ProcessInfo.processInfo.environment["CHATOS_BROWSER_CDP_CATALOG_EXECUTABLE"],
              let package = ProcessInfo.processInfo.environment["CHATOS_BROWSER_CDP_CATALOG_PACKAGE_ROOT"] else {
            if ProcessInfo.processInfo.environment["CHATOS_REQUIRE_NATIVE_HOST_TESTS"] == "1" {
                throw NativePluginRuntimeError.invalidRequest("Required Browser catalog executable/package is missing from native CI")
            }
            throw XCTSkip("Use native-platform verification to build and check the repository Browser catalog")
        }
        let installation = root.appendingPathComponent("package")
        let bin = installation.appendingPathComponent("bin")
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        try FileManager.default.copyItem(atPath: executable, toPath: bin.appendingPathComponent("chatos-browser-cdp").path)
        var manifest = try JSONDecoder().decode(NativePluginManifest.self, from: Data(contentsOf:
            URL(fileURLWithPath: package).appendingPathComponent("chatos.plugin.json")))
        manifest.mcpServers[NativeBrowserPluginIdentity.componentKey]?.env["CHATOS_BROWSER_EXTENSION_ID"] = ""
        // This is a fresh CI fixture, not a replacement integrity record for an installed release.
        let launch = try NativePluginManifestLoader.prepare(
            record: try nativePluginTestRecord(installationURL: installation, version: manifest.version), manifest: manifest,
            componentKey: NativeBrowserPluginIdentity.componentKey, serverKey: nil,
            adapterSessionID: UUID().uuidString, ownerUserID: "fixture-user", deviceID: "fixture-device",
            workspaceRoot: nil, permissionSnapshot: Set(manifest.permissions.map(\.permission)),
            runtimeRootURL: root.appendingPathComponent("runtime")
        )
        return (launch, URL(fileURLWithPath: package))
    }

    func testRepositoryBrowserCatalogWithoutBrowserActions() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let (launch, package) = try repositoryBrowserLaunch(at: root)
        try await verifyUsageSchemas(launch, requireIsolation: true)
        try await verifyDirectChatDiscovery(
            package: package, installation: launch.installationURL, version: launch.manifest.version
        )
    }

    func testBlockedURLsInIsolatedChrome() async throws {
        guard ProcessInfo.processInfo.environment["CHATOS_BROWSER_CDP_TEST_BLOCKED_URLS"] == "1" else {
            throw XCTSkip("Requires a local Chrome with Network.setBlockedURLs urlPatterns support")
        }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let (launch, _) = try repositoryBrowserLaunch(at: root)
        let client = NativePluginStdioClient(launch: launch)
        let allowed = AgentWorkerHTTPRequestProbe(), denied = AgentWorkerHTTPRequestProbe()
        let first = try AgentWorkerHTTPFixture(probe: allowed)
        defer { first.close() }
        let second = try AgentWorkerHTTPFixture(probe: denied)
        defer { second.close() }
        func send(_ method: String, _ params: [String: NativeJSONValue] = [:]) async throws -> NativeJSONValue {
            let request = cdpArguments(.object(["method": .string(method), "params": .object(params)]))
            let reply = try await client.callTool(name: "browser_cdp_send", arguments: request, timeout: .seconds(10))
            XCTAssertFalse(reply.jsonObject?["isError"] == .bool(true), reply.canonicalJSONString)
            return try XCTUnwrap(reply.jsonObject?["structuredContent"])
        }
        func fetch(_ url: URL) async throws -> Bool {
            let result = try await send("Runtime.evaluate", [
                "expression": .string("fetch('\(url.absoluteString)',{mode:'no-cors',cache:'no-store'}).then(()=>true,()=>false)"),
                "awaitPromise": .bool(true), "returnByValue": .bool(true),
            ])
            return try XCTUnwrap(result.jsonObject?["result"]?.jsonObject?["value"]?.jsonBool, result.canonicalJSONString)
        }
        do {
            try await client.start()
            _ = try await client.initialize()
            let opened = try await client.callTool(
                name: "browser_session_open", arguments: .object(["mode": .string("managed"), "headless": .bool(true)]),
                timeout: .seconds(45)
            )
            let mode = try XCTUnwrap(opened.jsonObject?["structuredContent"]?.jsonObject?["mode"], opened.canonicalJSONString)
            guard mode == .string("managed") else {
                throw NativePluginRuntimeError.invalidRequest("Expected an isolated Chrome session")
            }
            _ = try await send("Network.enable")
            // This CDP command filters page requests, not top-level navigations.
            _ = try await send("Network.setBlockedURLs", ["urlPatterns": .array([
                .object(["urlPattern": .string(first.baseURL.absoluteString + "*"), "block": .bool(false)]),
                .object(["urlPattern": .string("*"), "block": .bool(true)]),
            ])])
            let ok = try await fetch(first.baseURL)
            XCTAssertTrue(ok)
            let received = await allowed.request()
            XCTAssertNotNil(received)
            let blocked = try await fetch(second.baseURL)
            XCTAssertFalse(blocked)
            let leaked = await denied.request()
            XCTAssertNil(leaked)
            _ = try await send("Network.setBlockedURLs", ["urlPatterns": .array([])])
            let cleared = try await fetch(second.baseURL)
            XCTAssertTrue(cleared)
            let unblocked = await denied.request()
            XCTAssertNotNil(unblocked)
            _ = try await client.callTool(name: "browser_session_close", arguments: .object([:]), timeout: .seconds(10))
        } catch {
            _ = try? await client.callTool(name: "browser_session_close", arguments: .object([:]), timeout: .seconds(5))
            await client.terminate()
            throw error
        }
        await client.terminate()
    }

    private func verifyDirectChatDiscovery(package: URL, installation: URL, version: String) async throws {
        // Private fixture only. Disable Chrome bridge registration and never open a browser.
        let file = "chatos.plugin.json"
        let source = try Data(contentsOf: package.appendingPathComponent(file))
        var manifest = try JSONDecoder().decode([String: NativeJSONValue].self, from: source)
        let component = NativeBrowserPluginIdentity.componentKey
        var servers = try XCTUnwrap(manifest["mcpServers"]?.jsonObject)
        var server = try XCTUnwrap(servers[component]?.jsonObject)
        server["env"] = .object(["CHATOS_BROWSER_EXTENSION_ID": .string("")])
        servers[component] = .object(server)
        manifest["mcpServers"] = .object(servers)
        try JSONEncoder().encode(manifest).write(to: installation.appendingPathComponent(file))
        try FileManager.default.copyItem(at: package.appendingPathComponent("skills"),
                                         to: installation.appendingPathComponent("skills"))
        var record = try nativePluginTestRecord(installationURL: installation, version: version)
        record.pluginKey = NativeBrowserPluginIdentity.marketplaceKey
        let stateURL = installation.deletingLastPathComponent().appendingPathComponent("state.json")
        var state = NativeConnectorPersistentState.empty
        state.user = .init(id: "alice", username: "alice", displayName: nil, role: "user")
        state.deviceID = "device"
        state.installedPluginIDs = [record.pluginID]
        state.installedPluginRecords = [record.pluginID: record]
        try JSONEncoder().encode(state).write(to: stateURL)
        let service = try NativeLocalConnectorService(
            configuration: .init(gatewayBaseURL: URL(string: "http://127.0.0.1:1")!, stateURL: stateURL),
            ticketProvider: AgentPluginTestTicketProvider()
        )
        let installed = try await service.installedAgentPlugins(ownerUserID: "alice")
        let plugin = try XCTUnwrap(installed.first)
        try await verifyBackgroundDiscovery(service: service, plugin: plugin, root: installation.deletingLastPathComponent())
        let broker = try XCTUnwrap(NativeAgentCapabilityToolProvider.directChat(
            service: service, context: .init(
                ownerUserID: "alice", projectID: "direct:room", roomID: "room", agentID: "agent",
                deliveryID: "d", triggerMessageID: "m", rootMessageID: "m", runID: "r", hopCount: 0,
                selectedProjects: []
            ), profile: .init(id: "agent", ownerUserID: "alice",
                              draft: .init(name: "Agent", rolePrompt: "Read", modelConfigID: "model"),
                              createdAtUnixMs: 1, updatedAtUnixMs: 1),
            member: .init(ownerUserID: "alice", roomID: "room", agentID: "agent",
                          draft: .init(role: "agent"), joinedAtUnixMs: 1),
            catalog: [.init(pluginID: plugin.pluginID, componentKey: plugin.componentKey,
                            displayName: plugin.displayName, description: plugin.description,
                            pluginKey: plugin.pluginKey, releaseID: plugin.releaseID, version: plugin.version,
                            artifactSHA256: plugin.artifactSHA256)]
        ))
        func call(_ name: String, _ arguments: String) async throws -> [String: NativeJSONValue] {
            let outcome = try await broker.execute(.init(id: UUID().uuidString, name: name, arguments: arguments))
            XCTAssertFalse(outcome.isError, outcome.content)
            return try JSONDecoder().decode([String: NativeJSONValue].self, from: Data(outcome.content.utf8))
        }
        let found = try await call("capability_search", #"{"query":"联网搜索"}"#)
        let token = try XCTUnwrap(found["matches"]?.jsonArray?.first?.jsonObject?["plugin_option"]?.jsonString)
        let byGoal = try await call("capability_search", #"{"query":"核对登录回调与表单"}"#)
        XCTAssertEqual(byGoal["matches"]?.jsonArray?.first?.jsonObject?["plugin_option"], .string(token))
        let sign = try await call("capability_describe", #"{"plugin_option":"\#(token)","query":"browser_sign_in"}"#)
        let signTool = try XCTUnwrap(sign["tools"]?.jsonArray?.first?.jsonObject)
        XCTAssertEqual(signTool["name"], .string("browser_sign_in"))
        let option = try XCTUnwrap(signTool["tool_option"]?.jsonString)
        let spec = try await call("capability_describe", #"{"plugin_option":"\#(token)","tool_option":"\#(option)"}"#)
        let signDetail = try XCTUnwrap(spec["tools"]?.jsonArray?.first?.jsonObject)
        XCTAssertEqual(signDetail["input_schema"]?.jsonObject?["properties"], .object([:]))
        XCTAssertEqual(signDetail["input_schema"]?.jsonObject?["additionalProperties"], .bool(false))
        XCTAssertFalse(try XCTUnwrap(signDetail["required_skill_refs"]?.jsonArray).isEmpty)
        let index = try await call("capability_describe", #"{"plugin_option":"\#(token)","query":"browser_session_open"}"#)
        let open = try XCTUnwrap(index["tools"]?.jsonArray?.first?.jsonObject)
        XCTAssertEqual(open["name"], .string("browser_session_open"))
        XCTAssertNil(open["input_schema"])
        let tool = try XCTUnwrap(open["tool_option"]?.jsonString)
        let detail = try await call("capability_describe", #"{"plugin_option":"\#(token)","tool_option":"\#(tool)"}"#)
        let definition = try XCTUnwrap(detail["tools"]?.jsonArray?.first?.jsonObject)
        XCTAssertNotNil(definition["input_schema"])
        let refs = try XCTUnwrap(definition["required_skill_refs"]?.jsonArray)
        XCTAssertFalse(refs.isEmpty)
        let blocked = try await broker.execute(.init(
            id: "gate", name: "capability_invoke",
            arguments: #"{"plugin_option":"\#(token)","tool_option":"\#(tool)","arguments":{}}"#
        ))
        XCTAssertTrue(blocked.isError)
        XCTAssertTrue(blocked.content.contains("capability_skill_activate"), blocked.content)
        _ = try await call("capability_skill_activate", NativeJSONValue.object(["skill_refs": .array(refs)]).canonicalJSONString)
    }

    func testUsageRequestsAgainstActualInstalledCatalogWithoutBrowserActions() async throws {
        guard let path = ProcessInfo.processInfo.environment["CHATOS_BROWSER_CDP_CATALOG_ROOT"] else {
            throw XCTSkip("Set CHATOS_BROWSER_CDP_CATALOG_ROOT to verify an actual Browser catalog")
        }
        let installation = URL(fileURLWithPath: path, isDirectory: true)
        var manifest = try JSONDecoder().decode(
            NativePluginManifest.self,
            from: Data(contentsOf: installation.appendingPathComponent("chatos.plugin.json"))
        )
        // tools/list does not open a browser; also prevent test process bridge setup
        // from registering a native host in the user's existing Chrome.
        manifest.mcpServers[NativeBrowserPluginIdentity.componentKey]?.env["CHATOS_BROWSER_EXTENSION_ID"] = ""
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let launch = try NativePluginManifestLoader.prepare(
            record: try NativeBrowserPluginUsageFixture.installedRecord(at: installation),
            manifest: manifest, componentKey: NativeBrowserPluginIdentity.componentKey,
            serverKey: nil, adapterSessionID: UUID().uuidString, ownerUserID: "fixture-user",
            deviceID: "fixture-device", workspaceRoot: nil,
            permissionSnapshot: Set(manifest.permissions.map(\.permission)), runtimeRootURL: root
        )
        try await verifyUsageSchemas(launch)
    }

    private func verifyUsageSchemas(_ launch: NativePreparedPluginLaunch, requireIsolation: Bool = false) async throws {
        let client = NativePluginStdioClient(launch: launch)
        do {
            try await client.start()
            let initialized = try await client.initialize()
            func schema(_ name: String) throws -> Data {
                let tool = try XCTUnwrap(initialized.tools.first { $0.jsonObject?["name"]?.jsonString == name })
                return try JSONEncoder().encode(XCTUnwrap(tool.jsonObject?["inputSchema"]))
            }
            let openSchema = try schema("browser_session_open")
            if requireIsolation {
                let tool = try XCTUnwrap(initialized.tools.first { $0.jsonObject?["name"]?.jsonString == "browser_session_open" })
                let policy = NativeLocalConnectorService.toolPolicy(
                    tool, componentKey: NativeBrowserPluginIdentity.componentKey, toolName: "browser_session_open"
                )
                for isolated in [true, false] {
                    let request = NativeJSONValue.object(["isolated": .bool(isolated)])
                    try AgentExternalToolSchemaValidator.validate(arguments: request.canonicalJSONString, schema: openSchema)
                    let resolved = NativeLocalConnectorService.browserSessionArguments(
                        arguments: request, contextBody: [:], browserExtensionPaired: true
                    )
                    XCTAssertEqual(policy.requiredPermissions(for: resolved),
                                   [isolated ? "browser.managed.launch" : "browser.chrome.attach"])
                }
                XCTAssertThrowsError(try AgentExternalToolSchemaValidator.validate(
                    arguments: #"{"isolated":"true"}"#, schema: openSchema
                ))
            }
            try AgentExternalToolSchemaValidator.validate(
                arguments: NativeBrowserPluginUsageFixture.openArguments.canonicalJSONString, schema: openSchema
            )
            for field in ["mode", "headless", "persistent_profile"] {
                XCTAssertThrowsError(try AgentExternalToolSchemaValidator.validate(
                    arguments: "{\"\(field)\":true}", schema: openSchema
                ), "Obsolete \(field) must not be sent by native smoke tests")
            }
            let navigationSchema = try schema("browser_navigate")
            try AgentExternalToolSchemaValidator.validate(
                arguments: NativeBrowserPluginUsageFixture.navigationArguments.canonicalJSONString, schema: navigationSchema
            )
            for invalid in ["{}", "{\"url\":12}", "{\"url\":\"https://example.test\",\"timeout_ms\":0}"] {
                XCTAssertThrowsError(try AgentExternalToolSchemaValidator.validate(arguments: invalid, schema: navigationSchema))
            }
            await client.terminate()
        } catch {
            await client.terminate()
            throw error
        }
    }
}
