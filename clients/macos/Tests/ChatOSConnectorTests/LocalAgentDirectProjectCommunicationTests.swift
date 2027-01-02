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
            "chat_read_inbox", "chat_send_message", "chat_media_create", "agent_cycle_complete", "agent_skill_activate",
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
        let batch = try await disclosure.execute(readCall)
        XCTAssertFalse(try XCTUnwrap(batch.toolVisibility).names.contains("chat_read_inbox"))
        let duplicate = try await disclosure.execute(.init(id: "second", name: readCall.name, arguments: "{}"))
        XCTAssertFalse(duplicate.madeProgress)
        XCTAssertFalse(duplicate.content.contains("wake_context"))
        let another = try await disclosure.execute(activateHistory)
        XCTAssertTrue(another.content.contains("already_open"))
        XCTAssertFalse(another.madeProgress)
        XCTAssertFalse(try XCTUnwrap(another.toolVisibility).names.contains("chat_read_inbox"))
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

    func testPauseWaitsForCurrentOperationBeforeShowingPaused() async throws {
        try await exerciseProjectTask(overlappingReconcile: false, checkPause: true)
    }

    func testReviewReconcileWhileOrdinaryDrainIsReadingAnOlderVersion() async throws {
        try await exerciseProjectTask(overlappingReconcile: true)
    }

    func testDirectTaskRetriesNewMethodsWithSameIdentityAndDoesNotRepublishOldBlocks() async throws {
        try await exerciseProjectTask(overlappingReconcile: false, recovery: true)
    }

    func testResumeSurvivesLostChatReceiptWithoutAnotherHostRetry() async throws {
        try await exerciseProjectTask(overlappingReconcile: false, recovery: true, loseReceipt: true)
    }

    func testPreflightAfterResumeNeedsNoNewKeepDecision() async throws {
        try await exerciseProjectTask(overlappingReconcile: false, recovery: true, preflight: .onResume)
    }

    func testIndependentPreflightKeepsWorkResumedByAnEarlierMessage() async throws {
        try await exerciseProjectTask(overlappingReconcile: false, recovery: true, preflight: .later)
    }

    func testNoAutomaticRequeueWithoutANewMethod() async throws {
        try await exerciseProjectTask(overlappingReconcile: false, noAlternative: .first)
    }

    func testGroupTaskStopsWhenEvidenceChangesWithoutANewMethod() async throws {
        try await exerciseProjectTask(overlappingReconcile: false, groupSender: .agent, noAlternative: .afterRetry)
    }

    func testAgentReportedBlockAcceptsASingleManagerAlternativeInBothChats() async throws {
        try await exerciseProjectTask(overlappingReconcile: false, noAlternative: .verified)
        try await exerciseProjectTask(overlappingReconcile: false, groupSender: .agent, noAlternative: .verified)
    }

    func testRepeatedExecutorSuggestionAllowsADifferentManagerMethod() async throws {
        try await exerciseProjectTask(overlappingReconcile: false, noAlternative: .duplicateMethod)
    }

    func testHistoryLookupFailurePreservesReceiptWithoutRetrying() async throws {
        try await exerciseProjectTask(overlappingReconcile: false, noAlternative: .historyAtPublication)
    }

    func testAgentCanReplanWithoutHostGradingButNewInstructionsAndMissingHistoryStillWin() async throws {
        try await exerciseProjectTask(overlappingReconcile: false, noAlternative: .superseded)
        try await exerciseProjectTask(overlappingReconcile: false, noAlternative: .unverified)
        try await exerciseProjectTask(overlappingReconcile: false, noAlternative: .missingHistory)
    }

    func testFirstAttemptWaitsForActualUserInputOrUncertainEffectsWithoutRetrying() async throws {
        for classification in ["user_action_required", "unknown_side_effects_needs_review", "replan_required"] {
            try await exerciseProjectTask(overlappingReconcile: false, waitingFor: classification)
        }
    }

    func testPublishedBlockCannotStartAnotherAttemptFromItsOwnResult() async throws {
        try await exerciseProjectTask(overlappingReconcile: false, waitingFor: "unclassified")
    }

    func testCancellingBlockedTaskReplacesReceiptAndInvalidatesPriorWakeWithoutAnotherRun() async throws {
        try await exerciseProjectTask(overlappingReconcile: false, waitingFor: "replan_required", cancelBlocked: true)
    }

    func testProgressLookupSurvivesStartOnlyActivationAndResumeWithoutCreatingWork() async throws {
        try await exerciseProjectTask(overlappingReconcile: false, checkProgress: true)
        try await exerciseProjectTask(overlappingReconcile: false, checkProgress: true, groupSender: .agent)
    }

    func testTaskResultDeliversTheExactProjectFileInPrivateChat() async throws {
        try await exerciseProjectTask(overlappingReconcile: false, deliverDocument: true)
    }

    func testNamedServerIsBoundAlongsideOnlyTheChosenProject() async throws {
        try await exerciseProjectTask(overlappingReconcile: false, namedServer: true)
    }

    func testFollowUpBindsUsersPreviousServerEvenWhenOriginalDispatchWasMissed() async throws {
        try await exerciseProjectTask(overlappingReconcile: false, namedServer: true, followUp: .sameScope)
    }

    func testFollowUpCannotReachPastAnInterveningProjectChange() async throws {
        try await exerciseProjectTask(overlappingReconcile: false, namedServer: true, followUp: .changedScope)
    }

    func testOrdinaryLocalWorkDoesNotInheritAServer() async throws {
        try await exerciseProjectTask(overlappingReconcile: false, followUp: .sameScope)
    }

    func testGroupProjectTasksUseReceiverGrantsForHumanAndAgentMessages() async throws {
        try await exerciseProjectTask(overlappingReconcile: false, groupSender: .human)
        try await exerciseProjectTask(overlappingReconcile: false, groupSender: .agent)
    }

    func testCancellationDuringProgressReadCannotRepublishRunningOrProgress() async throws {
        try await exerciseProjectTask(overlappingReconcile: false, cancelDuringRead: true)
    }

    func testSwitchProjectAllowsExactCancellationWithoutProjectContentOrRetry() async throws {
        try await exerciseProjectTask(overlappingReconcile: false, switchProject: true)
        try await exerciseProjectTask(overlappingReconcile: false, groupSender: .agent, switchProject: true)
        try await exerciseProjectTask(overlappingReconcile: false, groupSender: .human, switchProject: true)
    }

    private func verifyIndependentSend(
        _ resumed: LocalAgentCommunicationToolDisclosure, store: PostgresAgentGroupChatStore,
        context: LocalAgentChatRunContext, host: DirectTaskHostStub
    ) async throws {
        let send = LocalAgentChatToolProvider.sendMessageToolName
        let readsBefore = await host.graphReads
        let empty = try await resumed.execute(.init(id: "empty", name: send, arguments: "{}"))
        XCTAssertTrue(empty.isError)
        // The submission is still true after ready -> running. A command or a
        // measurement name is not a claim about the current queue position.
        let text = "已提交只读测试，先执行 echo START，再查询运行时间、磁盘和内存。"
        let confirmation = AgentToolCall(id: "ack", name: send, arguments: #"{"content":"\#(text)"}"#)
        for _ in 0..<2 {
            let answer = try await resumed.execute(confirmation)
            XCTAssertFalse(answer.isError, answer.content)
        }
        let posted = try await store.listMessages(ownerUserID: "alice", roomID: context.roomID)
        XCTAssertEqual(posted.filter { $0.senderID == context.agentID }.map(\.content), [text])
        let readsAfter = await host.graphReads
        XCTAssertEqual(readsAfter, readsBefore, "Sending or replaying a message must not query task graphs")
    }

    private enum FollowUp { case sameScope, changedScope }

    private func exerciseProjectTask(
        overlappingReconcile: Bool, recovery: Bool = false, waitingFor: String? = nil,
        checkProgress: Bool = false, cancelBlocked: Bool = false, namedServer: Bool = false,
        followUp: FollowUp? = nil, deliverDocument: Bool = false, checkPause: Bool = false,
        groupSender: ProjectAgentMessageSenderKind? = nil, cancelDuringRead: Bool = false,
        switchProject: Bool = false, noAlternative: BlockedAttempt? = nil, preflight: PreflightTurn? = nil,
        loseReceipt: Bool = false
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
        let room: ProjectAgentRoom
        var sender = "alice"
        if let groupSender {
            let peer = try await store.createAgent(ownerUserID: "alice", draft: .init(
                name: "Peer", rolePrompt: "Report", modelConfigID: "model"
            ))
            room = try await store.createGroupChat(ownerUserID: "alice", name: "Group", agentIDs: [profile.id, peer.id])
            XCTAssertNil(room.projectManagerAgentID)
            if groupSender == .agent { sender = peer.id }
        } else {
            room = try await store.openHumanAgentDirect(ownerUserID: "alice", agentID: profile.id)
        }
        let original = "请帮我查一下stage服务器上的 Beta"
        if let followUp {
            func previous(_ text: String, _ scope: [ProjectAgentMessageProject]) async throws {
                let post = try await store.postMessage(ownerUserID: "alice", roomID: room.id, draft: .init(
                    senderKind: .human, senderID: "alice", content: text, selectedProjects: scope
                ))
                let next = try await store.claimNextDelivery(ownerUserID: "alice", agentID: profile.id, nowUnixMs: 50)
                let delivery = try XCTUnwrap(next)
                _ = try await store.completeManagerCycleDelivery(ownerUserID: "alice", deliveryID: delivery.id,
                    agentID: profile.id, readThroughMessageIDsByRoom: [room.id: post.message.id], nowUnixMs: 60)
            }
            try await previous(original, selected.reversed())
            try await previous("再看一次", followUp == .changedScope ? [selected[1]] : selected)
            if namedServer {
                // Follow-ups can span multiple database pages. Switching away and back
                // still ends the chain, even at the boundary of a page.
                for i in 0..<24 { try await previous("查看进度 \(i)", selected) }
            }
        }
        let remoteMessage = followUp == nil ? original : "重新在看看呢"
        let posted = try await store.postMessage(ownerUserID: "alice", roomID: room.id, draft: .init(
            senderKind: groupSender ?? .human, senderID: sender, content: namedServer ? remoteMessage : "Verify Beta and tell me the result",
            mentionedAgentIDs: groupSender == nil ? [] : [profile.id], selectedProjects: selected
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

        let host = DirectTaskHostStub(projectID: selected[1].id, readOnly: groupSender != nil)
        let workspace = NativeLocalAgentWorkspaceService(host: host)
        let conversations = NativeLocalAgentProjectConversationService(host: host, workspace: workspace)
        await conversations.configure(ownerUserID: "alice")
        let taskService = NativeLocalAgentDirectProjectTasks(
            host: host, conversations: conversations, projects: projects, groupChat: service,
            connector: waitingFor == "user_action_required" ? connector : nil, wakeWorker: {}
        )
        let skills = ProductToolSkillSession()
        let tools = LocalAgentDirectProjectTools(
            context: context, projectsService: projects, connector: connector, productSkills: skills, groupStore: store
        )
        let control = LocalAgentTaskTools(context: context, connector: connector, productSkills: skills, taskService: taskService,
                                          computerFileGrant: profile.draft.permissionIDs.contains(LocalAgentPermission.computerFileReadWrite))
        let registry = try await AgentToolProviderRegistry(providers: [tools, control])
        let privateTask = try XCTUnwrap(registry.definitions.first { $0.name == LocalAgentTaskTools.startTaskName })
        XCTAssertEqual(privateTask.skillBindingID, ProductToolSkillBindingID.agentTasks)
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
        let rejected = try await registry.execute(.init(id: "outside-task", name: LocalAgentTaskTools.startTaskName,
            arguments: #"{"project_slot":3,"title":"Verify another project","objective":"Verify another project","capabilities":["project_read"]}"#))
        XCTAssertTrue(rejected.isError)
        let schema = try XCTUnwrap(JSONSerialization.jsonObject(with: privateTask.schema) as? [String: Any])
        let properties = try XCTUnwrap(schema["properties"] as? [String: [String: Any]])
        XCTAssertEqual(properties["project_slot"]?["maximum"] as? Int, selected.count)
        XCTAssertEqual((schema["required"] as? [String])?.contains("project_slot"), true)
        XCTAssertEqual(properties["compose_read_slots"] != nil, groupSender == nil)
        XCTAssertEqual(properties["file_scope"] != nil, groupSender == nil)
        if groupSender != nil {
            let elevated = try await control.execute(.init(id: "outside-machine", name: privateTask.name,
                arguments: #"{"project_slot":2,"title":"Other","objective":"Other","file_scope":"computer"}"#))
            XCTAssertTrue(elevated.isError)
        }
        let bypass = try await control.execute(.init(id: "outside-direct", name: privateTask.name,
            arguments: #"{"project_slot":3,"title":"Wrong","objective":"Wrong"}"#))
        XCTAssertTrue(bypass.isError && bypass.content.contains("项目编号不在本轮选择范围内"))
        let missing = try await registry.execute(.init(id: "ambiguous", name: privateTask.name,
            arguments: #"{"title":"Wrong","objective":"Wrong"}"#))
        XCTAssertTrue(missing.isError)
        var call = AgentToolCall(id: "delegate", name: LocalAgentTaskTools.startTaskName,
            arguments: #"{"project_slot":2,"title":"Verify Beta","objective":"Verify Beta","suggested_method":"try the existing script","capabilities":["project_read"]}"#)
        if checkProgress {
            call.arguments = #"{"environment":"18362","acceptance_criteria":["Order received","Inventory updated"],"# + call.arguments.dropFirst()
            if context.messageTools.contains(.terminal) {
                try FileManager.default.createDirectory(at: root.appendingPathComponent("Beta/candidate"), withIntermediateDirectories: false)
                call.arguments = #"{"terminal_directory":"candidate","# + call.arguments.dropFirst()
            } else {
                XCTAssertNil(properties["terminal_directory"])
            }
        }
        if namedServer {
            func withField(_ key: String, _ value: String) -> AgentToolCall {
                .init(id: "remote", name: call.name, arguments: "{\"" + key + "\":\"" + value + "\"," + call.arguments.dropFirst())
            }
            for attempt in [withField("remote_connection_id", "saved-server"), withField("remote_target", "stage.invalid")] {
                let rejected = try await registry.execute(attempt)
                XCTAssertTrue(rejected.isError)
            }
            let remoteCall = followUp == nil ? withField("remote_target", "stage") :
                AgentToolCall(id: "same-server", name: call.name,
                              arguments: "{\"reuse_remote_target\":true," + call.arguments.dropFirst())
            let sent = try await registry.execute(remoteCall)
            if followUp == .changedScope {
                XCTAssertTrue(sent.isError)
                let creates = await host.creates
                XCTAssertEqual(creates, 0)
                return
            }
            XCTAssertFalse(sent.isError, sent.content)
            XCTAssertFalse(sent.content.contains("saved-server"))
            let requests = try await store.pendingDirectTasks(ownerUserID: "alice")
            let saved = try XCTUnwrap(requests.first?.request)
            XCTAssertEqual(requests.count, 1)
            XCTAssertEqual(saved.project, selected[1])
            XCTAssertEqual(saved.remoteTarget, DirectTaskRemoteTarget(id: "saved-server", version: 7))
            XCTAssertEqual(saved.computerFileReadWrite, false)
            XCTAssertEqual(saved.input?["remote_connection_id"], .string("saved-server"))
            XCTAssertEqual(saved.input?["source_user_message"], .string(remoteMessage))
            XCTAssertEqual(saved.input?["source_sender_kind"], .string("human"))
            _ = try await registry.execute(remoteCall)
            let creates = await host.creates
            XCTAssertEqual(creates, 1)
            return
        }
        var submission = call
        if followUp != nil {
            submission.arguments = #"{"project_slot":2,"title":"Verify Beta","objective":"Verify Beta","suggested_method":"try the existing script"}"#
        }
        let submitted: AgentToolOutcome
        if checkProgress {
            let chat = try await LocalAgentRelayMCPServer(service: service).connect(
                context: context, progressiveCommunication: true, productSkillSession: skills
            )
            let scoped = try await AgentToolProviderRegistry(providers: [chat, tools, control])
            let session = try await LocalAgentCommunicationToolDisclosure(
                registry: scoped, chat: chat, saved: XCTUnwrap(checkpoint.toolVisibility)
            )
            _ = try await session.restore()
            _ = try await session.execute(.init(id: "delegate-open", name: "agent_skill_activate",
                arguments: #"{"skill_ref":"product-skill:chatos-direct-tasks","tool_names":["agent_project_start_task"]}"#))
            submitted = try await session.execute(submission)
        } else {
            submitted = try await registry.execute(submission)
        }
        XCTAssertFalse(submitted.isError, submitted.content)
        let facts = try JSONDecoder().decode([String: LocalAgentJSONValue].self, from: Data(submitted.content.utf8))
        XCTAssertEqual(facts["project_slot"], .number(2))
        XCTAssertEqual(facts["project"], .string("Beta"))
        if checkProgress {
            let created = try await store.directTaskRequest(ownerUserID: "alice", graphID: directTaskReference(submitted.content))
            XCTAssertEqual(created?.terminalDirectory, context.messageTools.contains(.terminal) ? "candidate" : nil)
        }
        if let noAlternative {
            try await exerciseBlockedAttempt(noAlternative, host: host, service: taskService, store: store,
                                             context: context, graphID: directTaskReference(submitted.content))
            return
        }
        if switchProject {
            let taskRef = try directTaskReference(submitted.content)
            let newSelection = groupSender == .agent ? [] : [selected[0]]
            try await checkTaskControlAfterSwitch(context, service: taskService, connector: connector,
                store: store, taskRef: taskRef, sender: sender, selection: newSelection)
            return
        }
        if checkProgress, groupSender != nil {
            let chat = try await LocalAgentRelayMCPServer(service: service).connect(
                context: context, progressiveCommunication: true, productSkillSession: skills
            )
            let scoped = try await AgentToolProviderRegistry(providers: [chat, tools, control])
            let saved = try XCTUnwrap(submitted.toolVisibility)
            let resumed = try await LocalAgentCommunicationToolDisclosure(registry: scoped, chat: chat, saved: saved)
            _ = try await resumed.restore()
            await host.startRunning()
            try await verifyIndependentSend(resumed, store: store, context: context, host: host)
            let created = await host.creates
            XCTAssertEqual(created, 1)
            return
        }
        if groupSender != nil {
            let ref = try directTaskReference(submitted.content)
            let request = try await store.directTaskRequest(ownerUserID: "alice", graphID: ref)
            guard case let .object(options)? = request?.input?["tool_options"] else { return XCTFail("Missing scope") }
            guard case let .object(identity)? = request?.input?["agent_identity"] else { return XCTFail("Missing identity") }
            XCTAssertEqual(identity["agent_id"], .string(context.agentID))
            XCTAssertEqual(identity["group_memory_id"], .string(try XCTUnwrap(context.groupMemoryPartition)))
            XCTAssertNotNil(request?.work)
            XCTAssertEqual(options["enabled_builtin_kinds"], .array([.string("CodeMaintainerRead")]))
            let elevated = try await registry.execute(.init(id: "elevated", name: LocalAgentTaskTools.startTaskName,
                arguments: #"{"project_slot":2,"title":"Other","objective":"Other","capabilities":["terminal"]}"#))
            XCTAssertTrue(elevated.isError)
            let list = try await registry.execute(.init(id: "list", name: LocalAgentTaskTools.getTaskName, arguments: "{}"))
            XCTAssertTrue(list.content.contains(ref), list.content)
            let status = try await registry.execute(.init(id: "status", name: LocalAgentTaskTools.getTaskName,
                arguments: #"{"task_ref":"\#(ref)"}"#))
            XCTAssertTrue(status.content.contains("ready"), status.content)
            await host.finish()
            try await taskService.drain(ownerUserID: "alice")
            let wake = try await claimResult(context, store: store)
            let notice = try await store.directTaskResult(wake)
            XCTAssertEqual(notice?.taskRef, ref)
            XCTAssertEqual(wake.roomID, room.id)
            let wakeSkills = ProductToolSkillSession()
            let chat = try await LocalAgentRelayMCPServer(service: service).connect(
                context: wake, progressiveCommunication: true, productSkillSession: wakeSkills
            )
            let manager = LocalAgentTaskTools(context: wake, connector: connector, productSkills: wakeSkills,
                                              taskService: taskService)
            let scoped = try await AgentToolProviderRegistry(providers: [chat, manager])
            let session = try await LocalAgentCommunicationToolDisclosure(
                registry: scoped, chat: chat, saved: .init(names: LocalAgentCommunicationToolDisclosure.coreNames)
            )
            let initial = try await session.restore()
            XCTAssertFalse(initial.names.contains(LocalAgentTaskTools.startTaskName))
            let done = try await session.execute(.init(id: "get-done", name: LocalAgentTaskTools.getTaskName,
                arguments: #"{"task_ref":"\#(ref)"}"#))
            XCTAssertTrue(done.content.contains(#""retryable":false"#), done.content)
            XCTAssertTrue(done.content.contains(#""follow_up_tool":"agent_project_start_task""#), done.content)
            let visible = try XCTUnwrap(done.toolVisibility)
            XCTAssertTrue(visible.names.contains(LocalAgentTaskTools.startTaskName))
            XCTAssertFalse(visible.names.contains(LocalAgentTaskTools.retryTaskName))
            let beforeNext = await host.creates
            XCTAssertEqual(beforeNext, 1)
            let next = try await taskService.start(context: wake, project: selected[1], call: .init(
                id: "follow-up", name: call.name, arguments: call.arguments.replacingOccurrences(
                    of: #""title":"Verify Beta""#, with: #""title":"Verify Beta report""#)))
            XCTAssertFalse(next.isError, next.content)
            XCTAssertEqual(try directTaskReference(next.content), ref)
            let copies = await host.creates
            XCTAssertEqual(copies, 1)
            // A genuinely different step in the same request is still allowed.
            let independent = try await taskService.start(context: wake, project: selected[1], call: .init(
                id: "different-step", name: call.name, arguments: call.arguments.replacingOccurrences(
                    of: #""objective":"Verify Beta""#, with: #""objective":"Export Beta report""#)))
            XCTAssertFalse(independent.isError, independent.content)
            let blocked = try directTaskReference(independent.content)
            XCTAssertNotEqual(blocked, ref)
            let followUpRequest = try await store.directTaskRequest(ownerUserID: "alice", graphID: blocked)
            XCTAssertEqual(request?.work, followUpRequest?.work)
            XCTAssertEqual(followUpRequest?.input?["agent_identity"], request?.input?["agent_identity"])
            guard case let .object(history)? = followUpRequest?.input?["agent_handoff"] else {
                return XCTFail("Follow-up task lost the completed step")
            }
            XCTAssertEqual(history["status"], .string("succeeded"))
            XCTAssertEqual(history["status_scope"], .string("task_execution"))
            XCTAssertNil(history["agent_handoff"])
            await host.startRunning()
            await host.block("replan_required", nextMethod: nil, currentCheck: true, version: 3)
            try await taskService.drain(ownerUserID: "alice")
            let partial = try await store.directTaskResult(wake)
            XCTAssertEqual(partial?.unresolvedTaskRefs, [blocked])
            let check = try await session.execute(.init(
                id: "inspect-block", name: LocalAgentTaskTools.getTaskName,
                arguments: #"{"task_ref":"\#(blocked)"}"#))
            XCTAssertTrue(check.content.contains(#""requires_replan":true"#), check.content)
            XCTAssertFalse(check.content.contains("follow_up_tool"))
            XCTAssertTrue(try XCTUnwrap(check.toolVisibility).names.contains(LocalAgentTaskTools.retryTaskName))
            let corrected = try await taskService.manage(context: wake, call: .init(
                id: "fix-sibling", name: LocalAgentTaskTools.retryTaskName,
                arguments: #"{"task_ref":"\#(blocked)","version":3,"instruction":"Read the existing XML and validate totals"}"#))
            XCTAssertFalse(corrected.isError, corrected.content)
            let progress = try await store.directTaskResult(wake)
            XCTAssertEqual(progress?.otherPending, 1)
            XCTAssertEqual(progress?.otherUnresolved, 0)
            let total = await host.creates
            XCTAssertEqual(total, 2)
            return
        }
        if followUp != nil {
            let requests = try await store.pendingDirectTasks(ownerUserID: "alice")
            let saved = try XCTUnwrap(requests.first?.request)
            XCTAssertNil(saved.remoteTarget)
            guard case let .object(options)? = saved.input?["tool_options"] else { return XCTFail("Missing tools") }
            XCTAssertEqual(options["enabled_builtin_kinds"], .array([.string("CodeMaintainerRead"), .string("TerminalController")]))
            XCTAssertNil(saved.input?["remote_connection_id"])
            return
        }
        _ = try await registry.execute(call)
        if checkProgress {
            var renamed = call
            renamed.id = "same-work-new-title"
            renamed.arguments = call.arguments.replacingOccurrences(of: #""title":"Verify Beta""#, with: #""title":"Check again""#)
            let same = try await registry.execute(renamed)
            XCTAssertEqual(try directTaskReference(same.content), try directTaskReference(submitted.content))
            for (i, replacement) in ["", #","capabilities":["terminal","project_read"],"file_scope":"project""#].enumerated() {
                var equivalent = call
                equivalent.id = "equivalent-\(i)"
                equivalent.arguments = call.arguments.replacingOccurrences(of: #","capabilities":["project_read"]"#, with: replacement)
                let result = try await registry.execute(equivalent)
                XCTAssertEqual(try directTaskReference(result.content), try directTaskReference(submitted.content))
            }
            let original = try LocalAgentChatToolProvider.arguments(call)
            func identity(_ args: [String: Any], _ project: ProjectAgentMessageProject) throws -> AgentTaskCallIdentity {
                try AgentTaskCallIdentity(context: context, project: project, call: call, arguments: args)
            }
            let key = try identity(original, selected[1])
            XCTAssertNotEqual(try identity(original, selected[0]).signature, key.signature)
            for (field, value) in [
                "objective": "Verify a different flow", "capabilities": ["project_write"],
                "remote_target": "stage", "acceptance_criteria": ["Different criterion"], "file_scope": "computer"
            ] as [String: Any] {
                var changed = original
                changed[field] = value
                XCTAssertNotEqual(try identity(changed, selected[1]).signature, key.signature, field)
            }
            var invalidTitle = renamed
            invalidTitle.id = "invalid-title"
            invalidTitle.arguments = renamed.arguments.replacingOccurrences(of: "Check again", with: "  ")
            let invalidResult = try await registry.execute(invalidTitle)
            XCTAssertTrue(invalidResult.isError)
        }
        let creates = await host.creates
        XCTAssertEqual(creates, 1)
        let queued = try await taskService.activity(ownerUserID: "alice", agentID: profile.id)
        XCTAssertEqual(queued.map(\.sourceMessageID), [posted.message.id])
        XCTAssertEqual(queued.first?.taskStatus, "ready")
        let roomActivity = try await store.directRoomWork(ownerUserID: "alice", roomID: room.id)
        XCTAssertTrue(roomActivity.hasTask)
        let otherAgent = try await taskService.activity(ownerUserID: "alice", agentID: "another-agent")
        XCTAssertTrue(otherAgent.isEmpty)
        await host.startRunning()
        if cancelDuringRead {
            let ref = try directTaskReference(submitted.content)
            let saved = try await store.directTaskRequest(ownerUserID: "alice", graphID: ref)
            let request = try XCTUnwrap(saved)
            let client = NativeLocalAgentTaskClient(host: host)
            await host.onNextGraphRead {
                await host.block("replan_required", review: true, version: 3)
                await host.cancelBlocked(version: 4)
                let cancelled = try await client.graph(ownerUserID: "alice", graphID: ref).tasks[0]
                _ = try await store.publishDirectCancellation(request, task: cancelled)
            }
            for _ in 0..<2 { try await taskService.drain(ownerUserID: "alice") }
            let inbox = try await store.directTaskInbox(context)
            let report = try await store.directTaskReport(
                ownerUserID: "alice", agentID: profile.id, roomID: room.id, graphID: ref)
            XCTAssertEqual(inbox?.first?.status, "cancelled")
            XCTAssertEqual(report.map(\.kind), [.cancelled])
            return
        }
        let running = try await taskService.activity(ownerUserID: "alice", agentID: profile.id)
        XCTAssertEqual(running.first?.id, queued.first?.id)
        XCTAssertEqual(running.first?.runStatus, "waiting_tool_result")
        XCTAssertEqual(running.first?.activity?.detail, "正在执行本地工具")
        XCTAssertEqual(running.first?.activity?.route.runID, "task-run")
        if checkPause {
            try await verifyPauseActivity(store, taskService, host, context: context,
                                          taskID: XCTUnwrap(running.first?.activity?.route.taskID))
            return
        }
        if deliverDocument {
            try await verifyProjectDocument(
                host: host, service: service, tasks: taskService, projects: projects,
                connector: connector, context: context, root: root
            )
            return
        }
        if checkProgress {
            let relay = try await LocalAgentRelayMCPServer(service: service).connect(
                context: context, progressiveCommunication: true, productSkillSession: skills
            )
            let scoped = try await AgentToolProviderRegistry(providers: [relay, tools, control])
            let session = try await LocalAgentCommunicationToolDisclosure(
                registry: scoped, chat: relay, saved: XCTUnwrap(checkpoint.toolVisibility)
            )
            let get = LocalAgentTaskTools.getTaskName
            let receipt = try JSONDecoder().decode([String: LocalAgentJSONValue].self, from: Data(submitted.content.utf8))
            XCTAssertEqual(receipt["status"], .string("ready"))
            XCTAssertEqual(receipt["started"], .bool(false))
            XCTAssertEqual(receipt["attempt_finished"], .bool(false))
            XCTAssertEqual(receipt["environment"], .string("18362"))
            XCTAssertEqual(receipt["acceptance_criteria"], .array([.string("Order received"), .string("Inventory updated")]))
            XCTAssertEqual(receipt["assignment_origin"], .string("agent"))
            XCTAssertEqual(receipt["suggested_method"], .string("try the existing script"))
            XCTAssertEqual(receipt["status_scope"], .string("task_execution"))
            XCTAssertEqual(receipt["title"], .string("Verify Beta"))
            XCTAssertEqual(receipt["objective_preview"], .string("Verify Beta"))
            XCTAssertEqual(receipt["result_delivery"], .string("automatic_wake"))
            XCTAssertEqual(receipt["same_request"], .bool(true))
            XCTAssertTrue(submitted.content.contains("agent_cycle_complete"))
            let directory = await session.directory()
            XCTAssertTrue(directory.contains("product-skill:chatos-direct-tasks"))
            XCTAssertTrue(directory.contains(LocalAgentTaskTools.cancelTaskName))
            XCTAssertFalse(directory.contains("chatos-async-task-orchestration"))
            let initial = try await session.restore()
            XCTAssertTrue(initial.names.contains(get))
            XCTAssertFalse(initial.names.contains(privateTask.name))
            let readOnly = try await session.execute(.init(id: "files", name: "agent_skill_activate",
                arguments: #"{"skill_ref":"product-skill:chatos-project-read","tool_names":["list_dir"]}"#))
            XCTAssertFalse(readOnly.isError, readOnly.content)
            XCTAssertTrue(readOnly.toolVisibility?.names.contains(get) == true)
            let reads = try XCTUnwrap(readOnly.toolVisibility)
            XCTAssertTrue(LocalAgentDirectProjectTools.readToolNames.isSubset(of: reads.names))
            XCTAssertFalse(reads.names.contains(privateTask.name))
            let again = try await session.execute(.init(id: "read", name: "agent_skill_activate",
                arguments: #"{"skill_ref":"product-skill:chatos-project-read","tool_names":["read_file_range"]}"#))
            XCTAssertTrue(again.content.contains("already_open"))
            let opened = try await session.execute(.init(id: "open", name: "agent_skill_activate",
                arguments: #"{"skill_ref":"product-skill:chatos-async-task-orchestration","tool_names":["agent_project_start_task"]}"#))
            // A frozen directory may still point at the prior shared skill.
            XCTAssertTrue(opened.content.contains("agent_cycle_complete"))
            XCTAssertFalse(opened.content.contains("wait_for_task_completion"))
            var saved = try XCTUnwrap(opened.toolVisibility)
            XCTAssertEqual(saved.skillRef, "product-skill:chatos-direct-tasks")
            saved.skillRef = "product-skill:chatos-async-task-orchestration"
            // Resume an older checkpoint that still stored a submission snapshot.
            var legacy = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(saved)) as? [String: Any])
            legacy["pendingTaskStatuses"] = [try directTaskReference(submitted.content): "ready"]
            saved = try JSONDecoder().decode(AgentToolVisibility.self, from: JSONSerialization.data(withJSONObject: legacy))
            XCTAssertTrue(saved.names.contains(privateTask.name))
            XCTAssertTrue(saved.names.contains(LocalAgentTaskTools.cancelTaskName))
            XCTAssertTrue(saved.names.contains(LocalAgentTaskTools.guideTaskName))
            XCTAssertTrue(saved.names.contains(get))
            XCTAssertFalse(saved.names.contains(LocalAgentTaskTools.retryTaskName))
            let resumed = try await LocalAgentCommunicationToolDisclosure(registry: scoped, chat: relay, saved: saved)
            let visible = try await resumed.restore()
            XCTAssertTrue(visible.names.contains(get))
            XCTAssertTrue(LocalAgentDirectProjectTools.readToolNames.isSubset(of: visible.names))
            XCTAssertEqual(visible.skillRef, "product-skill:chatos-direct-tasks")
            let messaging = try await resumed.execute(.init(id: "message", name: "agent_skill_activate",
                arguments: #"{"skill_ref":"product-skill:chatos-collaboration-messaging","tool_names":["chat_document_create"]}"#))
            XCTAssertTrue(messaging.toolVisibility?.names.contains("chat_document_create") == true)
            XCTAssertTrue(messaging.toolVisibility?.names.contains(get) == true)
            XCTAssertTrue(messaging.toolVisibility?.names.contains("list_dir") == true)
            XCTAssertTrue(messaging.toolVisibility?.names.contains(privateTask.name) == true)
            let ref = try XCTUnwrap(running.first?.id)
            try await verifyIndependentSend(resumed, store: store, context: context, host: host)
            let status = try await resumed.execute(.init(id: "progress", name: get,
                arguments: #"{"task_ref":"\#(ref)"}"#))
            XCTAssertFalse(status.isError, status.content)
            XCTAssertTrue(status.content.contains("waiting_tool_result"), status.content)
            let facts = try JSONDecoder().decode([String: LocalAgentJSONValue].self, from: Data(status.content.utf8))
            XCTAssertEqual(facts["task_ref"], receipt["task_ref"])
            XCTAssertEqual(facts["status"], .string("running"))
            XCTAssertEqual(facts["started"], .bool(true))
            XCTAssertEqual(facts["attempt_finished"], .bool(false))
            XCTAssertEqual(facts["acceptance_criteria"], receipt["acceptance_criteria"])
            XCTAssertEqual(facts["environment"], receipt["environment"])
            XCTAssertEqual(facts["result_delivery"], .string("automatic_wake"))
            XCTAssertTrue(status.content.contains("agent_cycle_complete"))
            // A status outage must not prevent an unrelated reply or recreate a graph.
            await host.forgetGraph()
            let lost = try await LocalAgentCommunicationToolDisclosure(registry: scoped, chat: relay, saved: saved)
            _ = try await lost.restore()
            let unknown = try await lost.execute(.init(id: "unavailable", name: LocalAgentChatToolProvider.sendMessageToolName,
                arguments: #"{"content":"The startup log is available."}"#))
            XCTAssertFalse(unknown.isError, unknown.content)
            XCTAssertFalse(unknown.content.contains(ref))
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
            let replay = try await registry.execute(call)
            XCTAssertFalse(replay.isError, replay.content)
            XCTAssertTrue(replay.content.contains("agent_project_get_task"))
            let wake = try await claimResult(context, store: store)
            let stopped = try await store.directRoomWork(ownerUserID: "alice", roomID: room.id)
            XCTAssertFalse(stopped.hasTask)
            let ref = try XCTUnwrap(notices.first?.graphID)
            if cancelBlocked {
                let provider = LocalAgentTaskTools(context: wake, connector: connector, productSkills: skills,
                                                   taskService: taskService)
                try await taskService.verifyTaskResult(wake, store: store)
                _ = try await store.messageToolScope(wake)
                await host.cancelBlocked(version: 4)
                // The local inbox still says blocked until the event arrives.
                let late = try await provider.execute(.init(id: "delayed-event", name: call.name, arguments: call.arguments))
                XCTAssertTrue(late.isError)
                XCTAssertTrue(late.content.contains("回执已失效"), late.content)
                let pending = try await store.pendingDirectTasks(ownerUserID: "alice")
                XCTAssertTrue(pending.isEmpty)
                let event = try JSONDecoder().decode(LocalAgentEventRecord.self, from: Data(
                    #"{"cursor":18,"event_id":"cancel","run_id":"task-run","event_type":"task_cancelled","created_at_unix_ms":5}"#.utf8
                ))
                for _ in 0..<2 { try await taskService.drain(ownerUserID: "alice", events: [event]) }
                let inbox = try await store.directTaskInbox(context)
                XCTAssertEqual(inbox?.first?.taskRef, ref)
                XCTAssertEqual(inbox?.first?.status, "cancelled")
                let stale = try await store.directTaskResult(wake)
                XCTAssertNil(stale)
                let cancelled = try await store.listMessages(ownerUserID: "alice", roomID: room.id)
                    .compactMap(DirectTaskNotice.init).filter { $0.kind == .cancelled }
                XCTAssertEqual(cancelled.count, 1)
                XCTAssertEqual(cancelled.first?.text, "已从宠物面板取消")
                XCTAssertEqual(cancelled.first?.createdAtUnixMs, try XCTUnwrap(notices.first).createdAtUnixMs + 1)
                // Simulate the receipt produced by an older client at restart.
                let old = try XCTUnwrap(cancelled.first)
                try await store.execute("""
                    UPDATE project_agent_messages SET created_at_unix_ms = ?, content = ? WHERE id = ?
                    """, [.integer(old.createdAtUnixMs + 600_000), .text("**\(old.title) · 已取消**"), .text(old.id)])
                try await taskService.drain(ownerUserID: "alice", reconcileFinished: true)
                let repaired = try await store.listMessages(ownerUserID: "alice", roomID: room.id)
                    .compactMap(DirectTaskNotice.init).filter { $0.kind == .cancelled }
                XCTAssertEqual(repaired, cancelled)
                do {
                    _ = try await store.messageToolScope(wake)
                    XCTFail("A cancelled result cannot authorize a plugin")
                } catch AgentGroupChatError.permissionDenied {}
                let invalid = try await provider.execute(.init(id: "stale", name: call.name, arguments: call.arguments))
                XCTAssertTrue(invalid.isError)
                XCTAssertTrue(invalid.content.contains("回执已失效"), invalid.content)
                let creates = await host.creates
                XCTAssertEqual(creates, 1)
                return
            }
            let retry = AgentToolCall(
                id: "retry", name: LocalAgentTaskTools.retryTaskName,
                arguments: #"{"task_ref":"\#(ref)","version":3,"instruction":"inspect local output"}"#
            )
            let resumed = try await taskService.manage(context: wake, call: retry)
            XCTAssertTrue(resumed.isError, resumed.content)
            if waitingFor == "unclassified" || userInput {
                let clone = try await taskService.start(context: wake, project: selected[1], call: .init(
                    id: "clone", name: call.name, arguments: call.arguments
                ))
                XCTAssertTrue(clone.isError, clone.content)
                let current = try await store.directTaskResult(wake)
                XCTAssertEqual(current?.taskRef, ref)
                let instructions = await host.retries
                XCTAssertTrue(instructions.isEmpty)
                let count = await host.creates
                XCTAssertEqual(count, 1)
                if userInput { XCTAssertEqual(notices.first?.stateHint, .userInput) }
            } else {
                XCTAssertEqual(notices.first?.stateHint, .review)
                let archive = try await store.directTaskArchive(ownerUserID: "alice", agentID: profile.id)
                let refreshed = try await taskService.refreshBlockedActivities(archive, owner: "alice", agent: profile.id)
                let target = try XCTUnwrap(refreshed.first { $0.id == ref })
                XCTAssertTrue(target.canCancel)
                try await taskService.cancelActivity(ownerUserID: "alice", agentID: profile.id, activity: target)
                let history = try await store.directTaskReport(ownerUserID: "alice", agentID: profile.id,
                                                               roomID: room.id, graphID: ref)
                XCTAssertTrue(history.contains { $0.kind == .blocked })
                XCTAssertEqual(history.last?.kind, .cancelled)
                let oldResult = try await store.directTaskResult(wake)
                XCTAssertNil(oldResult)
            }
            return
        }
        if recovery {
            try await exerciseRecovery(host: host, service: taskService, store: store,
                                       context: context, registry: registry, graphID: XCTUnwrap(queued.first?.id),
                                       preflight: preflight, loseReceipt: loseReceipt)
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
        XCTAssertEqual(afterRestart.first?.activity?.kind, .succeeded)
        try await verifyActivityBatchSizes(store, recovered, host, agent: profile.id)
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
        XCTAssertTrue(result.content.contains(" · 执行已结束**"))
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
        try await recovered.drain(ownerUserID: "alice", changedRunIDs: ["task-run"])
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
                let realCall = AgentToolCall(id: "live-delegate", name: call.name,
                    arguments: call.arguments.replacingOccurrences(of: "Verify Beta", with: "Inspect Beta in live host"))
                let outcome = try await live.start(context: context, project: selected[1], call: realCall)
                XCTAssertFalse(outcome.isError)
                let id = try directTaskReference(outcome.content)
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
                try await verifyVoiceGroup(service: service, projects: selected, live: live)

                let alphaCall = AgentToolCall(id: "live-delegate-alpha", name: call.name, arguments:
                    #"{"project_slot":1,"compose_read_slots":[2],"title":"Verify Alpha","objective":"Verify Alpha","capabilities":["project_read"]}"#)
                let betaCall = AgentToolCall(id: "live-read-beta", name: call.name,
                    arguments: #"{"project_slot":2,"title":"Read Beta files","objective":"Read Beta files","file_scope":"computer","capabilities":["project_read"]}"#)
                var tasks: [(String, LocalAgentTaskRecord)] = []
                for (index, verificationCall) in [alphaCall, betaCall].enumerated() {
                    let receipt = try await live.start(context: context, project: selected[index], call: verificationCall)
                    XCTAssertFalse(receipt.isError)
                    let graphID = try directTaskReference(receipt.content)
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
                    let previousLaunches = try await client.legacyTerminalLaunches(owner: "alice", run: runID)
                    XCTAssertTrue(previousLaunches.isEmpty)
                    let scope = try await NativeLocalAgentProjectContextResolver(
                        host: realHost, projects: projects, connector: connector, groupChat: service
                    ).resolve(ownerUserID: "alice", runID: runID)
                    XCTAssertEqual(scope.directFileScope, projectName == "Beta" ? .computer : .workspace)
                    XCTAssertEqual(scope.toolScope?.terminalScope, AgentTerminalScope(
                        owner: "alice", room: room.id, agent: profile.id, project: scope.projectID
                    ))
                    XCTAssertEqual(scope.composeReadRoots.count, projectName == "Alpha" ? 1 : 0)
                    if projectName == "Alpha" {
                        XCTAssertTrue(try XCTUnwrap(scope.composeReadRoots.first).hasSuffix("/Beta"))
                    }
                    try await verifyPrivateTaskTools(runID: runID, projectName: projectName, executor: executor)
                    if projectName == "Beta" {
                        _ = try await store.updateAgentProfile(ownerUserID: "alice", agentID: profile.id, draft: .init(name: "Tester", rolePrompt: "Inspect", modelConfigID: "model"))
                        let revoked = try await NativeLocalAgentProjectContextResolver(
                            host: realHost, projects: projects, connector: connector, groupChat: service
                        ).resolve(ownerUserID: "alice", runID: runID)
                        XCTAssertEqual(revoked.directFileScope, .workspace)
                    }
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
        try await live.drain(ownerUserID: "alice")
        let progress = try await session.progress(delivery)
        let first = try XCTUnwrap(progress.attempts.first)
        do {
            _ = try await session.withdrawForRevision(delivery, expected: [first.graph: first.version + 1], projectSlot: 2)
            XCTFail("A stale version replaced a newer task")
        } catch AgentGroupChatError.conflict {}
        do {
            _ = try await session.withdrawForRevision(delivery, expected: [first.graph: first.version], projectSlot: 1)
            XCTFail("A revised instruction crossed project scopes")
        } catch AgentGroupChatError.conflict {}
        let proof = try await session.withdrawForRevision(delivery, expected: [first.graph: first.version], projectSlot: 2)
        XCTAssertTrue(proof.evidence.contains(first.graph))
        let stopped = try await session.taskStatus(delivery, cancelPending: true, cancelProject: true)
        XCTAssertEqual(stopped, .cancelled)
        try await live.drain(ownerUserID: "alice")
        await session.close()
        var results: [ProjectAgentMessage] = []
        for await message in session.replies { results.append(message) }
        XCTAssertEqual(results.filter { $0.content.contains("已取消") }.count, 1)
        XCTAssertEqual(results.last?.selectedProjects, [projects[1]])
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

extension LocalAgentDirectProjectCommunicationTests {
    func testCancelledRunRequiresCompleteInvocationReceiptsForRevision() throws {
        var check = VoiceOperationEvidence()
        try check.append(type: "tool_invocation_claimed", payload: .object(["invocation_id": .string("a")]))
        XCTAssertThrowsError(try check.summary())
        let result = LocalAgentJSONValue.object(["invocation_id": .string("a"), "status": .string("succeeded"),
                                                 "tool_name": .string("inspect")])
        try check.append(type: "tool_invocation_completed", payload: result)
        XCTAssertThrowsError(try check.summary())
        try check.append(type: "tool_batch_completed", payload: .object(["invocations": .array([result])]))
        XCTAssertTrue(try check.summary().contains("inspect"))
        XCTAssertThrowsError(try check.append(type: "tool_invocation_completed", payload: .object([
            "invocation_id": .string("b"), "status": .string("failed")
        ])))
    }
}

extension LocalAgentDirectProjectCommunicationTests {
    private func verifyVoiceGroup(service: NativeAgentGroupChatService, projects: [ProjectAgentMessageProject],
                                  live: NativeLocalAgentDirectProjectTasks) async throws {
        let store = try await service.store()
        let agent = try await store.createAgent(ownerUserID: "alice", draft: .init(
            name: "Group", rolePrompt: "Inspect", modelConfigID: "model"))
        let room = try await store.openHumanAgentDirect(ownerUserID: "alice", agentID: agent.id)
        let session = LocalAgentVoiceSession(service: service, store: store, profile: agent, room: room.id,
                                             projects: projects, model: DisclosureModel(), policy: .init(), directTasks: live)
        let remote = await live.remoteClient
        let draft = RemoteConnectionDraft(name: "stage", host: "stage.invalid", port: 22,
            username: "fixture", authenticationType: .password, password: nil, privateKeyPath: nil,
            certificatePath: nil, defaultRemotePath: nil, hostKeyPolicy: .strict, localConnectorDeviceID: "test-device",
            localConnectorWorkspaceID: "test-space", jumpEnabled: false, jumpConnectionID: nil, jumpHost: nil,
            jumpPort: nil, jumpUsername: nil, jumpPrivateKeyPath: nil, jumpCertificatePath: nil, jumpPassword: nil)
        let pin = try await remote.create(ownerUserID: "alice", draft: draft)

        func begin(_ text: String, _ reference: String) async throws -> (ProjectAgentDelivery, LocalAgentChatRunContext, ProjectAgentMessage) {
            let post = try await session.submitTask(text, utterance: UUID(), reference: reference, durableReplies: true)
            let claimed = try await store.claimNextDelivery(ownerUserID: "alice", agentID: agent.id, nowUnixMs: 100)
            let delivery = try XCTUnwrap(claimed)
            XCTAssertEqual(delivery.messageID, post.message.id)
            let run = UUID()
            let context = try LocalAgentChatRunContext(ownerUserID: "alice", projectID: room.projectID,
                roomID: room.id, agentID: agent.id, deliveryID: delivery.id, triggerMessageID: post.message.id,
                rootMessageID: post.message.id, runID: run.uuidString.lowercased(), hopCount: 0, selectedProjects: projects)
            var checkpoint = AgentRunCheckpoint(scope: LocalAgentGroupChatRun.runtimeScope(for: context), messages: [])
            checkpoint.id = run
            try await store.saveRun(.init(id: run, context: context, modelConfigID: "model", policy: .init(),
                                          checkpoint: checkpoint, createdAtUnixMs: 100, updatedAtUnixMs: 100))
            return (delivery, context, post.message)
        }

        let (delivery, context, trigger) = try await begin("Check Alpha locally and Beta on stage", "two projects")
        let alpha = AgentToolCall(id: "alpha", name: "agent_project_start_task", arguments:
            #"{"project_slot":1,"title":"Alpha","objective":"Inspect Alpha","capabilities":["project_read"]}"#)
        let beta = AgentToolCall(id: "beta", name: "agent_project_start_task", arguments:
            #"{"project_slot":2,"title":"Beta","objective":"Inspect Beta","remote_target":"stage","capabilities":["project_read"]}"#)
        for (i, call) in [alpha, beta].enumerated() {
            let receipt = try await live.start(context: context, project: projects[i], call: call)
            XCTAssertFalse(receipt.isError, receipt.content)
        }
        _ = try await store.completeManagerCycleDelivery(ownerUserID: "alice", deliveryID: delivery.id,
            agentID: agent.id, readThroughMessageIDsByRoom: [room.id: trigger.id], nowUnixMs: 200)
        try await live.drain(ownerUserID: "alice")
        let progress = try await session.progress(delivery)
        let a = try XCTUnwrap(progress.attempts.first { $0.projectSlot == 1 })
        let b = try XCTUnwrap(progress.attempts.first { $0.projectSlot == 2 })
        XCTAssertEqual(b.remoteLabel, "stage")
        let versions = [a.graph: a.version, b.graph: b.version]
        for targets in [nil, [a.graph, "not-a-task"], [a.graph, a.graph]] as [[String]?] {
            do {
                _ = try await session.withdrawForRevision(delivery, expected: versions, projectSlot: nil, targets: targets)
                XCTFail("Ambiguous or invalid subset was accepted")
            } catch AgentGroupChatError.conflict {}
        }
        var alternative = draft
        alternative.name = "backup"
        alternative.host = "backup.invalid"
        _ = try await remote.create(ownerUserID: "alice", draft: alternative)
        do {
            _ = try await session.withdrawForRevision(delivery, expected: versions, projectSlot: nil,
                targets: [b.graph], correction: "Move from stage to backup")
            XCTFail("The old server must not be reused when a new one is named")
        } catch AgentGroupChatError.conflict {}
        let proof = try await session.withdrawForRevision(delivery, expected: versions, projectSlot: nil,
            targets: [b.graph], correction: "Only check the logs")
        XCTAssertTrue(proof.remaining)
        XCTAssertEqual(proof.cancelled, [b.graph: b.version + 1])
        let client = await live.client
        let active = try await client.graph(ownerUserID: "alice", graphID: a.graph)
        XCTAssertNotEqual(active.tasks[0].status, "cancelled")
        // Exercise both scoped stop and a single revision of multiple attempts.
        let (group, source, root) = try await begin("Inspect both projects, Beta on stage", "group")
        let third = AgentToolCall(id: "third", name: "agent_project_start_task", arguments:
            #"{"project_slot":1,"title":"Docs","objective":"Inspect docs","capabilities":["project_read"]}"#)
        for (project, call) in [(projects[0], alpha), (projects[1], beta), (projects[0], third)] {
            let receipt = try await live.start(context: source, project: project, call: call)
            XCTAssertFalse(receipt.isError, receipt.content)
        }
        _ = try await store.completeManagerCycleDelivery(ownerUserID: "alice", deliveryID: group.id,
            agentID: agent.id, readThroughMessageIDsByRoom: [room.id: root.id], nowUnixMs: 300)
        try await live.drain(ownerUserID: "alice")
        let attempts = try await session.progress(group).attempts
        let docs = try XCTUnwrap(attempts.first { $0.objective == "Inspect docs" })
        let expected = Dictionary(uniqueKeysWithValues: attempts.map { ($0.graph, $0.version) })
        do {
            _ = try await session.stop(group, expected: expected)
            XCTFail("Unscoped stop accepted for a group")
        } catch AgentGroupChatError.conflict {}
        let status = try await session.stop(group, expected: expected, targets: [docs.graph])
        XCTAssertEqual(status, .cancelled)
        try await live.drain(ownerUserID: "alice")
        let stillRunning = try await session.progress(group).attempts.filter { !$0.finished }
        XCTAssertEqual(stillRunning.count, 2)
        XCTAssertFalse(stillRunning.contains { $0.graph == docs.graph })
        let both = try await session.withdrawForRevision(group, expected: expected, projectSlot: nil,
            targets: stillRunning.map(\.graph), correction: "Only check the logs")
        XCTAssertFalse(both.remaining)
        XCTAssertEqual(Set(both.cancelled.keys), Set(stillRunning.map(\.graph)))
        XCTAssertTrue(stillRunning.allSatisfy { both.evidence.contains($0.graph) })

        let reference = try proof.reference("Only check the logs")
        XCTAssertFalse(reference.contains(pin.connectionID))
        let (_, next, user) = try await begin("Only check the logs", reference)
        await session.close()
        let denied = try await live.start(context: next, project: projects[0], call: alpha)
        XCTAssertTrue(denied.isError)
        let escalated = AgentToolCall(id: "expanded", name: "agent_project_start_task", arguments:
            #"{"project_slot":2,"title":"Modify Beta","objective":"Edit Beta","capabilities":["project_write"]}"#)
        let rejected = try await live.start(context: next, project: projects[1], call: escalated)
        XCTAssertTrue(rejected.isError)
        let follow = AgentToolCall(id: "corrected", name: "agent_project_start_task", arguments:
            #"{"project_slot":2,"title":"Beta logs","objective":"Only check the logs","capabilities":["project_read"]}"#)
        let receipt = try await live.start(context: next, project: projects[1], call: follow)
        XCTAssertFalse(receipt.isError, receipt.content)
        let id = try directTaskReference(receipt.content)
        let record = try await store.directTaskRequest(ownerUserID: "alice", graphID: id)
        XCTAssertEqual(record?.remoteTarget, .init(id: pin.connectionID, version: pin.version))
        var changed = draft
        changed.host = "changed.invalid"
        _ = try await remote.update(ownerUserID: "alice", connectionID: pin.connectionID, expectedVersion: pin.version, draft: changed)
        do {
            _ = try await live.voicePredecessor(context: next, trigger: user, project: projects[1], label: nil, requestedKinds: [], store: store)
            XCTFail("A stale connection was reused")
        } catch AgentGroupChatError.permissionDenied {}
    }
}

extension LocalAgentDirectProjectCommunicationTests {
    private func checkTaskControlAfterSwitch(
        _ previous: LocalAgentChatRunContext, service: NativeLocalAgentDirectProjectTasks,
        connector: NativeLocalConnectorService, store: PostgresAgentGroupChatStore,
        taskRef: String, sender: String, selection: [ProjectAgentMessageProject]
    ) async throws {
        let owner = previous.ownerUserID
        _ = try await store.completeManagerCycleDelivery(
            ownerUserID: owner, deliveryID: previous.deliveryID, agentID: previous.agentID,
            readThroughMessageIDsByRoom: [previous.roomID: previous.triggerMessageID], nowUnixMs: 200)
        let post = try await store.postMessage(ownerUserID: owner, roomID: previous.roomID, draft: .init(
            senderKind: sender == owner ? .human : .agent, senderID: sender, content: "Cancel the Beta task",
            mentionedAgentIDs: previous.isGroupChat ? [previous.agentID] : [], selectedProjects: selection))
        let delivery = try await store.claimNextDelivery(ownerUserID: owner, agentID: previous.agentID, nowUnixMs: 300)
        let id = UUID()
        let current = try LocalAgentChatRunContext(ownerUserID: owner, projectID: previous.projectID, roomID: previous.roomID,
            agentID: previous.agentID, deliveryID: XCTUnwrap(delivery).id, triggerMessageID: post.message.id,
            rootMessageID: post.message.rootMessageID, runID: id.uuidString.lowercased(), hopCount: 0, selectedProjects: selection)
        var checkpoint = AgentRunCheckpoint(scope: LocalAgentGroupChatRun.runtimeScope(for: current), messages: [])
        checkpoint.id = id
        checkpoint.toolVisibility = AgentToolVisibility(names: LocalAgentCommunicationToolDisclosure.coreNames)
        try await store.saveRun(.init(id: id, context: current, modelConfigID: "model", policy: .init(),
                                      checkpoint: checkpoint, createdAtUnixMs: 300, updatedAtUnixMs: 300))
        let skills = ProductToolSkillSession()
        let tools = LocalAgentTaskTools(context: current, connector: connector, productSkills: skills, taskService: service)
        let group = await service.groupChat
        let chat = try await LocalAgentRelayMCPServer(service: group).connect(
            context: current, progressiveCommunication: true, productSkillSession: skills)
        let registry = try await AgentToolProviderRegistry(providers: [chat, tools])
        let session = try await LocalAgentCommunicationToolDisclosure(
            registry: registry, chat: chat, saved: XCTUnwrap(checkpoint.toolVisibility))
        let visible = try await session.restore()
        XCTAssertTrue(visible.names.contains(LocalAgentTaskTools.getTaskName))
        let activated = try await session.execute(.init(id: "manage", name: "agent_skill_activate",
            arguments: #"{"skill_ref":"product-skill:chatos-direct-tasks","tool_names":["agent_project_cancel_task"]}"#))
        XCTAssertFalse(activated.isError, activated.content)
        XCTAssertTrue(activated.toolVisibility?.names.contains(LocalAgentTaskTools.cancelTaskName) == true)
        if selection.isEmpty {
            let names = try await tools.definitions().map(\.name)
            XCTAssertEqual(Set(names), [LocalAgentTaskTools.getTaskName, LocalAgentTaskTools.cancelTaskName])
            let start = try await tools.execute(.init(id: "new", name: LocalAgentTaskTools.startTaskName,
                arguments: #"{"title":"New","objective":"New"}"#))
            XCTAssertTrue(start.isError)
        }
        let list = try await session.execute(.init(id: "list", name: LocalAgentTaskTools.getTaskName, arguments: "{}"))
        XCTAssertTrue(list.content.contains(taskRef) && list.content.contains("control_only"), list.content)
        let read = try await tools.execute(.init(id: "get", name: LocalAgentTaskTools.getTaskName,
            arguments: #"{"task_ref":"\#(taskRef)"}"#))
        let facts = try JSONDecoder().decode([String: LocalAgentJSONValue].self, from: Data(read.content.utf8))
        XCTAssertEqual(facts["control_only"], .bool(true))
        XCTAssertEqual(facts["cancellable"], .bool(true))
        XCTAssertEqual(facts["retryable"], .bool(false))
        XCTAssertNil(facts["objective_preview"])
        XCTAssertNil(facts["project_slot"])
        XCTAssertEqual(facts["version"], .number(1))
        let retry = try await tools.execute(.init(id: "retry", name: LocalAgentTaskTools.retryTaskName,
            arguments: #"{"task_ref":"\#(taskRef)","version":1,"instruction":"continue"}"#))
        XCTAssertTrue(retry.isError)
        let guide = try await tools.execute(.init(id: "guide", name: LocalAgentTaskTools.guideTaskName,
            arguments: #"{"task_ref":"\#(taskRef)","version":1,"instruction":"extra evidence"}"#))
        XCTAssertTrue(guide.isError)
        func cancel(_ version: Int) async throws -> AgentToolOutcome {
            try await session.execute(.init(id: "cancel-\(version)", name: LocalAgentTaskTools.cancelTaskName,
                arguments: #"{"task_ref":"\#(taskRef)","version":\#(version)}"#))
        }
        let wrong = try await cancel(2)
        XCTAssertTrue(wrong.isError)
        let cancelled = try await cancel(1)
        XCTAssertFalse(cancelled.isError, cancelled.content)
        XCTAssertTrue(cancelled.content.contains("cancellation_verified"))
        XCTAssertFalse(cancelled.content.contains("objective_preview"))
        let notices = try await store.listMessages(ownerUserID: owner, roomID: current.roomID).compactMap(DirectTaskNotice.init)
        XCTAssertEqual(notices.filter { $0.kind == .cancelled }.map(\.project?.name), ["Beta"])
    }
}
