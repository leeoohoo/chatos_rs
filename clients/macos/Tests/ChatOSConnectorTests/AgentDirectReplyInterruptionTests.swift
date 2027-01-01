import ChatOSAgentRuntime
@testable import ChatOSConnector
import ChatOSCore
import Foundation
import XCTest

private struct ReplyServices: AgentServiceProviding {
    let model: ReplyModel
    let memories = SchedulerTestMemoryRegistry()
    func makeAgentModel(configID: String, policy: AgentRunPolicy) async throws -> any AgentModelClient { model }
    func makeAgentMemory(scope: AgentMemoryScope) async throws -> any AgentMemoryServicing {
        await memories.memory(for: scope)
    }
}

private actor ReplyModel: MemoryCapableTestModel {
    var requests: [([AgentMessage], [AgentToolDefinition])] = []
    var waiting = false
    func complete(messages: [AgentMessage], tools: [AgentToolDefinition], timeout: TimeInterval) throws -> AgentMessage {
        throw AgentRuntimeError.invalidResponse
    }

    func stream(messages: [AgentMessage], tools: [AgentToolDefinition], timeout: TimeInterval,
                onEvent: @escaping @Sendable (AgentModelStreamEvent) async -> Void) async throws -> AgentMessage {
        requests.append((messages, tools))
        let number = requests.count
        let inbox = LocalAgentChatToolProvider.inboxToolName
        let finish = LocalAgentChatToolProvider.completeManagerCycleToolName
        let send = LocalAgentChatToolProvider.sendMessageToolName
        func call(_ name: String, _ arguments: String = "{}") -> AgentMessage {
            .init(role: .assistant, toolCalls: [.init(id: "call-\(number)", name: name, arguments: arguments)])
        }
        switch number {
        case 1, 3, 6: return call(inbox)
        case 2:
            await onEvent(.toolCallDelta(index: 0, id: "never-call", name: send, argumentsDelta: #"{"content":"未发"#))
            await onEvent(.toolCallDelta(index: 0, id: nil, name: nil, argumentsDelta: "送草稿"))
            waiting = true
            try await Task.sleep(for: .seconds(15))
            return call(send, #"{"content":"过期发送"}"#)
        case 4: return call(send, #"{"content":"新的答复"}"#)
        case 5, 7: return call(finish)
        default: throw AgentRuntimeError.invalidResponse
        }
    }
}

private extension PostgresAgentGroupChatStore {
    func rolledBackPost(room: String) throws {
        try transaction {
            _ = try postMessage(ownerUserID: "alice", roomID: room, draft: .init(
                senderKind: .human, senderID: "alice", content: "rollback", selectedProjects: []
            ))
            throw AgentGroupChatError.conflict
        }
    }
}

final class AgentDirectReplyInterruptionTests: XCTestCase {
    func testCompactedHandoffCanOnlyRemainInTheLiveProjection() throws {
        let items = #"""
        [{"type":"chatos_compacted_input","items":[{"content":"previous_turn_facts"}]},
         {"type":"compaction","encrypted_content":"ephemeral"},
         {"type":"function_call","name":"read","call_id":"done","arguments":"{}","chatos_native":{"id":true}}]
        """#
        var response = AgentMessage(role: .assistant)
        response.responseOutputJSON = Data(items.utf8)
        let safe = try XCTUnwrap(response.withoutTemporaryCompaction()?.responseOutputJSON)
        let output = String(decoding: safe, as: UTF8.self)
        XCTAssertFalse(output.contains("ephemeral"))
        XCTAssertFalse(output.contains("previous_turn_facts"))
        XCTAssertTrue(output.contains("chatos_native"))
        XCTAssertTrue(output.contains("done"))
        XCTAssertEqual(response.responseOutputJSON, Data(items.utf8))
    }

    func testPartialArgumentsAreUntrustedBoundedAndAttemptSpecific() throws {
        let control = AgentReplyControl()
        let first = try control.beginAttempt()
        control.receive(.textDelta("previous"), attempt: first)
        let second = try control.beginAttempt()
        control.receive(.textDelta("late"), attempt: first)
        control.receive(.toolCallDelta(index: 2, id: nil, name: "chat_document_create",
            argumentsDelta: #"{"title":"Secret","markdown":"甲\n\u4e59\uD83D"#), attempt: second)
        control.receive(.toolCallDelta(index: 0, id: nil, name: "unknown", argumentsDelta: #"{"content":"Secret"#), attempt: second)
        control.receive(.toolCallDelta(index: 1, id: nil, name: "chat_send_message",
                                       argumentsDelta: #"{"content":"用户材料","token":"Secret"}"#), attempt: second)
        control.interrupt()
        control.receive(.textDelta("late"), attempt: second)
        XCTAssertEqual(control.draft.text, "用户材料\n甲\n乙")
        XCTAssertEqual(control.draft.generatedCalls, 3)
        XCTAssertThrowsError(try control.beginAttempt())
    }

    func testSchedulerSupersedesStreamAndKeepsPrefixInProcess() async throws {
        try await exercise(runtime: AgentRuntime())
    }

    func testSchedulerSupersedesStreamAndKeepsPrefixThroughWorker() async throws {
        guard let path = ProcessInfo.processInfo.environment["CHATOS_TEST_AGENT_WORKER_PATH"] else {
            throw XCTSkip("Set CHATOS_TEST_AGENT_WORKER_PATH to run Agent worker integration.")
        }
        try await exercise(runtime: AgentWorkerProcessClient(executableURL: URL(fileURLWithPath: path), shutdownGraceSeconds: 4))
    }

    private func exercise(runtime: any AgentRuntimeExecuting) async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("replace-\(UUID())")
        let suite = "reply-\(UUID())"
        defer {
            try? FileManager.default.removeItem(at: folder)
            UserDefaults.standard.removePersistentDomain(forName: suite)
        }
        let service = NativeAgentGroupChatService(databaseURL: folder.appendingPathComponent("chat.db"))
        let store = try await service.store()
        let agent = try await store.createAgent(ownerUserID: "alice", draft: .init(
            name: "Agent", rolePrompt: "处理消息", modelConfigID: "test-model"
        ))
        let room = try await store.openHumanAgentDirect(ownerUserID: "alice", agentID: agent.id)
        func post(_ text: String) async throws -> String {
            let result = try await store.postMessage(ownerUserID: "alice", roomID: room.id,
                draft: .init(senderKind: .human, senderID: "alice", content: text, selectedProjects: []))
            return try XCTUnwrap(result.deliveries.first?.id)
        }
        let model = ReplyModel()
        let scheduler = LocalAgentGroupChatScheduler(service: service, services: ReplyServices(model: model),
            settings: .init(suiteName: suite), runtime: runtime, progressiveCommunication: true)
        let first = try await post("原始提问")
        let drain = Task { try await scheduler.drainCommunication(ownerUserID: "alice", roomID: room.id) }
        for _ in 0..<500 {
            if await model.waiting { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let waiting = await model.waiting
        guard waiting else {
            drain.cancel()
            let state = try await store.run(ownerUserID: "alice", deliveryID: first)
            return XCTFail("Did not enter stream: \(state?.checkpoint.stopReason ?? "-")")
        }
        let stale = try await store.run(ownerUserID: "alice", deliveryID: first)
        do { try await store.rolledBackPost(room: room.id); XCTFail() } catch AgentGroupChatError.conflict {}
        let afterRollback = try await store.delivery(ownerUserID: "alice", deliveryID: first)
        XCTAssertEqual(afterRollback?.status, .running)
        let start = Date()
        let second = try await post("现在只说进展")
        let attempts = try await drain.value
        XCTAssertLessThan(Date().timeIntervalSince(start), 5)
        XCTAssertEqual(attempts.count, 2)
        let old = try await store.run(ownerUserID: "alice", deliveryID: first)
        let new = try await store.run(ownerUserID: "alice", deliveryID: second)
        XCTAssertEqual(old?.checkpoint.status, .superseded)
        XCTAssertEqual(old?.checkpoint.receipts.count, 1)
        XCTAssertEqual(new?.checkpoint.status, .completed, new?.checkpoint.stopReason ?? "")
        XCTAssertNotEqual(old?.id, new?.id)
        let requests = await model.requests
        guard requests.count == 5 else { return XCTFail("Unexpected requests \(requests.count)") }
        let inbox = LocalAgentChatToolProvider.inboxToolName
        XCTAssertFalse(requests[1].1.contains { $0.name == inbox })
        XCTAssertEqual(requests[2].1.filter { $0.name == inbox }.count, 1)
        XCTAssertEqual(requests[1].1, requests[2].1.filter { $0.name != inbox })
        XCTAssertEqual(requests[1].1, requests[3].1)
        XCTAssertTrue(requests[2].0.starts(with: requests[1].0), "The entire prior model input must be a prefix")
        let suffix = requests[2].0.dropFirst(requests[1].0.count)
        let facts = suffix.filter { $0.role == .system && $0.content.hasPrefix(AgentMessage.previousTurnMarker) }
        XCTAssertEqual(facts.count, 1)
        XCTAssertTrue(facts.first?.content.contains(#""chat_read_inbox":1"#) == true)
        XCTAssertFalse(facts.first?.content.contains("未发送草稿") == true)
        XCTAssertTrue(suffix.contains { $0.role == .assistant && $0.content.contains("未发送草稿") })
        XCTAssertTrue(suffix.last?.content.contains("现在只说进展") == true)
        XCTAssertTrue(requests[3].0.starts(with: requests[2].0))
        let persisted = String(decoding: try JSONEncoder().encode([old, new]), as: UTF8.self)
        for text in ["未发送草稿", "previous_turn_facts", "过期发送", "never-call", "rollback"] {
            XCTAssertFalse(persisted.contains(text), text)
        }
        do { try await store.saveRun(XCTUnwrap(stale)); XCTFail() } catch AgentGroupChatError.conflict {}
        do {
            _ = try await store.postMessage(ownerUserID: "alice", roomID: room.id, draft: .init(
                senderKind: .agent, senderID: agent.id, content: "stale", sourceRunID: old?.context.runID,
                causationID: first, selectedProjects: []
            ))
            XCTFail("A retired reply must not send")
        } catch AgentGroupChatError.conflict {}
        _ = try await post("独立消息")
        _ = try await scheduler.drainCommunication(ownerUserID: "alice", roomID: room.id)
        let next = await model.requests
        XCTAssertFalse(next.last?.0.contains { $0.content.contains("previous_turn_facts") || $0.content.contains("未发送草稿") } == true)
    }
}

extension AgentDirectReplyInterruptionTests {
    func testPendingBatchAndCrossProjectIsolationWithLateWriteReceipt() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("switch-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try PostgresAgentGroupChatStore(databaseURL: root.appendingPathComponent("chat.db"))
        let agent = try await store.createAgent(ownerUserID: "alice", draft: .init(
            name: "A", rolePrompt: "处理消息", modelConfigID: "test-model"
        ))
        let room = try await store.openHumanAgentDirect(ownerUserID: "alice", agentID: agent.id)
        let a = ProjectAgentMessageProject(id: "a", name: "Alpha")
        let b = ProjectAgentMessageProject(id: "b", name: "Beta")
        func post(_ message: String, _ scope: [ProjectAgentMessageProject]) async throws -> ProjectAgentDelivery {
            let result = try await store.postMessage(ownerUserID: "alice", roomID: room.id, draft: .init(
                senderKind: .human, senderID: "alice", content: message, selectedProjects: scope))
            return try XCTUnwrap(result.deliveries.first)
        }
        func context(_ delivery: ProjectAgentDelivery, _ projects: [ProjectAgentMessageProject]) throws -> LocalAgentChatRunContext {
            try LocalAgentChatRunContext(ownerUserID: "alice", projectID: room.projectID, roomID: room.id,
                agentID: agent.id, deliveryID: delivery.id, triggerMessageID: delivery.messageID,
                rootMessageID: delivery.rootMessageID, runID: UUID().uuidString.lowercased(), hopCount: 0,
                selectedProjects: projects)
        }
        let original = try await post("one", [a, b])
        let claimed = try await store.claimNextDelivery(ownerUserID: "alice", agentID: agent.id, nowUnixMs: 100)
        let delivery = try XCTUnwrap(claimed)
        let active = try await store.registerDirectReply(delivery)
        let control = try XCTUnwrap(active)
        let source = try context(original, [a, b])
        let call = AgentToolCall(id: "started", name: "write", arguments: "{}")
        let queued = AgentToolCall(id: "queued", name: "next", arguments: "{}")
        var cp = AgentRunCheckpoint(scope: LocalAgentGroupChatRun.runtimeScope(for: source),
                                    messages: [.init(role: .assistant, toolCalls: [call, queued])])
        cp.id = try XCTUnwrap(UUID(uuidString: source.runID))
        cp.status = .running
        cp.inFlightCallID = call.id
        cp.pendingCalls = [call, queued]
        let run = try LocalAgentGroupChatRun(id: cp.id, context: source, modelConfigID: "test-model", policy: .init(),
                                             checkpoint: cp, createdAtUnixMs: 100, updatedAtUnixMs: 100)
        try await store.saveRun(run)
        let gate = AgentWorkerProcessGate()
        let action = Task {
            try await store.performReplyTool(call, context: source, control: control, timeout: 10) {
                await gate.block()
                return .init("real receipt")
            }
        }
        await gate.waitUntilBlocked()
        let second = try await post("two", [b, a])
        let third = try await post("three", [a, b])
        XCTAssertTrue(control.isInterrupted)
        do { _ = try await action.value; XCTFail() } catch is CancellationError {}
        await store.unregisterDirectReply(delivery, control: control)
        let before = try await store.run(ownerUserID: "alice", deliveryID: delivery.id)
        XCTAssertEqual(before?.checkpoint.inFlightCallID, call.id)
        let inputs = try await store.replyInputs(context(third, [a, b]))
        XCTAssertEqual(inputs.map(\.content), ["one", "two"])
        let retired = try await store.delivery(ownerUserID: "alice", deliveryID: second.id)
        XCTAssertEqual(retired?.status, .superseded)
        let registerLate = try await store.registerDirectReply(second)
        XCTAssertTrue(registerLate?.isInterrupted == true)
        do {
            try await store.saveDirectTaskRequest(.init(graphID: "retired-graph", source: source, project: a,
                computerFileReadWrite: false, signature: "retired", command: .object([:])))
            XCTFail("Stale task registered")
        } catch AgentGroupChatError.conflict {}
        do {
            _ = try await store.completeManagerCycleDelivery(ownerUserID: "alice", deliveryID: delivery.id,
                agentID: agent.id, readThroughMessageIDsByRoom: [room.id: original.messageID], nowUnixMs: 110)
            XCTFail("Stale completion")
        } catch AgentGroupChatError.conflict {}
        let next = try await store.claimNextDelivery(ownerUserID: "alice", agentID: agent.id, nowUnixMs: 200)
        XCTAssertEqual(next?.id, third.id)
        let replacement = try await store.registerDirectReply(XCTUnwrap(next))
        let receiver = try context(third, [a, b])
        var fresh = AgentRunCheckpoint(scope: LocalAgentGroupChatRun.runtimeScope(for: receiver),
                                       messages: [.init(role: .user, content: "three")])
        fresh.id = try XCTUnwrap(UUID(uuidString: receiver.runID))
        let newRun = try LocalAgentGroupChatRun(id: fresh.id, context: receiver, modelConfigID: "test-model", policy: .init(),
                                                checkpoint: fresh, createdAtUnixMs: 200, updatedAtUnixMs: 200)
        let catalog = [AgentToolDefinition(name: "write", description: "write", schema: Data("{}".utf8), effect: .write)]
        let model = try XCTUnwrap(ReplyModel().memoryCapabilitySnapshot)
        let prepared = AgentPreparedContext(checkpoint: fresh, messages: fresh.messages)
        var handoff = try await store.replyHandoff(run: newRun, catalog: catalog)
        handoff.users = fresh.messages
        let projected = try handoff.project(prepared, tools: catalog, model: model)
        let block = try XCTUnwrap(projected.first { $0.content.hasPrefix(AgentMessage.previousTurnMarker) })
        XCTAssertTrue(block.content.contains(#""unconfirmed":{"write":1}"#))
        await store.rememberReplyProjection(prepared, context: receiver, model: model, catalog: catalog,
                                            handoff: handoff, projected: projected)
        let replay = try await store.performReplyTool(
            .init(id: "other-id", name: "write", arguments: "{ }"),
            context: receiver, control: XCTUnwrap(replacement), timeout: 2
        ) {
            XCTFail("Repeated a write with an unconfirmed result")
            return .init("unexpected duplicate")
        }
        XCTAssertTrue(replay.isError)
        await gate.release()
        var after = before
        for _ in 0..<100 {
            after = try await store.run(ownerUserID: "alice", deliveryID: delivery.id)
            if after?.checkpoint.inFlightCallID == nil { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(after?.checkpoint.receipts[call.id]?.content, "real receipt")
        XCTAssertEqual(after?.checkpoint.pendingCalls, [queued])
        XCTAssertEqual(after?.checkpoint.status, .superseded)
        let otherProject = try await post("isolated", [b])
        XCTAssertTrue(replacement?.isInterrupted == true)
        let clean = try await store.replyInputs(context(otherProject, [b]))
        XCTAssertTrue(clean.isEmpty)
        let reopened = try PostgresAgentGroupChatStore(databaseURL: root.appendingPathComponent("chat.db"))
        let recovery = try await reopened.listUnfinishedRuns(ownerUserID: "alice", projectID: room.projectID, limit: 50)
        XCTAssertTrue(recovery.isEmpty)
        let recovered = try await reopened.run(ownerUserID: "alice", deliveryID: original.id)
        XCTAssertEqual(recovered?.checkpoint.receipts[call.id]?.content, "real receipt")
    }
}

extension AgentDirectReplyInterruptionTests {
    func testProviderRequestsKeepStaticInstructionsAndToolPrefix() async throws {
        let hasHost = ProcessInfo.processInfo.environment["CHATOS_LOCAL_AGENT_HOST_PATH"] != nil
        let providers: [String?] = hasHost ?
            [nil, "openai_responses", "chat_compatible", "anthropic_messages", "gemini_generate_content"] : [nil]
        let capability = try AgentModelCapabilitySnapshot(revision: "test-rev", contextWindowTokens: 200000,
            outputReserveTokens: 10000, protocolOverheadEstimatorID: "responses-json-v1", tokenizerID: nil)
        let tools = [AgentToolDefinition(name: "inspect", description: "Read only",
            schema: Data(#"{"type":"object","properties":{},"additionalProperties":false}"#.utf8))]
        let prefix: [AgentMessage] = [.init(role: .system, content: "STABLE"),
                                      .init(role: .user, content: "original")]
        let tail: [AgentMessage] = [.init(role: .system, content: AgentMessage.previousTurnMarker + "{}"),
                                    .init(role: .system, content: AgentMessage.voiceFactsMarker + "{}"),
                                    .init(role: .assistant, content: "incomplete"),
                                    .init(role: .user, content: "latest-message")]
        for provider in providers {
            func capture(_ input: [AgentMessage]) async throws -> NSDictionary {
                let probe = AgentWorkerHTTPRequestProbe()
                let gate = AgentWorkerHTTPResponseGate()
                let server = try AgentWorkerHTTPFixture(probe: probe, responseGate: gate)
                defer { Task { await gate.release() }; server.close() }
                let model = try AgentResponsesModelClient(baseURL: server.baseURL, model: "test-model", apiKey: "fixture",
                    maximumOutputTokens: 1000, promptCacheKey: "stable-key", capabilitySnapshot: capability, provider: provider)
                let request = Task {
                    try await model.stream(messages: input, tools: tools, timeout: 6, onEvent: { _ in })
                }
                let requests = await probe.waitForCount(1)
                request.cancel()
                _ = await request.result
                let raw = try XCTUnwrap(requests.first, provider ?? "Swift")
                let data = Data(try XCTUnwrap(raw.components(separatedBy: "\r\n\r\n").last).utf8)
                return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? NSDictionary)
            }
            let old = try await capture(prefix)
            let current = try await capture(prefix + tail)
            for key in ["system", "systemInstruction", "tools", "prompt_cache_key"] {
                XCTAssertEqual(old[key] as? NSObject, current[key] as? NSObject, "\(provider ?? "Swift"): \(key)")
            }
            let key = try XCTUnwrap(["input", "contents", "messages"].first { old[$0] != nil })
            let before = try XCTUnwrap(old[key] as? [NSDictionary])
            let after = try XCTUnwrap(current[key] as? [NSDictionary])
            XCTAssertTrue(after.last?.description.contains("latest-message") == true)
            XCTAssertTrue(after.contains { $0.description.contains("previous_turn_facts") })
            XCTAssertTrue(after.contains { $0.description.contains("voice_facts") })
            if provider == "anthropic_messages" || provider == "gemini_generate_content" {
                // Native transports group adjacent user blocks under one role.
                let content = key == "contents" ? "parts" : "content"
                let oldParts = try XCTUnwrap(before.first?[content] as? [NSDictionary])
                let parts = try XCTUnwrap(after.first?[content] as? [NSDictionary])
                XCTAssertTrue(parts.starts(with: oldParts))
            } else {
                XCTAssertTrue(after.starts(with: before))
            }
        }
    }
}

extension AgentDirectReplyInterruptionTests {
    func testOnlyUnsentLocalDraftsCanBeReboundToTheReceivingRoom() async throws {
        func vault() throws -> LocalAgentRunReferenceVault {
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("draft-\(UUID())")
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            let context = try LocalAgentChatRunContext(ownerUserID: "alice", projectID: "project", roomID: "room",
                agentID: "agent", deliveryID: UUID().uuidString, triggerMessageID: "msg", rootMessageID: "msg",
                runID: UUID().uuidString, hopCount: 0, selectedProjects: [])
            return LocalAgentRunReferenceVault(documentDraftDirectoryURL: url, runContext: context)
        }
        let original = try vault()
        let fresh = try vault()
        let data = Data("unsent".utf8)
        let draft = try await original.createDocument(name: "local.md", title: "title", data: data)
        _ = try await original.createDocument(name: "project.md", title: "project", data: data, sourceRoomID: "room")
        let sent = try await original.createDocument(name: "sent.md", title: "sent", data: data)
        _ = await original.reserveDocuments(references: [sent.reference], targetRoomID: "room", callID: "sent")
        await original.consumeDocuments(references: [sent.reference], callID: "sent")
        let reserved = try await original.createDocument(name: "reserved.md", title: "reserved", data: data)
        _ = await original.reserveDocuments(references: [reserved.reference], targetRoomID: "room", callID: "reserved")
        var handoff = LocalAgentReplyHandoff()
        handoff.documents = await original.unsentDrafts()
        XCTAssertEqual(handoff.documents.map(\.name), ["local.md"])
        await handoff.bindDrafts(to: fresh, room: "room")
        handoff.sourceIDs = ["first"]
        handoff.users = [.init(role: .user, content: "latest")]
        let checkpoint = AgentRunCheckpoint(scope: "new", messages: handoff.users)
        let capability = try XCTUnwrap(ReplyModel().memoryCapabilitySnapshot)
        let messages = try handoff.project(.init(checkpoint: checkpoint, messages: handoff.users), tools: [], model: capability)
        let text = try XCTUnwrap(messages.first(where: { $0.role == .system })?.content)
        let facts = try JSONSerialization.jsonObject(with: Data(text.dropFirst(AgentMessage.previousTurnMarker.count).utf8))
        let refs = try XCTUnwrap((facts as? [String: Any])?["unsentDocumentRefs"] as? [String])
        XCTAssertEqual(refs.count, 1)
        XCTAssertNotEqual(refs.first, draft.reference)
        guard case .invalid = await fresh.reserveDocuments(references: refs, targetRoomID: "other", callID: "other")
        else { return XCTFail("Draft must not leave the receiving room") }
        guard case .success = await fresh.reserveDocuments(references: refs, targetRoomID: "room", callID: "fresh")
        else { return XCTFail("Reissued reference is not usable") }
    }
}

private struct ReplyBoundaryModel: AgentModelClient {
    let fail: Bool
    func complete(messages: [AgentMessage], tools: [AgentToolDefinition], timeout: TimeInterval) throws -> AgentMessage {
        if fail { throw AgentRuntimeError.provider(503) }
        return .init(role: .assistant, toolCalls: [
            .init(id: "one", name: "action", arguments: "{}"),
            .init(id: "two", name: "action", arguments: "{}")
        ])
    }
}

extension AgentDirectReplyInterruptionTests {
    func testInterruptRetrySleepDoesNotRestartRequest() async throws {
        let control = AgentReplyControl()
        let gate = AgentWorkerProcessGate()
        let runtime = AgentRuntime(retrySleeper: { _ in await gate.block() })
        let run = Task {
            try await AgentReplyControl.$current.withValue(control) {
                try await runtime.run(
                    checkpoint: .init(scope: "retry", messages: [.init(role: .user, content: "first")]),
                    scope: "retry", policy: .init(), model: ReplyBoundaryModel(fail: true), tools: [],
                    execute: { _ in XCTFail("Unexpected tool"); return .failure("unexpected") })
            }
        }
        await gate.waitUntilBlocked()
        control.interrupt()
        let checkpoint = try await run.value
        await gate.release()
        XCTAssertEqual(checkpoint.status, .superseded)
        XCTAssertEqual(checkpoint.modelCalls, 1)
        XCTAssertTrue(checkpoint.receipts.isEmpty)
    }

    func testInterruptAfterFirstToolStopsRestOfBatchAndBlocksRecovery() async throws {
        let control = AgentReplyControl()
        let tools = [AgentToolDefinition(name: "action", description: "write",
            schema: Data(#"{"type":"object","properties":{},"additionalProperties":false}"#.utf8), effect: .write)]
        let runtime = AgentRuntime()
        let result = try await AgentReplyControl.$current.withValue(control) {
            try await runtime.run(
                checkpoint: .init(scope: "batch", messages: [.init(role: .user, content: "first")]),
                scope: "batch", policy: .init(), model: ReplyBoundaryModel(fail: false), tools: tools,
                execute: { call in
                    XCTAssertEqual(call.id, "one")
                    control.interrupt()
                    return .init("committed")
                })
        }
        XCTAssertEqual(result.status, .superseded)
        XCTAssertEqual(result.receipts["one"]?.content, "committed")
        XCTAssertEqual(result.pendingCalls.map(\.id), ["two"])
        let recovered = try await runtime.run(checkpoint: result, scope: "batch", policy: .init(),
            model: ReplyBoundaryModel(fail: false), tools: tools,
            execute: { _ in XCTFail("Must not replay superseded operations"); return .failure("unexpected") })
        XCTAssertEqual(recovered, result)
    }
}
