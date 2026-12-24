import ChatOSAgentRuntime
@testable import ChatOSConnector
import ChatOSCore
import Foundation
import XCTest

final class LocalAgentDirectProjectCommunicationTests: XCTestCase {
    func testMixedProjectMessagesShareRoomButCannotAcknowledgeOneAnother() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("direct-projects-\(UUID())")
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("chat.db")
        let service = NativeAgentGroupChatService(databaseURL: url)
        let store = try await service.store()
        let agent = try await store.createAgent(
            ownerUserID: "alice", draft: .init(name: "Agent", rolePrompt: "Read", modelConfigID: "model")
        )
        let room = try await store.openHumanAgentDirect(ownerUserID: "alice", agentID: agent.id)
        let same = try await store.openHumanAgentDirect(ownerUserID: "alice", agentID: agent.id)
        XCTAssertEqual(same.id, room.id)
        let a = ProjectAgentMessageProject(id: "project-a", name: "Alpha")
        let b = ProjectAgentMessageProject(id: "project-b", name: "Beta")
        let first = try await store.postMessage(ownerUserID: "alice", roomID: room.id, draft: .init(
            senderKind: .human, senderID: "alice", content: "Ask Alpha", selectedProjects: [a]
        ))
        let firstDelivery = try XCTUnwrap(first.deliveries.first)
        for projects in [[], [a], [a, b]] {
            let messages = try LocalAgentGroupChatScheduler.initialMessages(
                profile: agent, delivery: firstDelivery,
                communicationSkill: LocalAgentCompactCommunicationSkill.snapshot(
                    language: .simplifiedChinese, audience: .manager
                ),
                builtinCapabilities: [], directProjects: projects
            )
            let system = try XCTUnwrap(messages.first?.content)
            XCTAssertTrue(system.contains("能一句说清就停"))
            XCTAssertTrue(system.contains("别重讲已经聊过的方案"))
            XCTAssertTrue(system.contains("chat_read_inbox"))
            XCTAssertTrue(system.contains("角色指令：Read"))
        }
        let claim = try await store.claimNextDelivery(ownerUserID: "alice", agentID: agent.id, nowUnixMs: 100)
        XCTAssertEqual(claim?.id, firstDelivery.id)
        let second = try await store.postMessage(ownerUserID: "alice", roomID: room.id, draft: .init(
            senderKind: .human, senderID: "alice", content: "Ask Beta", selectedProjects: [b]
        ))
        let comparison = try await store.postMessage(ownerUserID: "alice", roomID: room.id, draft: .init(
            senderKind: .human, senderID: "alice", content: "Compare both", selectedProjects: [a, b]
        ))
        let plain = try await store.postMessage(ownerUserID: "alice", roomID: room.id, draft: .init(
            senderKind: .human, senderID: "alice", content: "Plain chat", selectedProjects: []
        ))
        let context = try LocalAgentChatRunContext(
            ownerUserID: "alice", projectID: room.projectID, roomID: room.id, agentID: agent.id,
            deliveryID: firstDelivery.id, triggerMessageID: first.message.id, rootMessageID: first.message.id,
            runID: "first-run", hopCount: 0, selectedProjects: [a]
        )
        // Read the full history without the normal before-trigger cursor. A prior unscoped
        // answer may contain results from outside the current project.
        let scoped = try await store.agentHistory(context: context, roomID: room.id, includeUnassigned: true, limit: 20)
        XCTAssertEqual(scoped.map { $0.message.id }, [first.message.id])
        let provider = try await LocalAgentRelayMCPServer(service: service).connect(
            context: context, progressiveCommunication: true
        )
        let registry = try await AgentToolProviderRegistry(providers: [provider])
        let visibility = AgentToolVisibility(names: LocalAgentCommunicationToolDisclosure.coreNames)
        let disclosure = try await LocalAgentCommunicationToolDisclosure(registry: registry, chat: provider, saved: visibility)
        let initialVisibility = try await disclosure.restore()
        XCTAssertEqual(Set(initialVisibility.names), [
            "chat_read_inbox", "chat_send_message", "agent_cycle_complete", "agent_skill_activate",
        ])
        let activateHistory = AgentToolCall(id: "activate", name: "agent_skill_activate",
            arguments: #"{"skill_ref":"product-skill:chatos-relay-context","tool_names":["chat_read_messages"]}"#)
        let activated = try await disclosure.execute(activateHistory)
        XCTAssertFalse(activated.isError)
        let expanded = try XCTUnwrap(activated.toolVisibility)
        XCTAssertTrue(expanded.names.contains("chat_read_messages"))
        XCTAssertTrue(expanded.names.contains("agent_skill_read_resource"))
        XCTAssertFalse(expanded.names.contains("agent_workspace_snapshot"))
        let readCall = AgentToolCall(id: "read", name: "chat_read_inbox", arguments: "{}")
        let batch = try await provider.execute(readCall)
        XCTAssertTrue(batch.content.contains("Ask Alpha"))
        XCTAssertFalse(batch.content.contains("Ask Beta"))
        XCTAssertFalse(batch.content.contains("Compare both"))
        let others = try await store.listAllUnreadMessages(ownerUserID: "alice", agentID: agent.id)
        XCTAssertTrue(others.isEmpty)

        let sent = try await provider.execute(.init(id: "send", name: "chat_send_message", arguments: #"{"content":"Alpha answer"}"#))
        XCTAssertFalse(sent.isError)
        let reconnected = try await LocalAgentRelayMCPServer(service: service).connect(
            context: context, progressiveCommunication: true
        )
        let replay = try await reconnected.execute(.init(
            id: "send", name: "chat_send_message", arguments: #"{"content":"Alpha answer"}"#
        ))
        XCTAssertFalse(replay.isError)
        var checkpoint = AgentRunCheckpoint(scope: "direct", messages: [.init(role: .assistant, toolCalls: [readCall])])
        checkpoint.receipts[readCall.id] = batch
        try await reconnected.restoreManagerInbox(from: checkpoint)
        let complete = try await reconnected.execute(.init(id: "finish", name: "agent_cycle_complete", arguments: "{}"))
        XCTAssertFalse(complete.isError)
        let history = try await registry.execute(.init(id: "history", name: "chat_read_messages", arguments: "{}"))
        XCTAssertFalse(history.content.contains("Ask Beta"))
        XCTAssertFalse(history.content.contains("Plain chat"))
        for post in [second, comparison, plain] {
            let id = try XCTUnwrap(post.deliveries.first?.id)
            let remaining = try await store.delivery(ownerUserID: "alice", deliveryID: id)
            XCTAssertEqual(remaining?.status, .pending)
        }
        let reopened = try PostgresAgentGroupChatStore(databaseURL: url)
        let messages = try await reopened.listMessages(ownerUserID: "alice", roomID: room.id)
        XCTAssertEqual(messages.filter { $0.content == "Alpha answer" }.count, 1)
        XCTAssertEqual(messages.first { $0.id == comparison.message.id }?.selectedProjects, [a, b])
        XCTAssertEqual(messages.first { $0.content == "Alpha answer" }?.selectedProjects, [a])
        XCTAssertEqual(messages.first { $0.id == plain.message.id }?.selectedProjects, [])
    }

    func testWorkerProjectsActualToolSchemasAndPinsPreviouslyIssuedBatch() async throws {
        guard let path = ProcessInfo.processInfo.environment["CHATOS_TEST_AGENT_WORKER_PATH"] else {
            throw XCTSkip("Set CHATOS_TEST_AGENT_WORKER_PATH to the built Agent Worker")
        }
        let runtime = AgentWorkerProcessClient(executableURL: URL(fileURLWithPath: path))
        var initial = AgentRunCheckpoint(scope: "disclosure", messages: [.init(role: .user, content: "Read the history")])
        initial.toolVisibility = .init(names: ["open", "finish"])
        let model = DisclosureModel()
        let persisted = DisclosureCheckpoint()
        let tools = ["open", "history", "finish"].map { name in
            AgentToolDefinition(
                name: name, description: name,
                schema: Data(#"{"type":"object","properties":{},"additionalProperties":false}"#.utf8),
                effect: name == "finish" ? .terminal : .readOnly
            )
        }
        let execute: AgentRuntime.Executor = { call in
            if call.name == "open" {
                var outcome = AgentToolOutcome("History opened")
                outcome.toolVisibility = .init(names: ["open", "history", "finish"])
                return outcome
            }
            return .init(call.name)
        }
        let result = try await runtime.executeRun(
            checkpoint: initial, scope: initial.scope, policy: .init(), model: model, tools: tools,
            execute: execute, completionCheck: { nil }, contextProvider: nil,
            record: { checkpoint, event in
                if event.kind == "tool_completed", checkpoint.receipts["open"] != nil,
                   checkpoint.pendingCalls.first?.id == "guessed" {
                    try await persisted.save(checkpoint)
                }
            }
        )
        let history = await model.toolNames
        XCTAssertEqual(history.first, Set(["open", "finish"]))
        XCTAssertEqual(history.dropFirst().first, Set(["open", "history", "finish"]))
        XCTAssertEqual(result.receipts["guessed"]?.isError, true)
        XCTAssertEqual(result.receipts["actual"]?.content, "history")
        XCTAssertEqual(result.toolVisibility?.names, ["open", "history", "finish"])
        XCTAssertEqual(result.status, .completed)

        let onDisk = await persisted.data
        let saved = try JSONDecoder().decode(AgentRunCheckpoint.self, from: XCTUnwrap(onDisk))
        let resumedModel = DisclosureModel(startingAt: 1)
        let resumed = try await AgentWorkerProcessClient(executableURL: URL(fileURLWithPath: path)).executeRun(
            checkpoint: saved, scope: saved.scope, policy: .init(), model: resumedModel, tools: tools,
            execute: execute, completionCheck: { nil }, contextProvider: nil, record: { _, _ in }
        )
        let resumedToolNames = await resumedModel.toolNames
        XCTAssertEqual(resumedToolNames.first, Set(["open", "history", "finish"]))
        XCTAssertEqual(resumed.receipts["guessed"]?.isError, true)
        XCTAssertEqual(resumed.receipts["actual"]?.content, "history")
        XCTAssertEqual(resumed.status, .completed)
    }
}

private actor DisclosureCheckpoint {
    private(set) var data: Data?

    func save(_ checkpoint: AgentRunCheckpoint) throws {
        data = try JSONEncoder().encode(checkpoint)
    }
}

private actor DisclosureModel: AgentModelClient {
    private(set) var toolNames: [Set<String>] = []
    let startingAt: Int

    init(startingAt: Int = 0) { self.startingAt = startingAt }

    func complete(messages: [AgentMessage], tools: [AgentToolDefinition], timeout: TimeInterval) async throws -> AgentMessage {
        toolNames.append(Set(tools.map(\.name)))
        let calls: [AgentToolCall] = switch startingAt + toolNames.count {
        case 1: [.init(id: "open", name: "open", arguments: "{}"), .init(id: "guessed", name: "history", arguments: "{}")]
        case 2: [.init(id: "actual", name: "history", arguments: "{}")]
        default: [.init(id: "finish", name: "finish", arguments: "{}")]
        }
        return .init(role: .assistant, content: "", toolCalls: calls)
    }
}

extension LocalAgentDirectProjectCommunicationTests {
    func testSelectedProjectReadAndTaskCallbackStayBoundThroughReconnect() async throws {
        try await exerciseProjectTask(overlappingReconcile: false)
    }

    func testReviewReconcileWhileOrdinaryDrainIsReadingAnOlderVersion() async throws {
        try await exerciseProjectTask(overlappingReconcile: true)
    }

    func testDirectTaskRetriesNewMethodsWithSameIdentityAndDoesNotRepublishOldBlocks() async throws {
        try await exerciseProjectTask(overlappingReconcile: false, recovery: true)
    }

    func testFirstAttemptWaitsForActualUserInputOrUncertainEffectsWithoutRetrying() async throws {
        for classification in ["user_action_required", "unknown_side_effects_needs_review", "replan_required"] {
            try await exerciseProjectTask(overlappingReconcile: false, waitingFor: classification)
        }
    }

    func testResultWakeCanAdjustSameTaskWithoutAnotherHumanMessage() async throws {
        try await exerciseProjectTask(overlappingReconcile: false, waitingFor: "unclassified")
    }

    func testProgressLookupSurvivesStartOnlyActivationAndResumeWithoutCreatingWork() async throws {
        try await exerciseProjectTask(overlappingReconcile: false, checkProgress: true)
    }

    private func exerciseProjectTask(
        overlappingReconcile: Bool, recovery: Bool = false, waitingFor: String? = nil, checkProgress: Bool = false
    ) async throws {
        guard ProcessInfo.processInfo.environment["CHATOS_CODE_READ_WORKER_PATH"] != nil else {
            throw XCTSkip("Set CHATOS_CODE_READ_WORKER_PATH to the built Code Read Worker")
        }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("direct-task-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        for name in ["Alpha", "Beta", "Outside"] {
            let directory = root.appendingPathComponent(name, isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try name.write(to: directory.appendingPathComponent("test.txt"), atomically: true, encoding: .utf8)
        }
        let stateURL = root.appendingPathComponent("connector.json")
        var state = NativeConnectorPersistentState.empty
        state.user = .init(id: "alice", username: "alice", displayName: nil, role: "user")
        state.deviceID = "test-device"
        state.workspaces = [.init(id: "test-space", alias: "Test", absoluteRoot: root.path, fingerprint: "test")]
        try NativeConnectorStateStore(stateURL: stateURL).save(state)
        let connector = try NativeLocalConnectorService(
            configuration: .init(gatewayBaseURL: URL(string: "http://127.0.0.1:1")!, stateURL: stateURL),
            ticketProvider: DirectTaskTicketProvider()
        )
        let projects = NativeLocalProjectsService(connector: connector, databaseURL: root.appendingPathComponent("projects.db"))
        var selected: [ProjectAgentMessageProject] = []
        for name in ["Alpha", "Beta"] {
            let record = try await projects.create(ownerUserID: "alice", draft: .init(
                name: name, workspaceID: "test-space", relativeRoot: name
            ))
            selected.append(.init(id: record.id, name: record.name))
        }
        let service = NativeAgentGroupChatService(databaseURL: root.appendingPathComponent("relay.db"))
        let store = try await service.store()
        let profile = try await store.createAgent(
            ownerUserID: "alice", draft: .init(name: "Tester", rolePrompt: "Inspect", modelConfigID: "model",
                                               permissionIDs: [LocalAgentPermission.computerFileReadWrite])
        )
        let room = try await store.openHumanAgentDirect(ownerUserID: "alice", agentID: profile.id)
        let posted = try await store.postMessage(ownerUserID: "alice", roomID: room.id, draft: .init(
            senderKind: .human, senderID: "alice", content: "Verify Beta and tell me the result", selectedProjects: selected
        ))
        let claimed = try await store.claimNextDelivery(ownerUserID: "alice", agentID: profile.id, nowUnixMs: 100)
        let delivery = try XCTUnwrap(claimed)
        let runID = UUID()
        let context = try LocalAgentChatRunContext(
            ownerUserID: "alice", projectID: room.projectID, roomID: room.id, agentID: profile.id,
            deliveryID: delivery.id, triggerMessageID: posted.message.id, rootMessageID: posted.message.rootMessageID,
            runID: runID.uuidString.lowercased(), hopCount: 0, selectedProjects: selected
        )
        var checkpoint = AgentRunCheckpoint(scope: LocalAgentGroupChatRun.runtimeScope(for: context), messages: [])
        checkpoint.id = runID
        checkpoint.toolVisibility = AgentToolVisibility(names: LocalAgentCommunicationToolDisclosure.coreNames)
        try await store.saveRun(.init(
            id: runID, context: context, modelConfigID: "model", policy: .init(), checkpoint: checkpoint,
            createdAtUnixMs: 100, updatedAtUnixMs: 100
        ))

        let host = DirectTaskHostStub(projectID: selected[1].id)
        let workspace = NativeLocalAgentWorkspaceService(host: host)
        let conversations = NativeLocalAgentProjectConversationService(host: host, workspace: workspace)
        await conversations.configure(ownerUserID: "alice")
        let taskService = NativeLocalAgentDirectProjectTasks(
            host: host, conversations: conversations, projects: projects, groupChat: service, wakeWorker: {}
        )
        let skills = ProductToolSkillSession()
        let tools = LocalAgentDirectProjectTools(
            context: context, projectsService: projects, connector: connector, productSkills: skills,
            taskService: taskService
        )
        let registry = try await AgentToolProviderRegistry(providers: [tools])
        let privateTask = try XCTUnwrap(registry.definitions.first { $0.name == LocalAgentDirectProjectTools.startTaskName })
        XCTAssertEqual(privateTask.skillBindingID, ProductToolSkillBindingID.directProjectTask)
        let main = try NativeLocalConnectorService.mainChatTaskSkillSnapshot()
        XCTAssertFalse(main.bundle.toolSkillBindings.flatMap(\.toolNames).contains(privateTask.name))
        let read = try await registry.execute(.init(id: "read", name: "read_file_range",
            arguments: #"{"project_slot":2,"path":"test.txt","start_line":1,"end_line":1}"#))
        XCTAssertTrue(read.content.contains("Beta"))
        XCTAssertFalse(read.content.contains("Alpha"))
        let outside = try await registry.execute(.init(id: "outside", name: "read_file_range",
            arguments: #"{"project_slot":2,"path":"../Outside/test.txt","start_line":1,"end_line":1}"#))
        XCTAssertFalse(outside.content.contains("Outside"))
        XCTAssertTrue(outside.content.contains("error"))
        let invalid = try await registry.execute(.init(id: "forged", name: "list_dir", arguments: #"{"project_id":"raw-id"}"#))
        XCTAssertTrue(invalid.isError)
        let rejected = try await registry.execute(.init(id: "outside-task", name: LocalAgentDirectProjectTools.startTaskName,
            arguments: #"{"project_slot":3,"title":"Verify another project","objective":"Verify another project","capabilities":["project_read"]}"#))
        XCTAssertTrue(rejected.isError)
        XCTAssertTrue(rejected.content.contains("项目编号不在本轮选择范围内"))
        let call = AgentToolCall(id: "delegate", name: LocalAgentDirectProjectTools.startTaskName,
            arguments: #"{"project_slot":2,"title":"Verify Beta","objective":"Verify Beta","capabilities":["project_read"]}"#)
        let submitted = try await registry.execute(call)
        XCTAssertFalse(submitted.isError)
        _ = try await registry.execute(call)
        let creates = await host.creates
        XCTAssertEqual(creates, 1)
        let queued = try await taskService.activity(ownerUserID: "alice", agentID: profile.id)
        XCTAssertEqual(queued.map(\.sourceMessageID), [posted.message.id])
        XCTAssertEqual(queued.first?.taskStatus, "ready")
        let otherAgent = try await taskService.activity(ownerUserID: "alice", agentID: "another-agent")
        XCTAssertTrue(otherAgent.isEmpty)
        await host.startRunning()
        let running = try await taskService.activity(ownerUserID: "alice", agentID: profile.id)
        XCTAssertEqual(running.first?.id, queued.first?.id)
        XCTAssertEqual(running.first?.runStatus, "waiting_tool_result")
        XCTAssertEqual(running.first?.activity?.detail, "正在执行本地工具")
        XCTAssertEqual(running.first?.activity?.route.runID, "task-run")
        if checkProgress {
            let relay = try await LocalAgentRelayMCPServer(service: service).connect(
                context: context, progressiveCommunication: true, productSkillSession: skills
            )
            let scoped = try await AgentToolProviderRegistry(providers: [relay, tools])
            let session = try await LocalAgentCommunicationToolDisclosure(
                registry: scoped, chat: relay, saved: XCTUnwrap(checkpoint.toolVisibility)
            )
            let get = LocalAgentDirectProjectTools.getTaskName
            let initial = try await session.restore()
            XCTAssertTrue(initial.names.contains(get))
            XCTAssertFalse(initial.names.contains(privateTask.name))
            let readOnly = try await session.execute(.init(id: "files", name: "agent_skill_activate",
                arguments: #"{"skill_ref":"product-skill:chatos-project-read","tool_names":["list_dir"]}"#))
            XCTAssertFalse(readOnly.isError, readOnly.content)
            XCTAssertTrue(readOnly.toolVisibility?.names.contains(get) == true)
            let opened = try await session.execute(.init(id: "open", name: "agent_skill_activate",
                arguments: #"{"skill_ref":"product-skill:chatos-async-task-orchestration","tool_names":["agent_project_start_task"]}"#))
            let saved = try XCTUnwrap(opened.toolVisibility)
            XCTAssertTrue(saved.names.contains(privateTask.name))
            XCTAssertTrue(saved.names.contains(get))
            XCTAssertFalse(saved.names.contains(LocalAgentDirectProjectTools.retryTaskName))
            let resumed = try await LocalAgentCommunicationToolDisclosure(registry: scoped, chat: relay, saved: saved)
            let visible = try await resumed.restore()
            XCTAssertTrue(visible.names.contains(get))
            let ref = try XCTUnwrap(running.first?.id)
            let status = try await resumed.execute(.init(id: "progress", name: get,
                arguments: #"{"task_ref":"\#(ref)"}"#))
            XCTAssertFalse(status.isError, status.content)
            XCTAssertTrue(status.content.contains("waiting_tool_result"), status.content)
            let total = await host.creates
            XCTAssertEqual(total, 1)
            return
        }
        if let waitingFor {
            let userInput = waitingFor == "user_action_required"
            await host.block(waitingFor, question: userInput ? "Which account?" : nil,
                             review: waitingFor == "replan_required", version: 3)
            for _ in 0..<2 { try await taskService.drain(ownerUserID: "alice", reconcileFinished: true) }
            let retries = await host.retries
            XCTAssertTrue(retries.isEmpty)
            let notices = try await store.listMessages(ownerUserID: "alice", roomID: room.id)
                .compactMap(DirectTaskNotice.init).filter { $0.kind == .blocked }
            XCTAssertEqual(notices.count, 1)
            let wake = try await claimResult(context, store: store)
            let ref = try XCTUnwrap(notices.first?.graphID)
            let retry = AgentToolCall(
                id: "retry", name: LocalAgentDirectProjectTools.retryTaskName,
                arguments: #"{"task_ref":"\#(ref)","version":3,"instruction":"inspect local output"}"#
            )
            if waitingFor == "unclassified" {
                let resumed = try await taskService.manage(context: wake, call: retry)
                XCTAssertFalse(resumed.isError, resumed.content)
                let duplicate = try await taskService.manage(context: wake, call: retry)
                XCTAssertTrue(duplicate.isError)
                let current = try await store.directTaskResult(wake)
                XCTAssertNil(current)
                let instructions = await host.retries
                XCTAssertEqual(instructions, ["inspect local output"])
            } else {
                XCTAssertEqual(notices.first?.stateHint, userInput ? .userInput : .review)
                if !userInput {
                    let unsafe = try await taskService.manage(context: wake, call: retry)
                    XCTAssertTrue(unsafe.isError)
                }
            }
            return
        }
        if recovery {
            try await exerciseRecovery(host: host, service: taskService, store: store,
                                       context: context, registry: registry, graphID: XCTUnwrap(queued.first?.id))
            return
        }
        await host.finish()
        let switched = try await store.postMessage(ownerUserID: "alice", roomID: room.id, draft: .init(
            senderKind: .human, senderID: "alice", content: "Back to Alpha", selectedProjects: [selected[0]]
        ))
        let recovered = NativeLocalAgentDirectProjectTasks(
            host: host, conversations: conversations, projects: projects, groupChat: service, wakeWorker: {}
        )
        if overlappingReconcile {
            // The timer has read v3. The event consumer requests a full reconciliation
            // while the Host is returning that snapshot and v4 is already available.
            await host.onNextGraphRead {
                await host.finish(summary: "Newer result", version: 4)
                try await recovered.drain(ownerUserID: "alice", reconcileFinished: true)
            }
            try await recovered.drain(ownerUserID: "alice")
            for _ in 0..<3 { try await recovered.drain(ownerUserID: "alice") }
            let seen = try await store.listMessages(ownerUserID: "alice", roomID: room.id)
            try await recovered.drain(ownerUserID: "alice", reconcileFinished: true)
            let replay = try await store.listMessages(ownerUserID: "alice", roomID: room.id)
            XCTAssertEqual(replay.filter { $0.content.contains("Newer result") }.count, 1)
            XCTAssertEqual(seen.filter { $0.content.contains("Newer result") }.count, 1)
            return
        }
        try await recovered.drain(ownerUserID: "alice")
        try await recovered.drain(ownerUserID: "alice")
        let afterRestart = try await recovered.activity(ownerUserID: "alice", agentID: profile.id)
        XCTAssertEqual(afterRestart.first?.id, queued.first?.id)
        XCTAssertEqual(afterRestart.first?.taskStatus, "succeeded")
        XCTAssertEqual(afterRestart.first?.activity?.route.taskID, queued.first?.activity?.route.taskID)
        let transcript = try await store.listMessages(ownerUserID: "alice", roomID: room.id)
        let result = try XCTUnwrap(transcript.first { $0.content.contains("Verified in Beta") })
        let progress = try XCTUnwrap(transcript.first { $0.content.contains("Read Beta file") })
        XCTAssertEqual(transcript.count, 4)
        let notice = try XCTUnwrap(DirectTaskNotice(progress))
        XCTAssertEqual(notice.text, "Read Beta file")
        XCTAssertFalse(progress.content.contains("[1970-"))
        XCTAssertEqual(notice.graphID, queued.first?.id)
        XCTAssertEqual(DirectTaskNotice(result)?.kind, .succeeded)
        XCTAssertEqual(progress.replyToMessageID, posted.message.id)
        XCTAssertEqual(progress.selectedProjects, [selected[1]])
        XCTAssertEqual(result.replyToMessageID, posted.message.id)
        XCTAssertEqual(result.rootMessageID, posted.message.rootMessageID)
        XCTAssertEqual(result.selectedProjects, [selected[1]])
        let remaining = try await store.pendingDirectTasks(ownerUserID: "alice")
        XCTAssertTrue(remaining.isEmpty)
        let unrelated = try await store.pendingDirectTasks(ownerUserID: "alice", changedGraphIDs: ["unrelated"])
        XCTAssertTrue(unrelated.isEmpty)
        await host.finish(summary: "Verified in Beta on the next attempt", version: 4)
        await host.onNextGraphRead { throw URLError(.networkConnectionLost) }
        try await recovered.drain(ownerUserID: "alice", startedRunIDs: ["task-run"])
        let interrupted = try await store.listMessages(ownerUserID: "alice", roomID: room.id)
        XCTAssertEqual(interrupted.count, transcript.count)
        try await recovered.drain(ownerUserID: "alice")
        let refreshed = try await store.listMessages(ownerUserID: "alice", roomID: room.id)
        XCTAssertEqual(refreshed.filter { $0.content.contains("on the next attempt") }.count, 1)
        try await recovered.drain(ownerUserID: "alice", reconcileFinished: true)
        let afterRetry = try await store.listMessages(ownerUserID: "alice", roomID: room.id)
        let retried = afterRetry.filter { $0.content.contains("Verified in Beta on the next attempt") }
        XCTAssertEqual(retried.count, 1)
        XCTAssertEqual(retried.first?.replyToMessageID, posted.message.id)
        XCTAssertEqual(retried.first?.selectedProjects, [selected[1]])
        let laterDeliveryID = try XCTUnwrap(switched.deliveries.first?.id)
        let laterDelivery = try await store.delivery(ownerUserID: "alice", deliveryID: laterDeliveryID)
        XCTAssertEqual(laterDelivery?.status, .pending)

        if let executable = ProcessInfo.processInfo.environment["CHATOS_LOCAL_AGENT_HOST_PATH"] {
            let realHost = NativeLocalAgentHostLifecycle(configuration: .init(
                executableURL: URL(fileURLWithPath: executable), databaseURL: root.appendingPathComponent("host.db"),
                memorySourceID: "private-task-fixture"
            ))
            do {
                try await realHost.startForBootstrap(ownerUserID: "alice")
                let controls = NativeLocalAgentControlPlaneClient(host: realHost)
                try await controls.publishModel(directTaskModel)
                try await controls.publishCapabilities(.init(
                    ownerUserID: "alice", profileKey: "task_execution", capabilityPolicyRevision: "cap"
                ))
                let skill = try NativeLocalConnectorService.taskExecutionSkillSnapshot()
                try await controls.publishCapabilities(.init(
                    ownerUserID: "alice", profileKey: "task_skill_bundle_internal", capabilityPolicyRevision: "cap",
                    instructions: try NativeLocalConnectorService.encodedSkillBundle(skill.bundle)
                ))
                let workspace = NativeLocalAgentWorkspaceService(host: realHost)
                let conversations = NativeLocalAgentProjectConversationService(host: realHost, workspace: workspace)
                await conversations.configure(ownerUserID: "alice")
                let live = NativeLocalAgentDirectProjectTasks(
                    host: realHost, conversations: conversations, projects: projects, groupChat: service, wakeWorker: {}
                )
                let realCall = AgentToolCall(id: "live-delegate", name: call.name, arguments: call.arguments)
                let outcome = try await live.start(context: context, project: selected[1], call: realCall)
                XCTAssertFalse(outcome.isError)
                let id = try XCTUnwrap(outcome.content.split(separator: "：").last.map(String.init))
                let client = NativeLocalAgentTaskClient(host: realHost)
                let repeated = try await live.start(context: context, project: selected[1], call: realCall)
                XCTAssertEqual(repeated.content, outcome.content)
                do {
                    _ = try await client.graph(ownerUserID: "another-account", graphID: id)
                    XCTFail("A second account read the private Task")
                } catch NativeLocalAgentHostError.ownerMismatch {
                }
                let graph = try await client.graph(ownerUserID: "alice", graphID: id)
                XCTAssertEqual(graph.sourceEntityID, posted.message.id)
                let task = try XCTUnwrap(graph.tasks.first)
                guard case let .object(input) = task.input else { throw NativeLocalAgentHostError.invalidResponse }
                XCTAssertEqual(input["project_id"], .string(selected[1].id))
                let cancelled = try await client.cancel(ownerUserID: "alice", taskID: task.taskID, expectedVersion: nil,
                                                        reason: "Integration verification")
                XCTAssertEqual(cancelled.tasks.first?.status, "cancelled")
                try await live.drain(ownerUserID: "alice")
                try await live.drain(ownerUserID: "alice")
                let final = try await store.listMessages(ownerUserID: "alice", roomID: room.id)
                let callbacks = final.filter { $0.content.contains("已取消") }
                XCTAssertEqual(callbacks.count, 1)
                XCTAssertEqual(callbacks.first?.replyToMessageID, posted.message.id)
                XCTAssertEqual(callbacks.first?.selectedProjects, [selected[1]])

                try await verifyVoiceProject(service: service, projects: selected, live: live, call: realCall)

                let alphaCall = AgentToolCall(id: "live-delegate-alpha", name: call.name, arguments:
                    #"{"project_slot":1,"title":"Verify Alpha","objective":"Verify Alpha","capabilities":["project_read"]}"#)
                let betaCall = AgentToolCall(id: "live-read-beta", name: call.name, arguments: call.arguments)
                var tasks: [(String, LocalAgentTaskRecord)] = []
                for (index, verificationCall) in [alphaCall, betaCall].enumerated() {
                    let receipt = try await live.start(context: context, project: selected[index], call: verificationCall)
                    XCTAssertFalse(receipt.isError)
                    let graphID = try XCTUnwrap(receipt.content.split(separator: "：").last.map(String.init))
                    let taskGraph = try await client.graph(ownerUserID: "alice", graphID: graphID)
                    tasks.append((selected[index].name, try XCTUnwrap(taskGraph.tasks.first)))
                }
                try await realHost.restart(ownerUserID: "alice", credentialEnvironment: [:])
                let executor = NativeLocalAgentProjectToolExecutor(host: realHost, projects: projects, connector: connector, groupChat: service)
                for (projectName, graphTask) in tasks {
                    var run: LocalAgentRunRecord?
                    for _ in 0..<100 {
                        run = try await client.runs(ownerUserID: "alice", taskID: graphTask.taskID, limit: 1).first
                        if run != nil { break }
                        try await Task.sleep(for: .milliseconds(50))
                    }
                    let runID = try XCTUnwrap(run).runID
                    let scope = try await NativeLocalAgentProjectContextResolver(
                        host: realHost, projects: projects, connector: connector, groupChat: service
                    ).resolve(ownerUserID: "alice", runID: runID)
                    XCTAssertEqual(scope.directFileScope, .workspace)
                    try await verifyPrivateTaskTools(runID: runID, projectName: projectName, executor: executor)
                }
                await realHost.stop()
            } catch {
                await realHost.stop()
                throw error
            }
        }
    }

    private func verifyVoiceProject(service: NativeAgentGroupChatService, projects: [ProjectAgentMessageProject],
                                    live: NativeLocalAgentDirectProjectTasks, call: AgentToolCall) async throws {
        let store = try await service.store()
        let agent = try await store.createAgent(
            ownerUserID: "alice", draft: .init(name: "Voice", rolePrompt: "Inspect", modelConfigID: "model")
        )
        let room = try await store.openHumanAgentDirect(ownerUserID: "alice", agentID: agent.id)
        let session = LocalAgentVoiceSession(service: service, store: store, profile: agent, room: room.id,
                                             projects: projects, model: DisclosureModel(), policy: .init(), directTasks: live)
        let post = try await session.submitTask("Check Beta", utterance: UUID())
        let claimed = try await store.claimNextDelivery(ownerUserID: "alice", agentID: agent.id, nowUnixMs: 100)
        let delivery = try XCTUnwrap(claimed)
        let run = UUID()
        let context = try LocalAgentChatRunContext(
            ownerUserID: "alice", projectID: room.projectID, roomID: room.id, agentID: agent.id,
            deliveryID: delivery.id, triggerMessageID: post.message.id, rootMessageID: post.message.id,
            runID: run.uuidString.lowercased(), hopCount: 0, selectedProjects: projects
        )
        var checkpoint = AgentRunCheckpoint(scope: LocalAgentGroupChatRun.runtimeScope(for: context), messages: [])
        checkpoint.id = run
        try await store.saveRun(.init(id: run, context: context, modelConfigID: "model", policy: .init(),
                                      checkpoint: checkpoint, createdAtUnixMs: 100, updatedAtUnixMs: 100))
        let receipt = try await live.start(context: context, project: projects[1], call: call)
        XCTAssertFalse(receipt.isError)
        _ = try await store.completeManagerCycleDelivery(ownerUserID: "alice", deliveryID: delivery.id, agentID: agent.id,
                                                        readThroughMessageIDsByRoom: [room.id: post.message.id], nowUnixMs: 200)
        let status = try await session.taskStatus(delivery, cancelPending: true)
        XCTAssertEqual(status, .running, "Query corrections cannot stop a project")
        let stopped = try await session.taskStatus(delivery, cancelPending: true, cancelProject: true)
        XCTAssertEqual(stopped, .cancelled)
        try await live.drain(ownerUserID: "alice")
        await session.close()
        var results: [ProjectAgentMessage] = []
        for await message in session.replies { results.append(message) }
        XCTAssertEqual(results.count, 1)
        XCTAssertTrue(results.first?.content.contains("已取消") == true)
        XCTAssertEqual(results.first?.selectedProjects, [projects[1]])
        let history = try await store.listMessages(ownerUserID: "alice", roomID: room.id)
        XCTAssertTrue(history.isEmpty)
    }

    private func verifyPrivateTaskTools(
        runID: String,
        projectName: String,
        executor: NativeLocalAgentProjectToolExecutor
    ) async throws {
        func invoke(_ name: String, _ arguments: LocalAgentJSONValue) async throws -> LocalAgentJSONValue {
            try await executor.execute(ownerUserID: "alice", invocation: .init(
                invocationID: name, runID: runID, batchID: "batch", callID: name, toolName: name,
                executionRoute: "platform", arguments: arguments, sideEffecting: false, requiresApproval: false,
                approvalStatus: "not_required", approvalDecidedBy: nil, approvalReason: nil, approvalDecidedAtUnixMs: nil,
                status: "running", result: nil, error: nil, version: 1, claimToken: nil, claimUntilUnixMs: nil,
                createdAtUnixMs: 1, updatedAtUnixMs: 1
            ))
        }
        let activation = try await invoke("agent_skill_activate", .object([
            "skill_refs": .array([.string("product-skill:chatos-project-files"), .string("product-skill:chatos-project-read")]),
        ]))
        guard case let .object(activationFields) = activation else { return XCTFail("Expected a Skill result") }
        XCTAssertEqual(activationFields["is_error"], .bool(false), "\(activation)")
        let listing = try await invoke("list_dir", .object(["path": .string(".")]))
        XCTAssertTrue(String(decoding: try JSONEncoder().encode(listing), as: UTF8.self).contains("test.txt"))
        let read = try await invoke("read_file_range", .object([
            "path": .string("test.txt"), "start_line": .number(1), "end_line": .number(1),
        ]))
        let result = String(decoding: try JSONEncoder().encode(read), as: UTF8.self)
        XCTAssertTrue(result.contains(projectName))
        XCTAssertFalse(result.contains(projectName == "Alpha" ? "Beta" : "Alpha"))
    }
}

let directTaskModel = LocalAgentModelConfigSnapshot(
    ownerUserID: "alice", modelConfigRef: "model", modelConfigRevision: "model-rev",
    modelCapabilityRevision: "model-cap", contextWindowTokens: 16_000, outputReserveTokens: 2_000,
    protocolOverheadEstimatorID: "chatos-v1", credentialRef: "fixture",
    baseURL: "http://127.0.0.1:1", model: "fixture", provider: "fixture", supportsResponses: true
)

struct DirectTaskTicketProvider: LocalConnectorPairingTicketProviding {
    func issueLocalConnectorPairingTicket() async throws -> String { "unused" }
}

actor DirectTaskHostStub: LocalAgentHostClientServicing {
    let projectID: String
    private var graph: [String: Any]?
    private(set) var creates = 0
    private(set) var retries: [String] = []
    private var blocker: [String: String]?
    private var pastBlockers: [[String: String]] = []
    private var review = false
    func block(_ classification: String, question: String? = nil, review: Bool = false,
               nextMethod: String = "inspect output files", version: UInt64) {
        guard var graph, var tasks = graph["tasks"] as? [[String: Any]] else { return }
        self.review = review
        blocker = ["classification": classification, "evidence": "CLI unavailable", "previous_method": "CLI",
                   "next_method": nextMethod]
        blocker?["user_question"] = question
        tasks[0]["status"] = "blocked"
        tasks[0].removeValue(forKey: "active_run_id")
        tasks[0]["terminal_run_id"] = "task-run"
        tasks[0]["version"] = version
        graph["status"] = "failed"
        graph["tasks"] = tasks
        self.graph = graph
    }

    private var nextGraphRead: (@Sendable () async throws -> Void)?

    func onNextGraphRead(_ callback: @escaping @Sendable () async throws -> Void) {
        nextGraphRead = callback
    }

    init(projectID: String) { self.projectID = projectID }
    func start(ownerUserID: String) async throws {}
    func stop() async {}

    func startRunning() {
        guard var graph, var tasks = graph["tasks"] as? [[String: Any]] else { return }
        tasks[0]["status"] = "running"
        tasks[0]["active_run_id"] = "task-run"
        graph["tasks"] = tasks
        self.graph = graph
    }

    func finish(summary: String = "Verified in Beta", version: UInt64 = 3) {
        guard var graph, var tasks = graph["tasks"] as? [[String: Any]] else { return }
        tasks[0]["status"] = "succeeded"
        tasks[0].removeValue(forKey: "active_run_id")
        tasks[0]["terminal_run_id"] = "task-run"
        tasks[0]["result_summary"] = summary
        tasks[0]["version"] = version
        graph["status"] = "succeeded"
        graph["tasks"] = tasks
        self.graph = graph
    }

    func request(command: Data) async throws -> Data {
        let input = try XCTUnwrap(JSONSerialization.jsonObject(with: command) as? [String: Any])
        let result: [String: Any]
        switch input["type"] as? String {
        case "list_conversations":
            result = ["type": "conversations", "page": ["conversations": [[
                "conversation_id": "beta-workspace", "owner_user_id": "alice", "title": "Beta",
                "resource": ["kind": "project", "resource_id": projectID],
                "version": 1, "created_at_unix_ms": 1, "updated_at_unix_ms": 1,
            ]]]]
        case "list_latest_model_config_snapshots":
            result = ["type": "model_config_snapshots", "snapshots": [
                try JSONSerialization.jsonObject(with: JSONEncoder().encode(directTaskModel))
            ]]
        case "get_latest_capability_policy_snapshot":
            let cap = LocalAgentCapabilityPolicySnapshot(ownerUserID: "alice", profileKey: "task_execution", capabilityPolicyRevision: "cap")
            result = ["type": "capability_policy_snapshot", "snapshot": try JSONSerialization.jsonObject(with: JSONEncoder().encode(cap))]
        case "get_task_graph":
            guard let graph else { throw NativeLocalAgentHostError.hostError(code: "not_found", message: "Graph absent", retryable: false) }
            result = ["type": "task_graph", "graph": graph]
            if let callback = nextGraphRead {
                nextGraphRead = nil
                try await callback()
            }
        case "retry_task":
            var saved = try XCTUnwrap(graph)
            var tasks = try XCTUnwrap(saved["tasks"] as? [[String: Any]])
            var original = try XCTUnwrap(tasks[0]["input"] as? [String: Any])
            let version = try XCTUnwrap(input["expected_version"] as? UInt64)
            XCTAssertEqual(version, tasks[0]["version"] as? UInt64)
            XCTAssertEqual(input["task_id"] as? String, tasks[0]["task_id"] as? String)
            XCTAssertEqual(tasks[0]["status"] as? String, "blocked")
            pastBlockers.append(try XCTUnwrap(blocker))
            retries.append(try XCTUnwrap(input["retry_instruction"] as? String))
            original["retry_instructions"] = retries
            tasks[0]["input"] = original
            tasks[0]["version"] = version + 1
            tasks[0]["status"] = "ready"
            tasks[0].removeValue(forKey: "terminal_run_id")
            saved["tasks"] = tasks
            saved["status"] = "pending"
            graph = saved
            result = ["type": "task_graph", "graph": saved]
        case "create_direct_project_task_graph":
            creates += 1
            let specs = try XCTUnwrap(input["tasks"] as? [[String: Any]])
            var task = try XCTUnwrap(specs.first)
            let taskInput = try XCTUnwrap(task["input"] as? [String: Any])
            XCTAssertEqual(taskInput["project_id"] as? String, projectID)
            XCTAssertEqual(taskInput["source_conversation_id"] as? String, "beta-workspace")
            XCTAssertEqual((taskInput["tool_options"] as? [String: Any])?["enabled_builtin_kinds"] as? [String], ["CodeMaintainerRead", "TerminalController"])
            let graphID = try XCTUnwrap(input["graph_id"] as? String)
            let source = try XCTUnwrap(input["source_entity_id"] as? String)
            task["graph_id"] = graphID
            task["owner_user_id"] = "alice"
            task["source_entity_type"] = "agent_direct_message"
            task["source_entity_id"] = source
            task["status"] = "ready"
            task["version"] = 1
            task["created_at_unix_ms"] = 1
            task["updated_at_unix_ms"] = 1
            let saved: [String: Any] = [
                "graph_id": graphID, "owner_user_id": "alice", "source_entity_type": "agent_direct_message",
                "source_entity_id": source, "status": "pending", "tasks": [task], "dependencies": [], "created_at_unix_ms": 1,
            ]
            graph = saved
            result = ["type": "task_graph", "graph": saved]
        case "get_run", "get_task_runs":
            let tasks = try XCTUnwrap(graph?["tasks"] as? [[String: Any]])
            let task = try XCTUnwrap(tasks.first)
            var record: [String: Any] = [
                "run_id": "task-run", "owner_user_id": "alice", "owner_entity_type": "task",
                "owner_entity_id": task["task_id"] as? String ?? "", "profile_key": "task_execution",
                "capability_policy_revision": "cap", "input": task["input"] ?? [:], "version": 1,
                "status": "waiting_tool_result", "created_at_unix_ms": 2, "updated_at_unix_ms": 3,
                "iteration": 3, "max_iterations": 600,
            ]
            if let blocker {
                record["status"] = review ? "needs_review" : "succeeded"
                record["terminal_outcome"] = ["content": "Saved changes. CLI unavailable, validation pending.",
                    "task_acceptance": ["result_status": "blocked", "blocker": blocker]]
            }
            if input["type"] as? String == "get_task_runs" {
                let history = pastBlockers.enumerated().reversed().map { index, past in
                    var earlier = record
                    earlier["run_id"] = "older-\(index)"
                    earlier["terminal_outcome"] = ["task_acceptance": ["blocker": past]]
                    return earlier
                }
                result = ["type": "task_runs", "task_id": input["task_id"] as? String ?? "", "runs": [record] + history]
            } else {
                result = ["type": "run", "run": record]
            }
        case "list_events":
            XCTAssertEqual(input["run_id"] as? String, "task-run")
            if (input["after_cursor"] as? Int64 ?? 0) < 17 {
                result = ["type": "events", "next_cursor": 17, "events": [[
                    "cursor": 17, "event_id": "progress", "run_id": "task-run",
                    "event_type": "tool_batch_completed", "created_at_unix_ms": 2,
                    "payload": ["invocations": [[
                        "tool_name": "task_run_process_record_process", "status": "succeeded",
                        "arguments": ["operation": "append", "content": "Read Beta file"],
                    ]]]
                ]]]
            } else {
                result = ["type": "events", "next_cursor": 17, "events": []]
            }
        default:
            throw NativeLocalAgentHostError.invalidResponse
        }
        return try JSONSerialization.data(withJSONObject: result)
    }
}
