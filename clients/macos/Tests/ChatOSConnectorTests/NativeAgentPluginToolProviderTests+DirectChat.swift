import ChatOSAgentRuntime
@testable import ChatOSConnector
import ChatOSCore
import Foundation
import XCTest

extension NativeAgentPluginToolProviderTests {
    func checkDirectChatPlugins(
        service: NativeLocalConnectorService, root: URL, plugin: NativeInstalledAgentPlugin
    ) async throws {
        let chat = NativeAgentGroupChatService(databaseURL: root.appendingPathComponent("direct.sqlite3"))
        let store = try await chat.store()
        let profile = try await store.createAgent(ownerUserID: "alice", draft: .init(
            name: "Agent", rolePrompt: "Read", modelConfigID: "model"
        ))
        let room = try await store.openHumanAgentDirect(ownerUserID: "alice", agentID: profile.id)
        let post = try await store.postMessage(ownerUserID: "alice", roomID: room.id, draft: .init(
            senderKind: .human, senderID: "alice", content: "Check the web", selectedProjects: []
        ))
        let delivery = try XCTUnwrap(post.deliveries.first)
        let context = try LocalAgentChatRunContext(
            ownerUserID: "alice", projectID: room.projectID, roomID: room.id, agentID: profile.id,
            deliveryID: delivery.id, triggerMessageID: post.message.id, rootMessageID: post.message.id,
            runID: "private-run", hopCount: 0, selectedProjects: []
        )
        let option = LocalAgentTodoPluginOption(
            pluginID: plugin.pluginID, componentKey: plugin.componentKey,
            displayName: plugin.displayName, description: plugin.description,
            pluginKey: plugin.pluginKey, releaseID: plugin.releaseID,
            version: plugin.version, artifactSHA256: plugin.artifactSHA256
        )
        let others = (1...100).map { number in
            LocalAgentTodoPluginOption(
                pluginID: "plugin-\(number + 1)", componentKey: number == 1 ? "browser-cdp-mcp" : "tool",
                displayName: "Example \(number)", description: String(repeating: "text", count: 250),
                pluginKey: "example-\(number)", releaseID: "1", version: "1", artifactSHA256: "digest"
            )
        }
        func broker(_ catalog: [LocalAgentTodoPluginOption], allowed: [String] = []) -> NativeAgentCapabilityToolProvider? {
            .directChat(service: service, context: context, profile: profile, member: .init(
                ownerUserID: "alice", roomID: room.id, agentID: profile.id,
                draft: .init(role: "assistant", pluginAllowlist: allowed), joinedAtUnixMs: 1
            ), catalog: catalog)
        }
        XCTAssertNil(broker([option], allowed: ["unrelated"]))
        let small = try XCTUnwrap(broker([option]))
        let large = try XCTUnwrap(broker([option] + others))
        let relay = try await LocalAgentRelayMCPServer(service: chat).connect(
            context: context, progressiveCommunication: true
        )
        func session(_ provider: NativeAgentCapabilityToolProvider) async throws -> LocalAgentCommunicationToolDisclosure {
            let registry = try await AgentToolProviderRegistry(providers: [relay, provider])
            return try await LocalAgentCommunicationToolDisclosure(
                registry: registry, chat: relay, saved: .init(names: LocalAgentCommunicationToolDisclosure.coreNames)
            )
        }
        let first = try await session(small)
        let second = try await session(large)
        let initial = try await first.restore()
        let expandedCatalog = try await second.restore()
        XCTAssertEqual(initial, expandedCatalog)
        XCTAssertEqual(Set(initial.names), Set(LocalAgentCommunicationToolDisclosure.coreNames + ["capability_search"]))
        let smallDirectory = await first.directory()
        let largeDirectory = await second.directory()
        XCTAssertEqual(smallDirectory, largeDirectory)
        XCTAssertFalse(largeDirectory.contains("test-agent-plugin"))
        let smallTools = try await small.definitions()
        let largeTools = try await large.definitions()
        XCTAssertEqual(smallTools, largeTools)

        func call(_ name: String, _ args: String) async throws -> AgentToolOutcome {
            try await second.execute(.init(id: UUID().uuidString, name: name, arguments: args))
        }
        func matches(_ result: AgentToolOutcome) throws -> [NativeJSONValue] {
            let body = try JSONDecoder().decode(NativeJSONValue.self, from: Data(result.content.utf8))
            return try XCTUnwrap(body.jsonObject?["matches"]?.jsonArray)
        }
        let miss = try await call("capability_search", #"{"query":"missing"}"#)
        XCTAssertEqual(miss.toolVisibility, initial)
        let web = try await call("capability_search", #"{"query":"联网搜索"}"#)
        XCTAssertEqual(try matches(web).first?.jsonObject?["name"], .string("Example 1"))
        let broad = try await call("capability_search", #"{"query":"example"}"#)
        XCTAssertEqual(try matches(broad).count, 4)
        XCTAssertLessThan(broad.content.count, 1_200)
        let more = try await call("capability_search", #"{"query":"example","offset":4}"#)
        XCTAssertEqual(try matches(more).first?.jsonObject?["name"], .string("Example 5"))
        let found = try await call("capability_search", #"{"query":"test-agent-plugin"}"#)
        XCTAssertEqual(Set(found.toolVisibility?.names ?? []), Set(initial.names + ["capability_describe"]))
        XCTAssertFalse(found.content.contains("local_echo"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("LocalAgent/ConversationWorkspaces").path))
        let token = try XCTUnwrap(try matches(found).first?.jsonObject?["plugin_option"]?.jsonString)
        let indexArgs = #"{"plugin_option":"\#(token)"}"#
        let stale = try await first.execute(.init(id: "stale", name: "capability_describe", arguments: indexArgs))
        XCTAssertTrue(stale.isError)
        let index = try await call("capability_describe", indexArgs)
        XCTAssertFalse(index.isError, index.content)
        XCTAssertTrue(index.content.contains("local_echo"))
        XCTAssertFalse(index.content.contains("input_schema"))
        XCTAssertFalse(index.toolVisibility?.names.contains("capability_invoke") == true)
        let detail = try await call("capability_describe", #"{"plugin_option":"\#(token)","tool_option":"tool_1"}"#)
        XCTAssertTrue(detail.content.contains("input_schema"), detail.content)
        XCTAssertTrue(detail.toolVisibility?.names.contains("capability_invoke") == true)
        let invoke = #"{"plugin_option":"\#(token)","tool_option":"tool_1","arguments":{"value":"hello"}}"#
        let blocked = try await call("capability_invoke", invoke)
        XCTAssertTrue(blocked.isError)
        let activation = try await call("capability_skill_activate", #"{"skill_ref":"plugin-skill:\#(token):test-agent-plugin"}"#)
        XCTAssertFalse(activation.isError, activation.content)
        let result = try await call("capability_invoke", invoke)
        XCTAssertTrue(result.content.contains("local-plugin-ok"), result.content)
    }
}
