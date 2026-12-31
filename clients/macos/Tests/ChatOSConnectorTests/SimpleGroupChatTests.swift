@testable import ChatOSConnector
import ChatOSCore
import ChatOSAgentRuntime
import Foundation
import XCTest

final class SimpleGroupChatTests: XCTestCase {
    func testIndependentRoomsBroadcastMentionsScopeAndToolBoundary() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let service = NativeAgentGroupChatService(databaseURL: root.appendingPathComponent("chat.pgstore"))
        let store = try await service.store()
        let owner = "alice"
        var ids: [String] = []
        for name in ["A", "B"] {
            let agent = try await store.createAgent(ownerUserID: owner, draft: .init(name: name, rolePrompt: "Review", modelConfigID: "m"))
            ids.append(agent.id)
        }
        do {
            _ = try await store.createGroupChat(ownerUserID: owner, name: "Invalid", agentIDs: [ids[0], "foreign"])
            XCTFail("Partial creation")
        } catch AgentGroupChatError.notMember {}
        let room = try await store.createGroupChat(ownerUserID: owner, name: "Chat", agentIDs: ids)
        let second = try await store.createGroupChat(ownerUserID: owner, name: "Chat", agentIDs: ids)
        let rooms = try await store.listRooms(ownerUserID: owner)
        XCTAssertEqual(rooms.count, 2)
        XCTAssertNotEqual(room.projectID, second.projectID)
        XCTAssertTrue(room.isGroupChat)
        XCTAssertNil(room.projectManagerAgentID)
        let projects = [ProjectAgentMessageProject(id: "a", name: "Alpha"), .init(id: "b", name: "Beta")]
        let broadcast = try await store.postMessage(ownerUserID: owner, roomID: room.id, draft: .init(
            senderKind: .human, senderID: owner, content: "Compare", selectedProjects: projects))
        XCTAssertEqual(Set(broadcast.deliveries.map(\.targetAgentID)), Set(ids))
        let single = try await store.postMessage(ownerUserID: owner, roomID: room.id, draft: .init(
            senderKind: .human, senderID: owner, content: "One", mentionedAgentIDs: [ids[1]], selectedProjects: [projects[0]]))
        XCTAssertEqual(single.deliveries.map(\.targetAgentID), [ids[1]])
        let response = try await store.postMessage(ownerUserID: owner, roomID: room.id, draft: .init(
            senderKind: .agent, senderID: ids[1], content: "Answer", selectedProjects: [projects[0]]))
        XCTAssertEqual(response.deliveries.map(\.targetAgentID), [ids[0]])
        _ = try await store.postMessage(ownerUserID: owner, roomID: room.id, draft: .init(
            senderKind: .human, senderID: owner, content: "Clear", selectedProjects: []))
        let messages = try await store.listMessages(ownerUserID: owner, roomID: room.id)
        XCTAssertEqual(messages.first(where: { $0.content == "Compare" })?.selectedProjects, projects)
        XCTAssertEqual(messages.first(where: { $0.content == "Clear" })?.selectedProjects, [])
        let claim = try await store.claimNextDelivery(ownerUserID: owner, agentID: ids[0], nowUnixMs: 3000)
        let delivery = try XCTUnwrap(claim)
        let context = try LocalAgentChatRunContext(ownerUserID: owner, projectID: room.projectID, roomID: room.id,
            agentID: ids[0], deliveryID: delivery.id, triggerMessageID: delivery.messageID,
            rootMessageID: delivery.rootMessageID, runID: UUID().uuidString.lowercased(), hopCount: 0, selectedProjects: projects)
        let history = try await store.agentHistory(context: context, roomID: room.id, limit: 10)
        XCTAssertTrue(history.contains { $0.message.content == "Compare" })
        XCTAssertFalse(history.contains { $0.message.content == "Clear" })
        let allowed = try await store.canReadAgentHistory(context: context, roomID: second.id)
        XCTAssertFalse(allowed)
        let chat = try await LocalAgentRelayMCPServer(service: service).connect(context: context, progressiveCommunication: true)
        let definitions = try await chat.definitions()
        let tools = definitions.map(\.name)
        XCTAssertTrue(tools.contains("chat_list_members"))
        XCTAssertFalse(definitions.contains { $0.description.contains("todo_start_next") || $0.description.contains("任务调度") })
        let send = try XCTUnwrap(definitions.first { $0.name == "chat_send_message" })
        let schema = String(decoding: send.modelSchema ?? send.schema, as: UTF8.self)
        XCTAssertTrue(schema.contains("mention_agent_refs"))
        XCTAssertFalse(schema.contains("team_ref") || schema.contains("target_agent_ref"))
        let read = try XCTUnwrap(definitions.first { $0.name == "chat_read_messages" })
        let historySchema = String(decoding: read.modelSchema ?? read.schema, as: UTF8.self)
        XCTAssertFalse(historySchema.contains("accessible") || historySchema.contains("conversation_ref"))
        XCTAssertTrue(tools.contains("chat_read_inbox"))
        XCTAssertTrue(tools.contains("chat_send_message"))
        XCTAssertFalse(tools.contains { $0.hasPrefix("todo_") || $0.hasPrefix("team_asset_") || $0.hasPrefix("project_dashboard") })
        for hidden in ["todo_list", "agent_workspace_snapshot", "chat_mark_read", "agent_delete"] {
            let denied = try await chat.execute(.init(id: hidden, name: hidden, arguments: "{}"))
            XCTAssertTrue(denied.isError, hidden)
            XCTAssertTrue(denied.content.contains("permission_denied"), denied.content)
        }
        do {
            _ = try await store.setProjectManager(ownerUserID: owner, roomID: room.id, agentID: ids[0])
            XCTFail("A chat cannot acquire a manager")
        } catch AgentGroupChatError.notFound {}
        do {
            _ = try await store.createAgentTodo(ownerUserID: owner, agentID: ids[0], requestKey: "new",
                draft: .init(title: "Invisible work", teamRoomID: room.id), nowUnixMs: 123)
            XCTFail("A chat cannot receive a team Todo")
        } catch AgentGroupChatError.invalidField {}
    }

    func testBroadcastWakesEachMemberOnceAndOnlyMentionsCanResumeTheDiscussion() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let service = NativeAgentGroupChatService(databaseURL: root.appendingPathComponent("group.pgstore"))
        let store = try await service.store()
        var ids: [String] = []
        for name in ["A", "B", "C"] {
            let profile = try await store.createAgent(ownerUserID: "owner", draft: .init(
                name: name, rolePrompt: "Check", modelConfigID: "m"))
            ids.append(profile.id)
        }
        let room = try await store.createGroupChat(ownerUserID: "owner", name: "Chat", agentIDs: ids)
        let earlier = try await store.postMessage(ownerUserID: "owner", roomID: room.id, draft: .init(
            senderKind: .human, senderID: "owner", content: "Prior", mentionedAgentIDs: [ids[2]]))
        let first = try await store.postMessage(ownerUserID: "owner", roomID: room.id, draft: .init(
            senderKind: .agent, senderID: ids[0], content: "Check", mentionedAgentIDs: [ids[1]]))
        XCTAssertEqual(first.deliveries.map(\.targetAgentID), [ids[1]])
        func post(_ agent: String, mention: [String] = [], cause: String? = nil, hop: Int = 1) async throws -> [String] {
            try await store.postMessage(ownerUserID: "owner", roomID: room.id, draft: .init(
                senderKind: .agent, senderID: agent, content: "Report", mentionedAgentIDs: mention,
                causationID: cause, rootMessageID: first.message.id, hopCount: hop
            )).deliveries.map(\.targetAgentID)
        }
        let receipt = try await post(ids[1], cause: "agent-direct-graph-example-running")
        XCTAssertTrue(receipt.isEmpty)
        let broadcast = try await post(ids[1])
        XCTAssertEqual(broadcast, [ids[2]])
        let reply = try await post(ids[2])
        XCTAssertTrue(reply.isEmpty)
        let directed = try await post(ids[2], mention: [ids[0], ids[2]])
        XCTAssertEqual(directed, [ids[0]])
        let stopped = try await post(ids[2], mention: [ids[0]], hop: 5)
        XCTAssertTrue(stopped.isEmpty)

        // A quote changes the visible reply target, not the active discussion or its budget.
        let claim = try await store.claimNextDelivery(ownerUserID: "owner", agentID: ids[1], nowUnixMs: 3000)
        let delivery = try XCTUnwrap(claim)
        let context = try LocalAgentChatRunContext(ownerUserID: "owner", projectID: room.projectID, roomID: room.id,
            agentID: ids[1], deliveryID: delivery.id, triggerMessageID: delivery.messageID,
            rootMessageID: delivery.rootMessageID, runID: UUID().uuidString.lowercased(), hopCount: delivery.hopCount)
        let chat = try await LocalAgentRelayMCPServer(service: service).connect(context: context, progressiveCommunication: true)
        let quote = await chat.references.messageReference(roomID: room.id, messageID: earlier.message.id)
        for recipient in [ids[0], ids[0], ids[2]] {
            let ref = await chat.references.agentReference(agentID: recipient)
            let response = try await chat.sendMessage(.init(id: UUID().uuidString, name: "chat_send_message",
                arguments: #"{"content":"Quoted","reply_to_message_ref":"\#(quote)","mention_agent_refs":["\#(ref)"]}"#))
            XCTAssertFalse(response.isError, response.content)
        }
        let quotes = try await store.listMessages(ownerUserID: "owner", roomID: room.id).filter { $0.content == "Quoted" }
        XCTAssertEqual(quotes.count, 2)
        XCTAssertEqual(Set(quotes.flatMap(\.mentionedAgentIDs)), [ids[0], ids[2]])
        XCTAssertTrue(quotes.allSatisfy { $0.replyToMessageID == earlier.message.id && $0.rootMessageID == first.message.id })
    }

    func testGroupWithoutTaskServiceReadsOnlyTheChosenFile() async throws {
        guard ProcessInfo.processInfo.environment["CHATOS_CODE_READ_WORKER_PATH"] != nil else {
            throw XCTSkip("Requires the Code Read Worker")
        }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let owner = "alice"
        let stateURL = root.appendingPathComponent("connector.json")
        var state = NativeConnectorPersistentState.empty
        state.user = .init(id: owner, username: owner, displayName: nil, role: "user")
        state.deviceID = "device"
        state.workspaces = [.init(id: "ws", alias: "Root", absoluteRoot: root.path, fingerprint: "test")]
        try NativeConnectorStateStore(stateURL: stateURL).save(state)
        let connector = try NativeLocalConnectorService(
            configuration: .init(gatewayBaseURL: URL(string: "http://127.0.0.1:1")!, stateURL: stateURL),
            ticketProvider: PostgresAgentGroupChatStoreTests.NoNetworkTicketProvider()
        )
        let projects = NativeLocalProjectsService(connector: connector, databaseURL: root.appendingPathComponent("projects.db"))
        var selected: [ProjectAgentMessageProject] = []
        for name in ["Alpha", "Beta", "Outside"] {
            let folder = root.appendingPathComponent(name)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try "content-of-\(name)".write(to: folder.appendingPathComponent("test.txt"), atomically: true, encoding: .utf8)
            if name != "Outside" {
                let project = try await projects.create(ownerUserID: owner, draft: .init(name: name, workspaceID: "ws", relativeRoot: name))
                selected.append(.init(id: project.id, name: name))
            }
        }
        let service = NativeAgentGroupChatService(databaseURL: root.appendingPathComponent("chat.db"))
        let store = try await service.store()
        let profile = try await store.createAgent(ownerUserID: owner, draft: .init(
            name: "Tester", rolePrompt: "Review", modelConfigID: "m", permissionIDs: [LocalAgentPermission.computerFileReadWrite]))
        let room = try await store.createGroupChat(ownerUserID: owner, name: "Chat", agentIDs: [profile.id])
        let members = try await store.listMembers(ownerUserID: owner, roomID: room.id)
        let assemble = LocalAgentGroupChatScheduler.additionalProviders(
            agentGroupChatService: service, localProjectsService: projects, localConnectorService: connector,
            notepadService: .init(host: nil), directProjectTasks: nil)
        let post = try await store.postMessage(ownerUserID: owner, roomID: room.id, draft: .init(
            senderKind: .human, senderID: owner, content: "Compare", selectedProjects: selected))
        let claimed = try await store.claimNextDelivery(ownerUserID: owner, agentID: profile.id, nowUnixMs: 100)
        let context = try LocalAgentChatRunContext(ownerUserID: owner, projectID: room.projectID, roomID: room.id,
            agentID: profile.id, deliveryID: XCTUnwrap(claimed?.id), triggerMessageID: post.message.id,
            rootMessageID: post.message.id, runID: UUID().uuidString.lowercased(), hopCount: 0, selectedProjects: selected)
        let run = try XCTUnwrap(UUID(uuidString: context.runID))
        var checkpoint = AgentRunCheckpoint(scope: LocalAgentGroupChatRun.runtimeScope(for: context), messages: [])
        checkpoint.id = run
        try await store.saveRun(.init(id: run, context: context, modelConfigID: "model", policy: .init(),
                                      checkpoint: checkpoint, createdAtUnixMs: 100, updatedAtUnixMs: 100))
        var providers = try await assemble(profile, XCTUnwrap(members.first), context, ProductToolSkillSession())
        let registry = try await AgentToolProviderRegistry(providers: providers)
        XCTAssertEqual(Set(registry.definitions.map(\.name)), ["list_dir", "search_text", "read_file_range"])
        let read = try await registry.execute(.init(id: "read", name: "read_file_range",
            arguments: #"{"project_slot":2,"path":"test.txt","start_line":1,"end_line":1}"#))
        XCTAssertTrue(read.content.contains("content-of-Beta"), read.content)
        XCTAssertFalse(read.content.contains("content-of-Alpha"))
        let outside = try await registry.execute(.init(id: "outside", name: "read_file_range",
            arguments: #"{"project_slot":2,"path":"../Outside/test.txt","start_line":1,"end_line":1}"#))
        XCTAssertFalse(outside.content.contains("content-of-Outside"))
        XCTAssertTrue(outside.content.contains("error"))
        let invalid = try await registry.execute(.init(id: "wrong", name: "list_dir", arguments: #"{"project_slot":3}"#))
        XCTAssertTrue(invalid.isError)
        let relay = try await LocalAgentRelayMCPServer(service: service).connect(context: context, progressiveCommunication: true)
        let chat = relay.bindingProjectDocuments(in: &providers)
        let tools = try await AgentToolProviderRegistry(providers: [chat] + providers)
        try "<h1>Beta</h1>".write(to: root.appendingPathComponent("Beta/demo.html"), atomically: true, encoding: .utf8)
        let prepared = try await tools.execute(.init(id: "media", name: "chat_media_create",
            arguments: #"{"project_slot":2,"path":"demo.html","format":"html"}"#))
        XCTAssertFalse(prepared.isError, prepared.content)
        let escaped = try await tools.execute(.init(id: "escape", name: "chat_media_create",
            arguments: #"{"project_slot":1,"path":"../Beta/demo.html","format":"html"}"#))
        XCTAssertTrue(escaped.isError)
    }

    func testGroupSchedulerRepliesToEachSelectionAndClearsContext() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let suite = "group-chat-tests-\(UUID())"
        defer {
            try? FileManager.default.removeItem(at: root)
            UserDefaults.standard.removePersistentDomain(forName: suite)
        }
        let service = NativeAgentGroupChatService(databaseURL: root.appendingPathComponent("chat.pgstore"))
        let store = try await service.store()
        let owner = "alice"
        let agent = try await store.createAgent(ownerUserID: owner, draft: .init(name: "A", rolePrompt: "Review", modelConfigID: "m"))
        let room = try await store.createGroupChat(ownerUserID: owner, name: "Chat", agentIDs: [agent.id])
        let projects = [ProjectAgentMessageProject(id: "a", name: "Alpha"), .init(id: "b", name: "Beta")]
        var threads: [String] = []
        for (index, selection) in [projects, [], Array(projects.reversed())].enumerated() {
            let post = try await store.postMessage(ownerUserID: owner, roomID: room.id, draft: .init(
                senderKind: .human, senderID: owner, content: "Question \(index)", selectedProjects: selection))
            let scheduler = LocalAgentGroupChatScheduler(
                service: service, services: GroupServices(), settings: .init(suiteName: suite),
                progressiveCommunication: index != 2, contextLanguageProvider: { _ in .english })
            let results = try await scheduler.drainCommunication(ownerUserID: owner, roomID: room.id)
            let result = try XCTUnwrap(results.first)
            XCTAssertEqual(results.count, 1)
            XCTAssertEqual(result.outcome, .completed, result.detail ?? "")
            let run = try await store.run(ownerUserID: owner, deliveryID: result.deliveryID)
            let checkpoint = try XCTUnwrap(run?.checkpoint)
            threads.append(try XCTUnwrap(checkpoint.memory?.scope.threadID))
            let inbox = try XCTUnwrap(checkpoint.receipts["read"]?.content)
            XCTAssertTrue(inbox.contains("Question \(index)"))
            if selection.isEmpty { XCTAssertFalse(inbox.contains("Question 0")) }
            let transcript = try await store.listMessages(ownerUserID: owner, roomID: room.id)
            let reply = try XCTUnwrap(transcript.first { $0.replyToMessageID == post.message.id })
            XCTAssertEqual(reply.selectedProjects, selection)
            XCTAssertEqual(reply.content, "Reply")
        }
        XCTAssertNotEqual(threads[0], threads[1])
        XCTAssertEqual(threads[0], threads[2])
        XCTAssertFalse(threads.contains("client-agent:agent:" + agent.id))
    }

    func testStopPreservesCommittedReplyAndRejectsNewSendsFromTheSameDelivery() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try PostgresAgentGroupChatStore(databaseURL: root.appendingPathComponent("chat.pgstore"))
        let agent = try await store.createAgent(ownerUserID: "alice", draft: .init(name: "A", rolePrompt: "Test", modelConfigID: "m"))
        let room = try await store.createGroupChat(ownerUserID: "alice", name: "Room", agentIDs: [agent.id])
        _ = try await store.postMessage(ownerUserID: "alice", roomID: room.id,
                                        draft: .init(senderKind: .human, senderID: "alice", content: "Start"))
        let claim = try await store.claimNextDelivery(ownerUserID: "alice", agentID: agent.id, nowUnixMs: 1)
        let id = try XCTUnwrap(claim?.id)
        let runID = UUID().uuidString.lowercased()
        func reply(_ key: String) async throws -> AgentGroupChatPostResult {
            try await store.postMessage(ownerUserID: "alice", roomID: room.id, draft: .init(
                senderKind: .agent, senderID: agent.id, content: "Sent", sourceRunID: runID, causationID: id,
                sendIdentity: .init(key: String(repeating: key, count: 64), signature: String(repeating: "a", count: 64))))
        }
        let committed = try await reply("a")
        _ = try await store.stopOutstandingDeliveries(ownerUserID: "alice", roomID: room.id, reason: "Stop", nowUnixMs: 2)
        let replay = try await reply("a")
        XCTAssertEqual(committed.message.id, replay.message.id)
        do {
            _ = try await reply("b")
            XCTFail("A different send is not a replay")
        } catch AgentGroupChatError.conflict {}
        let transcript = try await store.listMessages(ownerUserID: "alice", roomID: room.id)
        XCTAssertEqual(transcript.count, 2)
    }

    func testRoomStopCancelsBothVisibleAndBackgroundClaimsAndAllowsNextReply() async throws {
        for inBackground in [false, true] {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            let suite = "group-stop-\(UUID())"
            defer {
                try? FileManager.default.removeItem(at: root)
                UserDefaults.standard.removePersistentDomain(forName: suite)
            }
            let service = NativeAgentGroupChatService(databaseURL: root.appendingPathComponent("chat.pgstore"))
            let store = try await service.store()
            let agent = try await store.createAgent(ownerUserID: "alice", draft: .init(name: "A", rolePrompt: "Test", modelConfigID: "m"))
            let room = try await store.createGroupChat(ownerUserID: "alice", name: "Chat", agentIDs: [agent.id])
            func post(_ text: String) async throws -> AgentGroupChatPostResult {
                try await store.postMessage(ownerUserID: "alice", roomID: room.id, draft: .init(
                    senderKind: .human, senderID: "alice", content: text, selectedProjects: []))
            }
            let first = try await post("First")
            let deliveryID = try XCTUnwrap(first.deliveries.first?.id)
            let gate = WaitingGroupModel()
            let worker = LocalAgentGroupChatScheduler(service: service, services: GroupServices(waiting: gate),
                                                     settings: .init(suiteName: suite))
            let page = LocalAgentGroupChatScheduler(service: service, services: GroupServices(),
                                                   settings: .init(suiteName: suite))
            let draining = Task {
                if inBackground { return try await worker.drainCommunications(ownerUserID: "alice") }
                return try await worker.drainCommunication(ownerUserID: "alice", roomID: room.id)
            }
            for _ in 0..<300 {
                if await gate.started { break }
                try await Task.sleep(for: .milliseconds(10))
            }
            let started = await gate.started
            XCTAssertTrue(started)
            let activity = try await page.roomActivity(ownerUserID: "alice", roomID: room.id)
            XCTAssertEqual(activity.executing, 1)
            let reply = try XCTUnwrap(activity.replies.first)
            XCTAssertEqual(reply.id, deliveryID)
            if inBackground {
                try await page.interruptReply(ownerUserID: "alice", roomID: room.id, reply: reply)
            } else {
                let stopped = try await page.stopRoom(ownerUserID: "alice", roomID: room.id)
                XCTAssertEqual(stopped, 1)
            }
            _ = try await draining.value
            let cancelled = await gate.cancelled
            XCTAssertTrue(cancelled)
            let saved = try await store.run(ownerUserID: "alice", deliveryID: deliveryID)
            XCTAssertEqual(saved?.events.last?.kind, inBackground ? "reply_interrupted" : "stopped_all")
            do {
                _ = try await store.postMessage(ownerUserID: "alice", roomID: room.id, draft: .init(
                    senderKind: .agent, senderID: agent.id, content: "Late reply", sourceRunID: try XCTUnwrap(saved?.context.runID),
                    causationID: deliveryID, selectedProjects: []))
                XCTFail("A stopped delivery must not publish a reply")
            } catch AgentGroupChatError.conflict {}
            let before = try await store.listMessages(ownerUserID: "alice", roomID: room.id)
            XCTAssertEqual(before.map(\.content), ["First"])
            _ = try await post("Second")
            _ = try await page.drainCommunication(ownerUserID: "alice", roomID: room.id)
            let after = try await store.listMessages(ownerUserID: "alice", roomID: room.id)
            XCTAssertEqual(after.filter { $0.senderKind == .agent }.map(\.content), ["Reply"])
        }
    }

    func testInterruptOnlyCurrentClaimPreservesOtherMembersAndQueuedMessage() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try PostgresAgentGroupChatStore(databaseURL: root.appendingPathComponent("chat.pgstore"))
        var ids: [String] = []
        for name in ["A", "B"] {
            let agent = try await store.createAgent(ownerUserID: "alice", draft: .init(name: name, rolePrompt: "Test", modelConfigID: "m"))
            ids.append(agent.id)
        }
        let room = try await store.createGroupChat(ownerUserID: "alice", name: "Chat", agentIDs: ids)
        let first = try await store.postMessage(ownerUserID: "alice", roomID: room.id,
            draft: .init(senderKind: .human, senderID: "alice", content: "Start", selectedProjects: []))
        for agent in ids {
            _ = try await store.claimNextDelivery(ownerUserID: "alice", agentID: agent, nowUnixMs: 101)
        }
        let queued = try await store.postMessage(ownerUserID: "alice", roomID: room.id,
            draft: .init(senderKind: .human, senderID: "alice", content: "Next", mentionedAgentIDs: [ids[0]], selectedProjects: []))
        let activity = try await store.roomActivity(ownerUserID: "alice", roomID: room.id, active: Set(first.deliveries.map(\.id)))
        XCTAssertEqual(activity.replies.count, 2)
        let target = try XCTUnwrap(activity.replies.first { $0.agentID == ids[0] })
        try await store.interruptReply(ownerUserID: "alice", roomID: room.id, reply: target, nowUnixMs: 102)
        let otherID = try XCTUnwrap(activity.replies.first { $0.agentID == ids[1] }?.id)
        let other = try await store.delivery(ownerUserID: "alice", deliveryID: otherID)
        XCTAssertEqual(other?.status, .running)
        let next = try await store.claimNextDelivery(ownerUserID: "alice", agentID: ids[0], nowUnixMs: 103)
        XCTAssertEqual(next?.messageID, queued.message.id)
        do {
            try await store.interruptReply(ownerUserID: "alice", roomID: room.id, reply: target, nowUnixMs: 104)
            XCTFail("Stale action must not interrupt the next reply")
        } catch AgentGroupChatError.conflict {}
        let remaining = try await store.delivery(ownerUserID: "alice", deliveryID: XCTUnwrap(next?.id))
        XCTAssertEqual(remaining?.status, .running)
    }

    func testStoppingLegacyTeamReleasesTodoSlotForNextTask() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try PostgresAgentGroupChatStore(databaseURL: root.appendingPathComponent("chat.pgstore"))
        for running in [false, true] {
            let agent = try await store.createAgent(ownerUserID: "alice", draft: .init(name: "A", rolePrompt: "Test", modelConfigID: "m"))
            let room = try await store.createRoom(ownerUserID: "alice", projectID: "legacy-\(running)", draft: .init(name: "Team"))
            _ = try await store.addMember(ownerUserID: "alice", roomID: room.id, agentID: agent.id, draft: .init(role: "Executor"))
            for index in 0..<2 {
                _ = try await store.createAgentTodo(ownerUserID: "alice", agentID: agent.id,
                    requestKey: "stop-\(running)-\(index)", draft: .init(title: "Work \(index)", teamRoomID: room.id), nowUnixMs: 100)
            }
            let first = try await store.startNextReadyAgentTodo(ownerUserID: "alice", agentID: agent.id, nowUnixMs: 101)
            let id = try XCTUnwrap(first?.todoID)
            if running {
                _ = try await store.claimNextDelivery(ownerUserID: "alice", agentID: agent.id, nowUnixMs: 102)
            }
            _ = try await store.stopOutstandingDeliveries(ownerUserID: "alice", roomID: room.id, reason: "Stop", nowUnixMs: 103)
            let cancelled = try await store.agentTodo(ownerUserID: "alice", agentID: agent.id, todoID: id)
            XCTAssertEqual(cancelled?.status, .cancelled)
            let second = try await store.startNextReadyAgentTodo(ownerUserID: "alice", agentID: agent.id, nowUnixMs: 104)
            XCTAssertNotNil(second)
            XCTAssertNotEqual(second?.todoID, id)
        }
    }

    func testLegacyTeamsBecomeIndependentChatsWithoutReplayingOldWork() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("chat.pgstore")
        let store = try PostgresAgentGroupChatStore(databaseURL: url)
        let room = try await store.createDeliveryTeam(ownerUserID: "a", projectID: "old", draft: .init(name: "Keep"), modelConfigID: "m")
        let agent = try XCTUnwrap(room.projectManagerAgentID)
        let post = try await store.postMessage(ownerUserID: "a", roomID: room.id,
            draft: .init(senderKind: .human, senderID: "a", content: "Original"))
        let todo = try await store.createAgentTodo(ownerUserID: "a", agentID: agent, requestKey: "legacy",
            draft: .init(title: "Old task", teamRoomID: room.id), nowUnixMs: 10)
        let db = try AgentGroupChatDatabase.open(at: url)
        try db.run("DROP TABLE local_legacy_group_bindings")
        try db.run("UPDATE desktop_components SET version=5 WHERE component='agent_group_chat'")
        let reopened = try PostgresAgentGroupChatStore(databaseURL: url)
        let updated = try await reopened.room(ownerUserID: "a", roomID: room.id)
        XCTAssertEqual(updated?.isGroupChat, true)
        XCTAssertNil(updated?.projectManagerAgentID)
        let messages = try await reopened.listMessages(ownerUserID: "a", roomID: room.id)
        XCTAssertTrue(messages.contains { $0.id == post.message.id })
        let old = try await reopened.delivery(ownerUserID: "a", deliveryID: XCTUnwrap(post.deliveries.first?.id))
        XCTAssertEqual(old?.status, .cancelled)
        let retained = try await reopened.agentTodo(ownerUserID: "a", agentID: agent, todoID: todo.id)
        XCTAssertEqual(retained?.status, .blocked)
        let scheduled = try await reopened.enqueuePendingAgentTodos(ownerUserID: "a", nowUnixMs: 100)
        XCTAssertTrue(scheduled.isEmpty)
        let resent = try await reopened.postMessage(ownerUserID: "a", roomID: room.id,
            draft: .init(senderKind: .human, senderID: "a", content: "Again", selectedProjects: []))
        XCTAssertEqual(resent.deliveries.count, 4)
    }
}

private actor WaitingGroupModel: MemoryCapableTestModel {
    private(set) var started = false
    private(set) var cancelled = false
    func complete(messages: [AgentMessage], tools: [AgentToolDefinition], timeout: TimeInterval) async throws -> AgentMessage {
        started = true
        do { try await Task.sleep(for: .seconds(5)) }
        catch { cancelled = Task.isCancelled; throw error }
        throw AgentGroupChatError.conflict
    }
}

private struct GroupServices: AgentServiceProviding {
    var waiting: WaitingGroupModel? = nil
    func makeAgentModel(configID: String, policy: AgentRunPolicy) async throws -> any AgentModelClient {
        if let waiting { return waiting }
        return GroupModel()
    }

    func makeAgentMemory(scope: AgentMemoryScope) async throws -> any AgentMemoryServicing {
        SchedulerTestMemory()
    }
}

private actor GroupModel: MemoryCapableTestModel {
    var step = 0
    func complete(messages: [AgentMessage], tools: [AgentToolDefinition], timeout: TimeInterval) async throws -> AgentMessage {
        let names = tools.map(\.name)
        XCTAssertFalse(names.contains { $0.hasPrefix("todo_") || $0.hasPrefix("team_asset_") })
        let inbox = names.contains("chat_read_inbox") ? "chat_read_inbox" : "chat_read_all_unread"
        let calls = [
            AgentToolCall(id: "read", name: inbox, arguments: "{}"),
            AgentToolCall(id: "send", name: "chat_send_message", arguments: #"{"content":"Reply"}"#),
            AgentToolCall(id: "finish", name: "agent_cycle_complete", arguments: "{}")
        ]
        guard step < calls.count else { throw AgentGroupChatError.conflict }
        if step == 0 { XCTAssertTrue(messages.contains { $0.role == .system && $0.content.contains(inbox) }) }
        XCTAssertTrue(names.contains(calls[step].name))
        defer { step += 1 }
        return .init(role: .assistant, toolCalls: [calls[step]])
    }
}
