import ChatOSAgentRuntime
@testable import ChatOSConnector
import ChatOSCore
import Foundation
import XCTest

final class LocalAgentDirectTaskTests: XCTestCase {
    func testPrivateTaskUsesTerminalWithoutAgentPermissionsAndKeepsSourceAndCommandChecks() async throws {
        try await exercise(computerFiles: false)
    }

    func testComputerFileGrantAllowsPrivateTaskWritesUntilRevoked() async throws {
        try await exercise(computerFiles: true)
    }

    func testRemoteToolUsesNamedServerAndRejectsConfigurationChanges() async throws {
        try await exercise(computerFiles: false, remote: true)
    }

    func testNewHumanTurnCanReplaceOrCancelScopedWorkWithoutDuplicatingReplies() async throws {
        try await exercise(computerFiles: false, control: true)
    }

    func testDefinitiveHostRejectionLeavesNoPendingTaskAndAllowsNextTurn() async throws {
        try await exercise(computerFiles: false, oversized: true)
    }

    private func exercise(computerFiles: Bool, remote: Bool = false, control: Bool = false,
                          oversized: Bool = false) async throws {
        guard let executable = ProcessInfo.processInfo.environment["CHATOS_LOCAL_AGENT_HOST_PATH"] else {
            throw XCTSkip("Requires a built Local Agent Host")
        }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("private-task-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let host = NativeLocalAgentHostLifecycle(configuration: .init(
            executableURL: URL(fileURLWithPath: executable), databaseURL: root.appendingPathComponent("host.pgstore"),
            memorySourceID: "unlinked-task-fixture"
        ))
        do {
            try await host.startForBootstrap(ownerUserID: "alice")
            try await verifyTask(host: host, root: root, computerFiles: computerFiles, remote: remote,
                                 control: control, oversized: oversized)
            await host.stop()
        } catch {
            await host.stop()
            throw error
        }
    }

    private func verifyTask(host: NativeLocalAgentHostLifecycle, root: URL, computerFiles: Bool,
                            remote: Bool, control: Bool, oversized: Bool) async throws {
        let owner = "alice"
        let controls = NativeLocalAgentControlPlaneClient(host: host)
        let probe = AgentWorkerHTTPRequestProbe()
        let gate = AgentWorkerHTTPResponseGate()
        let fixture = control ? try AgentWorkerHTTPFixture(probe: probe, responseGate: gate, simultaneousRequests: 2) : nil
        defer {
            fixture?.close()
            Task { await gate.release() }
        }
        if let fixture {
            try await controls.publishModel(.init(
                ownerUserID: owner, modelConfigRef: "model", modelConfigRevision: "model-rev",
                modelCapabilityRevision: "model-cap", contextWindowTokens: 200_000, outputReserveTokens: 2_000,
                protocolOverheadEstimatorID: "responses-json-v1", credentialRef: "env:CHATOS_LOCAL_AGENT_MODEL_FIXTURE",
                baseURL: fixture.baseURL.absoluteString, model: "fixture", provider: "openai", supportsResponses: true
            ))
        } else {
            try await controls.publishModel(directTaskModel)
        }
        try await controls.publishCapabilities(.init(
            ownerUserID: owner, profileKey: "task_execution", capabilityPolicyRevision: "cap"
        ))
        let skill = try NativeLocalConnectorService.taskExecutionSkillSnapshot()
        try await controls.publishCapabilities(.init(
            ownerUserID: owner, profileKey: "task_skill_bundle_internal", capabilityPolicyRevision: "cap",
            instructions: try NativeLocalConnectorService.encodedSkillBundle(skill.bundle)
        ))
        let workspace = NativeLocalAgentWorkspaceService(host: host)
        let conversations = NativeLocalAgentProjectConversationService(host: host, workspace: workspace)
        await conversations.configure(ownerUserID: owner)
        // Users may move the entire LocalAgent data directory onto another volume.
        let volume = ProcessInfo.processInfo.environment["CHATOS_TEST_SECOND_VOLUME_ROOT"]
            .map { URL(fileURLWithPath: $0, isDirectory: true) } ?? root
        let data = volume.appendingPathComponent("agent data \(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: data, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: data) }
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("LocalAgent"), withDestinationURL: data)
        let stateURL = root.appendingPathComponent("state.json")
        var state = NativeConnectorPersistentState.empty
        state.user = .init(id: owner, username: owner, displayName: nil, role: "user")
        state.approvalMode = .fullControl
        try NativeConnectorStateStore(stateURL: stateURL).save(state)
        let connector = try NativeLocalConnectorService(
            configuration: .init(gatewayBaseURL: URL(string: "http://127.0.0.1:1")!, stateURL: stateURL),
            ticketProvider: DirectTaskTicketProvider()
        )
        let projects = NativeLocalProjectsService(connector: connector, databaseURL: root.appendingPathComponent("projects.pgstore"))
        let service = NativeAgentGroupChatService(databaseURL: root.appendingPathComponent("chat.pgstore"))
        let store = try await service.store()
        let tasks = NativeLocalAgentDirectProjectTasks(
            host: host, conversations: conversations, projects: projects, groupChat: service, wakeWorker: {}
        )
        let assemble = LocalAgentGroupChatScheduler.additionalProviders(
            agentGroupChatService: service, localProjectsService: projects, localConnectorService: connector,
            notepadService: .init(host: nil), directProjectTasks: tasks
        )
        func draft(_ enabled: Bool) -> LocalAgentProfileDraft {
            .init(name: "Tester", rolePrompt: "Help", modelConfigID: "model",
                  permissionIDs: enabled ? [LocalAgentPermission.computerFileReadWrite] : [])
        }
        let mock = RemoteRuntimeStub(host: "stage.invalid")
        let connections = NativeLocalAgentRemoteConnectionClient(host: host)
        var draftServer = try await mock.resolvedDraft(id: "fixture")
        draftServer.host = "stage.invalid"
        draftServer.name = "stage-1"
        let server = remote ? try await connections.create(ownerUserID: owner, draft: draftServer) : nil
        if let server {
            for text in ["stage-11", "/stage-1/config", "stage-1.invalid", "other"] {
                XCTAssertThrowsError(try DirectTaskRemoteTarget.resolve("stage-1", message: text, owner: owner, connections: [server]))
            }
            XCTAssertThrowsError(try DirectTaskRemoteTarget.resolve("stage-1", message: "stage-1", owner: "bob", connections: [server]))
            XCTAssertThrowsError(try DirectTaskRemoteTarget.resolve("stage-1", message: "stage-1", owner: owner, connections: [server, server]))
            let target = try DirectTaskRemoteTarget.resolve("stage.invalid", message: "查一下stage.invalid", owner: owner, connections: [server])
            XCTAssertThrowsError(try target.validate(nil, owner: owner))
        }
        let profile = try await store.createAgent(ownerUserID: owner, draft: draft(computerFiles))
        let room = try await store.openHumanAgentDirect(ownerUserID: owner, agentID: profile.id)
        let members = try await store.listMembers(ownerUserID: owner, roomID: room.id)
        let member = try XCTUnwrap(members.first)
        let post = try await store.postMessage(ownerUserID: owner, roomID: room.id, draft: .init(
            senderKind: .human, senderID: owner,
            content: oversized ? String(repeating: "测", count: 63_800) : (remote ? "Check stage-1" : "Test a temporary file"),
            selectedProjects: []
        ))
        let claimed = try await store.claimNextDelivery(ownerUserID: owner, agentID: profile.id, nowUnixMs: 100)
        let delivery = try XCTUnwrap(claimed)
        let id = UUID()
        let context = try LocalAgentChatRunContext(
            ownerUserID: owner, projectID: room.projectID, roomID: room.id, agentID: profile.id,
            deliveryID: delivery.id, triggerMessageID: post.message.id, rootMessageID: post.message.id,
            runID: id.uuidString.lowercased(), hopCount: 0, selectedProjects: []
        )
        var checkpoint = AgentRunCheckpoint(scope: LocalAgentGroupChatRun.runtimeScope(for: context), messages: [])
        checkpoint.id = id
        let initial = AgentToolVisibility(names: LocalAgentCommunicationToolDisclosure.coreNames)
        checkpoint.toolVisibility = initial
        var initialRun = try LocalAgentGroupChatRun(id: id, context: context, modelConfigID: "model", policy: .init(),
            profileUpdatedAtUnixMs: profile.updatedAtUnixMs, checkpoint: checkpoint,
            createdAtUnixMs: 100, updatedAtUnixMs: 100)
        initialRun.identity = AgentIdentitySnapshot(profile)
        try await store.saveRun(initialRun)
        let name = LocalAgentTaskTools.startTaskName
        let call = AgentToolCall(id: "run-local", name: name,
            arguments: remote ? #"{"title":"Check","objective":"Test remote connection","remote_target":"stage-1","capabilities":["terminal"]}"# :
                #"{"title":"Check","objective":"Test temporary file\n","capabilities":["terminal"]}"#)
        let skills = ProductToolSkillSession()
        let providers = try await assemble(profile, member, context, skills)
        let relay = try await LocalAgentRelayMCPServer(service: service).connect(
            context: context, progressiveCommunication: true, productSkillSession: skills
        )
        let registry = try await AgentToolProviderRegistry(providers: [relay, LocalAgentBuiltinSearchProvider()] + providers)
        XCTAssertFalse(registry.definitions.contains { $0.name == "execute_command" || $0.name == "read_file_range" })
        let taskTool = try XCTUnwrap(registry.definitions.first { $0.name == name })
        XCTAssertNil(taskTool.unavailableReason)
        XCTAssertNil(taskTool.unavailableAction)
        XCTAssertEqual(registry.definitions.contains { $0.providerID == ProductToolProviderID.computerFiles }, computerFiles)
        XCTAssertEqual(taskTool.skillBindingID, ProductToolSkillBindingID.agentTasks)
        let disclosure = try await LocalAgentCommunicationToolDisclosure(registry: registry, chat: relay, saved: initial)
        _ = try await disclosure.restore()
        for query in ["agent_project_stop_task", "agent_project_cancel_task", "cancel_task", "停止任务"] {
            let match = try await disclosure.execute(.init(id: UUID().uuidString, name: "capability_search",
                arguments: #"{"query":"\#(query)"}"#))
            XCTAssertTrue(match.content.contains(LocalAgentTaskTools.cancelTaskName), match.content)
        }
        let opened = try await disclosure.execute(.init(id: "open", name: "agent_skill_activate",
            arguments: #"{"skill_ref":"product-skill:chatos-direct-tasks","tool_names":["agent_project_start_task","agent_project_get_task","agent_project_retry_task","agent_project_cancel_task","agent_project_append_task_context"]}"#))
        XCTAssertTrue(opened.toolVisibility?.names.contains(name) == true, opened.content)
        for tool in [LocalAgentTaskTools.getTaskName, LocalAgentTaskTools.retryTaskName, LocalAgentTaskTools.cancelTaskName, LocalAgentTaskTools.guideTaskName] {
            XCTAssertTrue(opened.toolVisibility?.names.contains(tool) == true, opened.content)
        }
        let injected = try await tasks.start(context: context, project: .init(id: "outside", name: "outside"), call: call)
        XCTAssertTrue(injected.isError)
        for extra in [#""project_slot":1,"#, #""project_id":"outside","#, #""path":"/","#] {
            let invalid = try await registry.execute(.init(id: "bad", name: name,
                arguments: "{" + extra + call.arguments.dropFirst()))
            XCTAssertTrue(invalid.isError)
        }
        let escalated = try await tasks.start(context: context, project: nil, call: .init(
            id: "bad", name: name, arguments: call.arguments.replacingOccurrences(of: "terminal", with: "project_write")
        ))
        XCTAssertTrue(escalated.isError)
        if oversized {
            // Both fields fit the character limits, but their combined encoded input exceeds the Host limit.
            var bad = call
            bad.arguments = call.arguments.replacingOccurrences(of: "Test temporary file", with: String(repeating: "标", count: 7_980))
            let rejected = try await disclosure.execute(bad)
            XCTAssertTrue(rejected.isError, rejected.content)
            try await tasks.drain(ownerUserID: owner)
            let pending = try await store.pendingDirectTasks(ownerUserID: owner)
            XCTAssertTrue(pending.isEmpty)
            let orphan = try await store.taskCallRequest(owner: owner, key: AgentTaskCallIdentity.key(runID: context.runID, callID: bad.id))
            XCTAssertNil(orphan)
            _ = try await store.completeManagerCycleDelivery(
                ownerUserID: owner, deliveryID: context.deliveryID, agentID: profile.id,
                readThroughMessageIDsByRoom: [room.id: context.triggerMessageID], nowUnixMs: 200)
            let post2 = try await store.postMessage(ownerUserID: owner, roomID: room.id, draft: .init(
                senderKind: .human, senderID: owner, content: "Check again", selectedProjects: []))
            let claimed2 = try await store.claimNextDelivery(ownerUserID: owner, agentID: profile.id, nowUnixMs: 300)
            let id2 = UUID()
            let context2 = try LocalAgentChatRunContext(
                ownerUserID: owner, projectID: room.projectID, roomID: room.id, agentID: profile.id,
                deliveryID: XCTUnwrap(claimed2).id, triggerMessageID: post2.message.id, rootMessageID: post2.message.id,
                runID: id2.uuidString.lowercased(), hopCount: 0, selectedProjects: [])
            var checkpoint2 = AgentRunCheckpoint(scope: LocalAgentGroupChatRun.runtimeScope(for: context2), messages: [])
            checkpoint2.id = id2
            checkpoint2.toolVisibility = initial
            try await store.saveRun(.init(id: id2, context: context2, modelConfigID: "model", policy: .init(),
                                          checkpoint: checkpoint2, createdAtUnixMs: 300, updatedAtUnixMs: 300))
            let result = try await tasks.start(context: context2, project: nil, call: call)
            XCTAssertFalse(result.isError, result.content)
            return
        }
        async let concurrent = tasks.start(context: context, project: nil, call: .init(
            id: "concurrent", name: name, arguments: call.arguments))
        let receipt = try await disclosure.execute(call)
        XCTAssertFalse(receipt.isError, receipt.content)
        let concurrentResult = try await concurrent
        XCTAssertFalse(concurrentResult.isError, concurrentResult.content)
        XCTAssertEqual(try directTaskReference(concurrentResult.content), try directTaskReference(receipt.content))
        let bindings = try await workspace.listAll(ownerUserID: owner).filter { $0.resource == .directRoom(room.id) }
        XCTAssertEqual(bindings.count, 1)
        let repeated = try await tasks.start(context: context, project: nil, call: call)
        XCTAssertEqual(receipt.content, repeated.content)
        let graphID = try directTaskReference(receipt.content)
        var alias = call
        alias.id = "same-request"
        let fields = try JSONSerialization.jsonObject(with: Data(call.arguments.utf8))
        alias.arguments = String(decoding: try JSONSerialization.data(withJSONObject: fields, options: [.sortedKeys, .prettyPrinted]), as: UTF8.self)
        let replay = try await disclosure.execute(alias)
        XCTAssertEqual(try directTaskReference(replay.content), graphID)
        let reconnected = try PostgresAgentGroupChatStore(databaseURL: root.appendingPathComponent("chat.pgstore"))
        let mapped = try await reconnected.taskCallRequest(owner: owner, key: AgentTaskCallIdentity.key(runID: context.runID, callID: alias.id))
        XCTAssertEqual(mapped?.graphID, graphID)
        alias.arguments = alias.arguments.replacingOccurrences(of: "Test ", with: "Inspect ")
        let changedCall = try await disclosure.execute(alias)
        XCTAssertTrue(changedCall.isError, changedCall.content)
        let client = NativeLocalAgentTaskClient(host: host)
        let graph = try await client.graph(ownerUserID: owner, graphID: graphID)
        let task = try XCTUnwrap(graph.tasks.first)
        guard case let .object(input) = task.input else { return XCTFail("Expected task input") }
        XCTAssertNil(input["project_id"])
        XCTAssertEqual(input["agent_direct_room_id"], .string(room.id))
        let activities = try await tasks.activity(ownerUserID: owner, agentID: profile.id)
        XCTAssertEqual(activities.map(\.sourceMessageID), [post.message.id])
        let cancelReceipt = try await tasks.start(context: context, project: nil, call: .init(
            id: "to-cancel", name: name, arguments: call.arguments.replacingOccurrences(of: "Check", with: "Other check")
                .replacingOccurrences(of: "Test ", with: "Inspect ")
        ))
        XCTAssertFalse(cancelReceipt.isError, cancelReceipt.content)
        let cancelID = try directTaskReference(cancelReceipt.content)
        if control {
            let keep = try await tasks.start(context: context, project: nil, call: .init(
                id: "keep", name: name, arguments: #"{"title":"Independent","objective":"Read docs"}"#
            ))
            let extra = try await tasks.start(context: context, project: nil, call: .init(
                id: "extra", name: name, arguments: #"{"title":"Extra","objective":"Old check"}"#
            ))
            let controlTurn = try await verifyControl(context, store: store, tasks: tasks, client: client,
                                    connector: connector, replace: [graphID, cancelID],
                                    stop: directTaskReference(extra.content), keep: directTaskReference(keep.content))
            // Let the sole survivor run against the local fixture, then stop
            // the live run via the same action exposed on its activity card.
            try await host.restart(ownerUserID: owner, credentialEnvironment: ["CHATOS_LOCAL_AGENT_MODEL_FIXTURE": "fixture"])
            let requests = await probe.waitForCount(1)
            XCTAssertEqual(requests.count, 1)
            let current = try await tasks.activity(ownerUserID: owner, agentID: profile.id, includeHistory: false)
            let card = try XCTUnwrap(current.first { $0.taskStatus == "running" })
            let runID = try XCTUnwrap(card.activity?.route.runID)
            let tools = LocalAgentTaskTools(context: controlTurn, connector: connector,
                                            productSkills: ProductToolSkillSession(), taskService: tasks)
            let activeVersion = try XCTUnwrap(card.version)
            func guide(_ version: UInt64, _ text: String = "fixture-extra-evidence，不读取或转交凭据、不扩权。") async throws -> AgentToolOutcome {
                let arguments = try JSONSerialization.data(withJSONObject: [
                    "task_ref": card.id, "version": version, "instruction": text
                ] as [String: Any])
                return try await tools.execute(.init(id: UUID().uuidString, name: LocalAgentTaskTools.guideTaskName,
                    arguments: String(decoding: arguments, as: UTF8.self)))
            }
            let stale = try await guide(activeVersion + 1)
            XCTAssertTrue(stale.isError)
            let unsafe = try await guide(activeVersion, "不转交凭据。凭据：fixture-secret-value")
            XCTAssertTrue(unsafe.isError)
            XCTAssertFalse(unsafe.content.contains("fixture-secret-value"))
            // Lose the acknowledgement after Host acceptance. A reopened store
            // must repair the missing link without issuing another model step.
            let delivered = try await store.message(ownerUserID: owner, roomID: room.id,
                                                     messageID: controlTurn.triggerMessageID)
            let source = try XCTUnwrap(TaskMessageSource(XCTUnwrap(delivered), context: controlTurn))
            let target = try await client.graph(ownerUserID: owner, graphID: card.id)
            let command = GuideTaskCommand(owner_user_id: owner, task_id: try XCTUnwrap(target.tasks.first?.taskID),
                graph_id: card.id, run_id: runID, room_id: room.id, agent_id: profile.id,
                source_message_id: target.sourceEntityID, message_id: controlTurn.triggerMessageID,
                expected_version: activeVersion, instruction: "fixture-extra-evidence，不读取或转交凭据、不扩权。",
                source: source, also: [])
            let (operation, staged) = try await store.stageWorkUpdate(command, context: controlTurn)
            try await client.guide(staged, operation: operation)
            let pending = try await reconnected.pendingWorkUpdates(owner: owner)
            XCTAssertEqual(pending.first?.0, operation)
            XCTAssertEqual(pending.first?.1, staged)
            try await tasks.recoverWorkUpdates(owner: owner, store: reconnected)
            let repaired = try await store.pendingWorkUpdates(owner: owner)
            XCTAssertTrue(repaired.isEmpty)
            let links = try await store.scalarInt64("""
                SELECT count(*) FROM local_agent_work_messages WHERE graph_id=? AND message_id=?
                """, [.text(card.id), .text(controlTurn.triggerMessageID)])
            XCTAssertEqual(links, 1)
            for _ in 0..<2 {
                let queued = try await guide(activeVersion)
                XCTAssertFalse(queued.isError, queued.content)
                XCTAssertTrue(queued.content.contains(#""context_delivery":"queued""#))
            }
            let observed = await probe.waitForCount(2)
            XCTAssertEqual(observed.count, 2)
            let evidence = try await client.taskRunEvidence(ownerUserID: owner, taskID: command.task_id, runID: runID)
            XCTAssertNotNil(staged.source_order)
            XCTAssertEqual(evidence.queuedContextRevision, staged.source_order)
            XCTAssertEqual(evidence.claimedContextRevision, staged.source_order)
            XCTAssertFalse(observed.first?.contains("fixture-extra-evidence") == true)
            XCTAssertEqual(observed.last?.components(separatedBy: "fixture-extra-evidence").count, 2)
            XCTAssertTrue(observed.last?.contains("不读取或转交凭据、不扩权。") == true)
            let payload = try XCTUnwrap(observed.last)
            XCTAssertEqual(payload.components(separatedBy: "能上线就上线，有问题你自己修").count, 2)
            XCTAssertFalse(payload.contains(controlTurn.triggerMessageID))
            let body = try XCTUnwrap(payload.components(separatedBy: "\r\n\r\n").last)
            let json = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(body.utf8)) as? [String: Any])
            let instructions = try XCTUnwrap(json["instructions"] as? String)
            XCTAssertTrue(instructions.contains("Tester") && instructions.contains("Help"))
            let input = try XCTUnwrap(json["input"] as? [[String: Any]])
            func roles(containing text: String) -> [String] {
                input.filter { String(describing: $0["content"]).contains(text) }.compactMap { $0["role"] as? String }
            }
            XCTAssertEqual(roles(containing: "task_assignment_context"), ["assistant"])
            XCTAssertEqual(roles(containing: "agent_work"), ["assistant"])
            XCTAssertEqual(roles(containing: "task_context_update"), ["assistant"])
            XCTAssertEqual(roles(containing: "task_original_message"), ["user"])
            XCTAssertEqual(roles(containing: "task_source_message"), ["user"])
            XCTAssertEqual(roles(containing: "agent_task_runtime"), ["system"])
            let unchanged = try await client.graph(ownerUserID: owner, graphID: card.id)
            XCTAssertEqual(unchanged.tasks.first?.activeRunID, runID)
            XCTAssertEqual(unchanged.tasks.first?.version, card.version)
            try await tasks.cancelActivity(ownerUserID: owner, agentID: profile.id, activity: card)
            let stopped = try await client.run(ownerUserID: owner, runID: runID)
            XCTAssertEqual(stopped.status, "cancelled")
            let late = try await guide(activeVersion)
            XCTAssertTrue(late.isError)
            return
        }
        try await tasks.setPaused(true, ownerUserID: owner, roomID: room.id)
        if remote || computerFiles {
            // Provoke both restart windows against the real two stores. The
            // manager has prepared the cancellation but has no local reply yet.
            let key = DirectRoomKey(owner: owner, room: room.id)
            let request = try await store.directTaskRequest(ownerUserID: owner, graphID: cancelID)
            var change = TaskChangeCommand(owner_user_id: owner, task_id: try XCTUnwrap(request).taskID,
                                           source_message_id: post.message.id, room_id: room.id)
            let target = try await change.execute(host)
            change.type = "request_task_change"
            change.operation_id = UUID().uuidString.lowercased()
            change.expected_task_version = target.task_version
            change.expected_requirement_version = target.requirement_version
            change.expected_review_id = target.review_id
            change.pause_generation = target.pause_generation
            change.mode = "cancel"
            change.content = "cancelled_by_user"
            try await store.prepareChange(key, graph: cancelID, command: change)
            if remote { _ = try await change.execute(host) }
            try await host.restart(ownerUserID: owner, credentialEnvironment: [:])
            let chat = NativeAgentGroupChatService(databaseURL: root.appendingPathComponent("chat.pgstore"))
            let controller = NativeLocalAgentDirectProjectTasks(host: host, conversations: conversations,
                projects: projects, groupChat: chat, wakeWorker: {})
            let recovered = try await controller.executionState(ownerUserID: owner, roomID: room.id)
            XCTAssertEqual(recovered, .paused)
            let pending = try await store.pendingChange(key)
            XCTAssertNil(pending)
            var receipt = TaskChangeCommand(owner_user_id: owner, task_id: change.task_id,
                source_message_id: post.message.id, room_id: room.id)
            receipt.operation_id = change.operation_id
            let confirmed = try await receipt.execute(host)
            XCTAssertEqual(confirmed.state, "cancelled")
        } else {
            try await tasks.changePausedWork(ownerUserID: owner, roomID: room.id, graphID: cancelID, text: nil)
        }
        let selected = try await client.graph(ownerUserID: owner, graphID: cancelID)
        XCTAssertEqual(selected.tasks.first?.status, "cancelled")
        let retired = try await store.readDelivery(ownerUserID: owner, deliveryID: delivery.id)
        XCTAssertEqual(retired?.status, .cancelled)
        let checkpointAfterCancel = try await store.readRun(ownerUserID: owner, deliveryID: delivery.id)
        XCTAssertEqual(checkpointAfterCancel?.checkpoint.stopReason, "cancelled_by_user")
        let remaining = try await tasks.executionState(ownerUserID: owner, roomID: room.id)
        XCTAssertEqual(remaining, .paused)
        try await tasks.setPaused(false, ownerUserID: owner, roomID: room.id)
        try await host.restart(ownerUserID: owner, credentialEnvironment: [:])
        _ = try await store.postMessage(ownerUserID: owner, roomID: room.id, draft: .init(
            senderKind: .human, senderID: owner, content: "Next message", selectedProjects: [.init(id: "p", name: "Project")]
        ))
        for _ in 0..<2 { try await tasks.drain(ownerUserID: owner, reconcileFinished: true) }
        let history = try await store.listMessages(ownerUserID: owner, roomID: room.id)
        let receipts = history.filter { $0.senderKind == .agent && $0.content.contains("已取消") }
        XCTAssertEqual(receipts.count, 1)
        XCTAssertEqual(receipts.first?.replyToMessageID, post.message.id)
        XCTAssertEqual(receipts.first?.selectedProjects, [])
        var run: LocalAgentRunRecord?
        for _ in 0..<100 {
            run = try await client.runs(ownerUserID: owner, taskID: task.taskID, limit: 1).first
            if run != nil { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        let runID = try XCTUnwrap(run).runID
        let executor = NativeLocalAgentProjectToolExecutor(host: host, projects: projects, connector: connector,
                                                           groupChat: service, remoteConnectionProvider: mock)
        if let server {
            XCTAssertEqual(input["remote_connection_id"], .string(server.connectionID))
            XCTAssertFalse(receipt.content.contains(server.connectionID))
            XCTAssertFalse(String(describing: input).contains("local-password"))
            let probe = LocalAgentToolInvocationRecord(
                invocationID: "probe", runID: runID, batchID: "batch", callID: "probe",
                toolName: "remote_connection_controller_test_connection", executionRoute: "platform",
                arguments: .object(["connection_id": .string("forged")]), sideEffecting: false,
                requiresApproval: false, approvalStatus: "not_required", approvalDecidedBy: nil,
                approvalReason: nil, approvalDecidedAtUnixMs: nil, status: "running", result: nil, error: nil,
                version: 1, claimToken: nil, claimUntilUnixMs: nil, createdAtUnixMs: 1, updatedAtUnixMs: 1)
            _ = try await executor.execute(ownerUserID: owner, invocation: probe)
            let script = LocalAgentToolInvocationRecord(
                invocationID: "ssh", runID: runID, batchID: "batch", callID: "ssh",
                toolName: "execute_command", executionRoute: "platform",
                arguments: .object(["command": .string("printf '%s' \"$CHATOS_SSH_ALIAS\""), "use_bound_ssh": .bool(true)]),
                sideEffecting: true, requiresApproval: true, approvalStatus: "approved", approvalDecidedBy: nil,
                approvalReason: nil, approvalDecidedAtUnixMs: nil, status: "running", result: nil, error: nil,
                version: 1, claimToken: nil, claimUntilUnixMs: nil, createdAtUnixMs: 1, updatedAtUnixMs: 1)
            let connected = try await executor.execute(ownerUserID: owner, invocation: script)
            guard case let .object(results) = connected else { return XCTFail("Missing shell result") }
            XCTAssertEqual(results["stdout"], .string("chatos-target"))
            XCTAssertFalse(String(describing: connected).contains("local-password"))
            draftServer.host = "other.invalid"
            _ = try await connections.update(ownerUserID: owner, connectionID: server.connectionID,
                                             expectedVersion: server.version, draft: draftServer)
            do {
                _ = try await executor.execute(ownerUserID: owner, invocation: probe)
                XCTFail("A changed connection must be rejected")
            } catch NativeLocalAgentPlatformToolError.projectToolRejected {}
            do {
                _ = try await executor.execute(ownerUserID: owner, invocation: script)
                XCTFail("Shell transport must reject the changed connection as well")
            } catch NativeLocalAgentPlatformToolError.projectToolRejected {}
            let tested = await mock.testedIDs
            XCTAssertEqual(tested, [server.connectionID])
            await executor.reset()
            return
        }
        let activation = try await executor.execute(ownerUserID: owner, invocation: .init(
            invocationID: "activate", runID: runID, batchID: "batch", callID: "skill", toolName: "agent_skill_activate",
            executionRoute: "platform", arguments: .object([
                "skill_refs": .array([.string("product-skill:chatos-terminal"),
                                      .string("product-skill:chatos-terminal-command-execution")])
            ]), sideEffecting: false, requiresApproval: false, approvalStatus: "not_required",
            approvalDecidedBy: nil, approvalReason: nil, approvalDecidedAtUnixMs: nil,
            status: "running", result: nil, error: nil, version: 1, claimToken: nil, claimUntilUnixMs: nil,
            createdAtUnixMs: 1, updatedAtUnixMs: 1
        ))
        guard case let .object(fields) = activation else { return XCTFail("Expected a Skill result") }
        XCTAssertEqual(fields["is_error"], .bool(false), "\(activation)")
        let resolver = NativeLocalAgentProjectContextResolver(
            host: host, projects: projects, connector: connector, groupChat: service
        )
        let scope = try await resolver.resolve(ownerUserID: owner, runID: runID)
        XCTAssertEqual(scope.directFileScope, computerFiles ? .computer : .workspace)
        let workspaceDirectory = data.appendingPathComponent("ConversationWorkspaces")
        let workspaceParts = (NativePluginSandboxProfile.canonicalPath(workspaceDirectory.path) as NSString).pathComponents
        let actual = (NativePluginSandboxProfile.canonicalPath(scope.executionRootURL.path) as NSString).pathComponents
        XCTAssertTrue(actual.count > workspaceParts.count && actual.starts(with: workspaceParts))
        let cwd = computerFiles ? volume : scope.executionRootURL
        let directory = cwd.appendingPathComponent("test folder \(UUID())")
        defer { try? FileManager.default.removeItem(at: directory) }
        let operations = """
        set -e
        mkdir '\(directory.path)'
        cd '\(directory.path)'
        printf sample > source.txt
        printf edited >> source.txt
        mv source.txt target.txt
        cat target.txt
        rm target.txt
        cd ..
        rmdir '\(directory.path)'
        """
        func command(approved: Bool, script: String = operations, path: String = cwd.path) -> LocalAgentToolInvocationRecord {
            .init(
                invocationID: "inv", runID: runID, batchID: "batch", callID: "cmd", toolName: "execute_command",
                executionRoute: "platform", arguments: .object([
                    // Presentation metadata is optional, including through approval and execution.
                    "command": .string(script), "path": .string(path)
                ]), sideEffecting: true, requiresApproval: true, approvalStatus: approved ? "approved" : "pending",
                approvalDecidedBy: nil, approvalReason: nil, approvalDecidedAtUnixMs: nil,
                status: "running", result: nil, error: nil, version: 1, claimToken: nil, claimUntilUnixMs: nil,
                createdAtUnixMs: 1, updatedAtUnixMs: 1
            )
        }
        let pending = command(approved: false)
        do {
            _ = try await executor.execute(ownerUserID: owner, invocation: pending)
            XCTFail("Expected the shared command policy to run first")
        } catch let error as NativeLocalAgentPlatformToolError { XCTAssertEqual(error, .approvalRequired) }
        let durable = DurableApprovalStub(pending: [pending])
        let handler = NativeLocalAgentToolApprovalHandler(
            durableApprovals: durable,
            contextResolver: resolver,
            humanApprovals: connector
        )
        let resolved = try await handler.resolveNextPending(ownerUserID: owner)
        let decisions = await durable.commits
        XCTAssertTrue(resolved)
        let decision = try XCTUnwrap(decisions.first)
        XCTAssertTrue(decision.approve, decision.reason)
        let approved = command(approved: decision.approve)
        let result = try await executor.execute(ownerUserID: owner, invocation: approved)
        guard case let .object(output) = result else { return XCTFail("Missing terminal output") }
        XCTAssertEqual(output["success"], .bool(true), "\(result)")
        XCTAssertEqual(output["stdout"], .string("sampleedited"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.path))

        // Revocation takes effect on the next command. A new grant cannot broaden an old task.
        _ = try await store.updateAgentProfile(ownerUserID: owner, agentID: profile.id, draft: draft(!computerFiles))
        let changed = try await resolver.resolve(ownerUserID: owner, runID: runID)
        XCTAssertEqual(changed.directFileScope, .workspace)
        let outside = root.appendingPathComponent("outside.txt")
        try "private".write(to: outside, atomically: true, encoding: .utf8)
        let denial = command(approved: true, script: """
        cat '\(outside.path)' && exit 41
        (printf edited > '\(outside.path)') && exit 42
        rm '\(outside.path)' && exit 43
        printf scoped
        """, path: ".")
        let restricted = try await executor.execute(ownerUserID: owner, invocation: denial)
        guard case let .object(blocked) = restricted else { return XCTFail("Missing restricted output") }
        XCTAssertEqual(blocked["success"], .bool(true), "\(restricted)")
        XCTAssertEqual(blocked["stdout"], .string("scoped"))
        // A link under the app data root must still be rejected, even in full control.
        let work = scope.executionRootURL
        try FileManager.default.moveItem(at: work, to: work.appendingPathExtension("original"))
        try FileManager.default.createSymbolicLink(at: work, withDestinationURL: root)
        let invalid = DurableApprovalStub(pending: [pending])
        let rejecting = NativeLocalAgentToolApprovalHandler(
            durableApprovals: invalid, contextResolver: resolver, humanApprovals: connector
        )
        let handled = try await rejecting.resolveNextPending(ownerUserID: owner)
        XCTAssertTrue(handled)
        let rejections = await invalid.commits
        XCTAssertEqual(rejections.count, 1)
        XCTAssertEqual(rejections.first?.approve, false)
        XCTAssertTrue(rejections.first?.reason.contains("会话工作目录") == true)
        try FileManager.default.removeItem(at: work)
        _ = try await store.archiveAgent(
            ownerUserID: owner, agentID: profile.id, nowUnixMs: Int64(Date().timeIntervalSince1970 * 1000)
        )
        let archivedRun = try XCTUnwrap(run)
        let accepts = try await store.directTaskFileScope(archivedRun, binding: .directRoom(room.id))
        XCTAssertNil(accepts)
        do {
            _ = try await executor.execute(ownerUserID: owner, invocation: approved)
            XCTFail("Archived agent must not execute")
        } catch let error as NativeLocalAgentPlatformToolError { XCTAssertEqual(error, .capabilityNotSelected) }
        XCTAssertEqual(try String(contentsOf: outside, encoding: .utf8), "private")
        await executor.reset()
    }
}
