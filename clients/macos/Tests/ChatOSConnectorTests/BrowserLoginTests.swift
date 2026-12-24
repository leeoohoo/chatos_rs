import ChatOSAgentRuntime
@testable import ChatOSConnector
import Foundation
import XCTest

final class BrowserLoginTests: XCTestCase {
    func testCredentialsStayWithCurrentDirectChatAndAreNotPersisted() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let stateURL = root.appendingPathComponent("state.json")
        var state = NativeConnectorPersistentState.empty
        state.user = .init(id: "alice", username: "alice", displayName: nil, role: "user")
        try NativeConnectorStateStore(stateURL: stateURL).save(state)
        func connect() throws -> NativeLocalConnectorService {
            try NativeLocalConnectorService(configuration: .init(
                gatewayBaseURL: URL(string: "http://127.0.0.1:1")!, stateURL: stateURL
            ), ticketProvider: DirectTaskTicketProvider())
        }
        let service = try connect()
        let chat = NativeAgentGroupChatService(databaseURL: root.appendingPathComponent("relay.db"))
        await service.setAgentGroupChatService(chat)
        let store = try await chat.store()
        let agent = try await store.createAgent(ownerUserID: "alice", draft: .init(
            name: "Tester", rolePrompt: "Inspect", modelConfigID: "model"
        ))
        let room = try await store.openHumanAgentDirect(ownerUserID: "alice", agentID: agent.id)
        let scope = try await store.taskToolScope(owner: "alice", room: room.id, agent: agent.id)
        XCTAssertEqual(scope.loginScope, .init(owner: "alice", room: room.id, agent: agent.id))
        for id in ["unknown", agent.id] {
            let saved = await service.setBrowserLogin(owner: "alice", room: room.id, agent: id, site: "https://example.com",
                                                     username: "fixture-user", password: "fixture-secret")
            XCTAssertEqual(saved, id == agent.id)
        }
        let site = await service.browserLoginSite(owner: "alice", room: room.id, agent: agent.id)
        XCTAssertEqual(site, "https://example.com")
        let different = await service.browserLoginSite(owner: "alice", room: "other", agent: agent.id)
        XCTAssertNil(different)
        let invalid = await service.browserLoginSite(owner: "bob", room: room.id, agent: agent.id)
        XCTAssertNil(invalid)
        let reopened = try await connect().browserLoginSite(owner: "alice", room: room.id, agent: agent.id)
        XCTAssertNil(reopened)
        XCTAssertFalse(try String(contentsOf: stateURL, encoding: .utf8).contains("fixture-secret"))
        await service.removeBrowserLogin(owner: "alice", room: room.id, agent: agent.id)
        let revoked = await service.browserLoginSite(owner: "alice", room: room.id, agent: agent.id)
        XCTAssertNil(revoked)
    }

    func testOnlyExactTrustedOrigins() {
        func site(_ value: String) -> String? {
            BrowserLoginGrant(site: value, username: "u", password: "p")?.origin
        }
        XCTAssertEqual(site("HTTPS://EXAMPLE.COM:443/"), "https://example.com")
        XCTAssertEqual(site("http://127.0.0.1:9876"), "http://127.0.0.1:9876")
        XCTAssertEqual(site("https://example.com:999"), "https://example.com:999")
        for value in ["http://example.com", "http://localhost.example.com", "https://u@example.com",
                      "file:///tmp", "https://example.com/a", "https://example.com/?a=1",
                      "https://example.com:65536", "https://example.com#fragment", "https://ex%2ecom"] {
            XCTAssertNil(site(value), value)
        }
        let scope = BrowserLoginScope(owner: "alice", room: "r", agent: "a")
        XCTAssertNotEqual(scope, .init(owner: "bob", room: "r", agent: "a"))
        XCTAssertNotEqual(scope, .init(owner: "alice", room: "other", agent: "a"))
        XCTAssertNotEqual(scope, .init(owner: "alice", room: "r", agent: "b"))
    }

    func testDoesNotAllowInterleavedInspectionOrNetworkRecording() throws {
        var session = BrowserLoginSession(eligible: true)
        try session.begin("browser_cdp_send", busy: false)
        XCTAssertFalse(session.eligible)
        try session.begin("browser_session_open", busy: false)
        XCTAssertThrowsError(try session.begin("browser_cdp_send", busy: true))
        session = BrowserLoginSession(eligible: true, submitting: true, protected: true)
        XCTAssertThrowsError(try session.begin("browser_snapshot", busy: false))
        session.submitting = false
        try session.begin("browser_snapshot", busy: false)
        XCTAssertThrowsError(try session.begin("browser_cdp_send", busy: false))
        XCTAssertThrowsError(try session.begin("browser_network_start", busy: false))
        XCTAssertThrowsError(try session.begin("browser_session_open", busy: true))
    }
}

extension NativeBrowserPluginUsageContractTests {
    func verifyBackgroundDiscovery(
        service: NativeLocalConnectorService, plugin: NativeInstalledAgentPlugin, root: URL
    ) async throws {
        for direct in [false, true] {
            let run = direct ? "direct" : "team"
            let scope = BrowserLoginScope(owner: "alice", room: "room", agent: "agent")
            let provider = try await service.makeTaskExecutionCapabilityToolProvider(
                ownerUserID: "alice", runID: run, conversationID: "c", projectContext: .device,
                executionRootURL: root, workspaceScopeID: "workspace", builtinCapabilities: [.projectRead],
                agentCatalog: [plugin], loginScope: direct ? scope : nil, pluginSelectionIDs: []
            )
            let search = try await provider.execute(.init(id: "search", name: "capability_search",
                                                         arguments: #"{"query":"终端 登录回调"}"#))
            let token = AgentTaskToolScope.option(for: plugin, run: run)
            let first = try JSONDecoder().decode(NativeJSONValue.self, from: Data(search.content.utf8))
            XCTAssertEqual(first.jsonObject?["matches"]?.jsonArray?.first?.jsonObject?["plugin_option"], .string(token))
            let describe = try await provider.execute(.init(id: "inspect", name: "capability_describe",
                arguments: #"{"plugin_option":"\#(token)","query":"browser_sign_in"}"#))
            XCTAssertEqual(describe.content.contains(#""name":"browser_sign_in""#), direct, String(describe.content.prefix(180)))
            await service.cancelAgentPluginTools(runID: run)
        }
    }

    func testBrowserLoginInIsolatedChrome() async throws {
        guard ProcessInfo.processInfo.environment["CHATOS_BROWSER_CDP_TEST_BLOCKED_URLS"] == "1" else {
            throw XCTSkip("Requires a local Chrome")
        }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let (launch, _) = try repositoryBrowserLaunch(at: root)
        let client = NativePluginStdioClient(launch: launch)
        let probe = AgentWorkerHTTPRequestProbe()
        let fixture = try AgentWorkerHTTPFixture(probe: probe, html: """
            <!doctype html><link rel="icon" href="data:,"><form action="/submit" method="post">
            <input name="account"><input name="secret" type="password"><button>Submit</button></form>
            """)
        defer { fixture.close() }
        let origin = fixture.baseURL.deletingLastPathComponent().absoluteString
        let grant = try XCTUnwrap(BrowserLoginGrant(site: origin, username: "fixture-user", password: "fixture-pw"))
        let other = try XCTUnwrap(BrowserLoginGrant(site: "https://example.invalid", username: "u", password: "p"))
        let store = NativePluginRuntimeStore()
        let id = UUID().uuidString
        func call(_ name: String, _ arguments: [String: NativeJSONValue]) async throws {
            let value = try await store.call(adapterSessionID: id, invocationID: UUID().uuidString,
                                             toolName: name, arguments: .object(arguments), timeout: .seconds(45))
            XCTAssertNotEqual(value.jsonObject?["isError"], .bool(true), name)
        }
        do {
            try await client.start()
            let catalog = try await client.initialize()
            await store.insert(identity: .init(runID: "r", pluginID: "test", releaseID: "rel", version: "1",
                artifactSHA256: "test", componentKey: NativeBrowserPluginIdentity.componentKey,
                adapterSessionID: id, pluginKey: NativeBrowserPluginIdentity.marketplaceKey),
                client: client, tools: catalog.tools, permissionSnapshot: BrowserLoginGrant.permissions,
                displayName: "Browser", visualSessionURL: root, artifactURL: root, projectRootURL: nil, workspaceID: nil)
            try await call("browser_session_open", ["mode": .string("managed"), "headless": .bool(true)])
            try await call("browser_navigate", ["url": .string(fixture.baseURL.absoluteString)])
            let wrong = await store.signIn(session: id, grant: other) { true }
            XCTAssertTrue(wrong.isError)
            let revoked = await store.signIn(session: id, grant: grant) { false }
            XCTAssertTrue(revoked.isError)
            let before = await probe.values
            XCTAssertEqual(before.count, 1)
            let reply = await store.signIn(session: id, grant: grant) { true }
            XCTAssertFalse(reply.isError, reply.content)
            XCTAssertFalse(reply.content.contains(grant.password))
            XCTAssertFalse(reply.content.contains(grant.username))
            let requests = await probe.waitForCount(2)
            XCTAssertTrue(requests.last?.hasPrefix("POST /submit ") == true)
            XCTAssertTrue(requests.last?.hasSuffix("account=fixture-user&secret=fixture-pw") == true)
            try await call("browser_session_close", [:])
        } catch {
            _ = try? await client.callTool(name: "browser_session_close", arguments: .object([:]), timeout: .seconds(5))
            await client.terminate()
            throw error
        }
        await client.terminate()
    }
}
