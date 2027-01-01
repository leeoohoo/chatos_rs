@testable import ChatOSConnector
import ChatOSCore
import Foundation
import XCTest

final class NativeLocalAgentPetActivityServiceTests: XCTestCase {
    func testIgnoredLocalRunStaysHiddenAcrossRefreshAndServiceRestart() async throws {
        let suiteName = "NativeLocalAgentPetActivityServiceTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let host = PetActivityHostStub()
        let service = NativeLocalAgentPetActivityService(
            host: host,
            dismissalDefaultsSuiteName: suiteName
        )
        await service.configure(ownerUserID: "user-1")
        let initialActivities = try await service.fetchOpenActivities()
        let activity = try XCTUnwrap(
            initialActivities.first(where: {
                $0.route.runID == "run-task"
            })
        )

        try await service.apply(.ignored, to: activity)

        let refreshedActivities = try await service.fetchOpenActivities()
        XCTAssertFalse(refreshedActivities.contains(where: {
            $0.id == activity.id
        }))
        let restartedService = NativeLocalAgentPetActivityService(
            host: host,
            dismissalDefaultsSuiteName: suiteName
        )
        await restartedService.configure(ownerUserID: "user-1")
        let restartedActivities = try await restartedService.fetchOpenActivities()
        XCTAssertFalse(restartedActivities.contains(where: {
            $0.id == activity.id
        }))
    }

    func testDismissalIsOwnerAndRunVersionScoped() async throws {
        let suiteName = "NativeLocalAgentPetActivityServiceTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let originalService = NativeLocalAgentPetActivityService(
            host: PetActivityHostStub(terminalRunVersion: 4),
            dismissalDefaultsSuiteName: suiteName
        )
        await originalService.configure(ownerUserID: "user-1")
        let originalActivities = try await originalService.fetchOpenActivities()
        let original = try XCTUnwrap(
            originalActivities.first(where: {
                $0.route.runID == "run-task"
            })
        )
        try await originalService.apply(.ignored, to: original)

        let otherOwnerService = NativeLocalAgentPetActivityService(
            host: PetActivityHostStub(terminalRunVersion: 4),
            dismissalDefaultsSuiteName: suiteName
        )
        await otherOwnerService.configure(ownerUserID: "user-2")
        let otherOwnerActivities = try await otherOwnerService.fetchOpenActivities()
        XCTAssertTrue(otherOwnerActivities.contains(where: {
            $0.route.runID == "run-task"
        }))

        let updatedRunService = NativeLocalAgentPetActivityService(
            host: PetActivityHostStub(terminalRunVersion: 5),
            dismissalDefaultsSuiteName: suiteName
        )
        await updatedRunService.configure(ownerUserID: "user-1")
        let updatedRunActivities = try await updatedRunService.fetchOpenActivities()
        XCTAssertTrue(updatedRunActivities.contains(where: {
            $0.route.runID == "run-task" && $0.activityVersion == "5"
        }))
    }

    func testGatewayErrorIsReadableInPetAndTaskHistoryEvenForTruncatedLegacyJSON() async throws {
        let old = #"status 520 <unknown status code> [provider_request_id=unavailable]: {"error":{"message":"\u003chtml\u003e\n\u003chead\u003e PRIVATE"#
        let retried = "AI 请求失败：上游服务暂不可用，已重试 3 次，最后错误：status 502 Bad Gateway [retry_after_ms=4500] [provider_request_id=a]: <html>PRIVATE"
        let current = "模型服务暂时不可用（HTTP 520）。已自动重试 2 次，仍未收到有效响应。请稍后重试。"
        for (message, code, count) in [(old, "520", ""), (retried, "502", "3"), (current, "520", "2")] {
            let service = NativeLocalAgentPetActivityService(host: PetActivityHostStub(taskError: message))
            await service.configure(ownerUserID: "user-1")
            let activities = try await service.fetchOpenActivities()
            let task = try XCTUnwrap(activities.first { $0.source == .taskExecution })
            let detail = try XCTUnwrap(task.detail)
            XCTAssertEqual(task.kind, .failed)
            XCTAssertEqual(task.route.runID, "run-task")
            XCTAssertEqual(detail, NativeLocalAgentMessageTaskGraphService.executionError(.object(["error": .string(message)])))
            XCTAssertTrue(detail.contains("HTTP \(code)"))
            if !count.isEmpty { XCTAssertTrue(detail.contains(" \(count) ")) }
            for token in ["PRIVATE", "html", "provider_request_id", "unknown status", "retry_after_ms"] {
                XCTAssertFalse(detail.contains(token))
            }
        }
        for (raw, expected) in [
            ("status 503 [retry_after_ms=45000]: insufficient_quota", "额度"),
            ("status 401: authentication_error", "凭证"),
            (#"status 503 Service Unavailable [provider_request_id=abc]: {"error":{"code":"insufficient_quota","message":"PRIVATE"}}"#, "额度"),
        ] {
            let detail = NativeLocalAgentMessageTaskGraphService.taskFailureDetail(raw)
            XCTAssertTrue(detail.contains(expected))
            XCTAssertFalse(detail.contains("PRIVATE"))
            XCTAssertFalse(detail.contains("暂时不可用"))
        }
        for normal in ["build failed", "preflight status 520: local test", "status 5200 [provider_request_id=abc]"] {
            XCTAssertEqual(NativeLocalAgentMessageTaskGraphService.taskFailureDetail(normal), normal)
        }
    }

    func testInterruptedActivityUsesTheSameLocalizedReasonAsTaskDetails() async throws {
        let host = PetActivityHostStub(interruptedTask: true)
        let service = NativeLocalAgentPetActivityService(host: host)
        await service.configure(ownerUserID: "user-1")
        let activities = try await service.fetchOpenActivities()
        let task = try XCTUnwrap(activities.first(where: { $0.source == .taskExecution }))
        XCTAssertEqual(task.kind, .reviewing)
        XCTAssertEqual(task.detail, NSLocalizedString("任务执行意外中断，无法确认当前步骤的结果。请先检查执行记录，再决定是否重试，避免重复操作。", comment: "Interrupted task execution"))
        XCTAssertFalse(try XCTUnwrap(task.detail).contains("Execution was interrupted"))
    }

    func testPetActivityRefreshSkipsRunProjectionNeutralEvents() {
        XCTAssertFalse(NativeLocalAgentPetActivityService.shouldRefresh(forEventTypes: [
            "tool_invocation_claimed",
            "tool_invocation_completed",
        ]))
        XCTAssertTrue(NativeLocalAgentPetActivityService.shouldRefresh(forEventTypes: [
            "task_state_reconciled",
        ]))
        XCTAssertTrue(NativeLocalAgentPetActivityService.shouldRefresh(forEventTypes: [
            "tool_invocation_completed",
            "run_succeeded",
        ]))
        XCTAssertTrue(NativeLocalAgentPetActivityService.shouldRefresh(forEventTypes: [
            "future_run_transition",
        ]))
        XCTAssertTrue(NativeLocalAgentPetActivityService.shouldRefresh(forEventTypes: [
            "task_cancelled",
        ]))
    }

    private func taskActivities(_ attempts: [PetActivityHostStub.Attempt]) async throws -> [PetActivity] {
        let service = NativeLocalAgentPetActivityService(host: PetActivityHostStub(attempts: attempts))
        await service.configure(ownerUserID: "user-1")
        return try await service.fetchOpenActivities().filter { $0.route.taskID == "task-1" }
    }

    func testSuccessfulRunReflectsTaskAcceptanceAndEvidence() async throws {
        let blocked = try await taskActivities([.init(taskStatus: "blocked", report: "blocked")])
        XCTAssertEqual(blocked.map(\.kind), [.blocked])
        XCTAssertEqual(blocked.first?.detail, "Maven dependency unavailable")
        XCTAssertNil(blocked.first?.expiresAt)
        let sensitive = try await taskActivities([.init(taskStatus: "blocked", report: "blocked", evidence: "token=private")])
        XCTAssertEqual(sensitive.map(\.kind), [.blocked])
        XCTAssertNil(sensitive.first?.detail)
        let missing = try await taskActivities([.init(taskStatus: "blocked", report: "succeeded")])
        XCTAssertEqual(missing.map(\.kind), [.blocked])
        let failed = try await taskActivities([.init(taskStatus: "failed")])
        XCTAssertEqual(failed.map(\.kind), [.failed])
        let passed = try await taskActivities([.init(taskStatus: "succeeded", report: "succeeded")])
        XCTAssertEqual(passed.map(\.kind), [.succeeded])
        XCTAssertNotNil(passed.first?.expiresAt)
    }

    func testPetDisplaysAgentQuestionsWithoutGradingSupportingFields() async throws {
        let technical = try await taskActivities([
            .init(report: "blocked", agent: true), .init(id: "old", report: "succeeded")
        ])
        XCTAssertTrue(technical.isEmpty)
        let legacy = try await taskActivities([.init(taskStatus: "blocked", report: "blocked", agent: true,
            classification: "user_action_required", question: "Supply builds and regression reports?")])
        XCTAssertEqual(legacy.map(\.kind), [.waitingForUser])
        XCTAssertEqual(legacy.first?.detail, "Supply builds and regression reports?")
        let standalone = try await taskActivities([.init(taskStatus: "blocked", report: "blocked",
            classification: "user_action_required", question: "Select an account?")])
        XCTAssertEqual(standalone.first?.detail, "Select an account?")
        let decision = try await taskActivities([.init(taskStatus: "blocked", report: "blocked",
            evidence: "Release requires approval", agent: true, classification: "user_action_required",
            question: "Approve release?", action: "authorization")])
        XCTAssertEqual(decision.map(\.kind), [.waitingForUser])
        XCTAssertEqual(decision.first?.route.agentTeamRoomID, "room")
        XCTAssertEqual(decision.first?.detail, "Approve release?")
        let review = try await taskActivities([.init(taskStatus: "blocked", report: "blocked", agent: true,
            classification: "unknown_side_effects_needs_review")])
        XCTAssertEqual(review.map(\.kind), [.reviewing])
        let failed = try await taskActivities([.init(taskStatus: "failed", report: "failed", agent: true)])
        XCTAssertEqual(failed.map(\.kind), [.failed])
    }

    func testRetryDiscardsPreviousAttemptsAndTheirCompletionBanners() async throws {
        let ready = try await taskActivities([.init(taskStatus: "ready")])
        XCTAssertTrue(ready.isEmpty)
        let prior = try await taskActivities([.init(taskStatus: "running", currentID: "next")])
        XCTAssertTrue(prior.isEmpty)
        let current = try await taskActivities([
            .init(id: "prior", taskStatus: "succeeded", currentID: "latest"),
            .init(id: "latest", taskStatus: "succeeded", currentID: "latest"),
        ])
        XCTAssertEqual(current.map(\.route.runID), ["latest"])
    }

    func testOlderHostUsesLatestAgentReportOrPlainRunStatus() async throws {
        let blocked = try await taskActivities([.init(report: "blocked"), .init(id: "old", report: "succeeded")])
        XCTAssertEqual(blocked.map(\.kind), [.blocked])
        let failed = try await taskActivities([.init(report: "failed")])
        XCTAssertEqual(failed.map(\.kind), [.failed])
        let missing = try await taskActivities([.init()])
        XCTAssertEqual(missing.map(\.kind), [.succeeded])
    }

    func testLiveModelPhaseUsesOnlyTheCurrentRunVersion() throws {
        func phase(_ phase: String, version: Int, time: Int) throws -> LocalAgentEventRecord {
            let json = """
                {"cursor":\(time),"event_id":"phase-\(time)","run_id":"task-1",
                 "event_type":"model_transport_phase","created_at_unix_ms":\(time),
                 "payload":{"phase":"\(phase)","run_version":\(version)}}
                """
            return try JSONDecoder().decode(LocalAgentEventRecord.self, from: Data(json.utf8))
        }
        let start = try phase("compaction_started", version: 4, time: 1200)
        let progress = try phase("compaction_progress", version: 4, time: 1300)
        let done = try phase("compaction_received", version: 4, time: 1400)
        let compacting = NativeLocalAgentPetActivityService.modelPhase(events: [progress, start], version: 4)
        XCTAssertEqual(compacting?.detail, "正在压缩对话上下文")
        XCTAssertEqual(LocalAgentTurnProcessMapper.map([start, progress, done]).map(\.title),
                       ["正在压缩对话上下文", "已收到上下文压缩结果，等待模型输出"])
        let headers = try phase("response_headers", version: 4, time: 2000)
        let output = try phase("first_model_output", version: 4, time: 3000)
        let old = try phase("response_terminal", version: 3, time: 1000)
        let connected = NativeLocalAgentPetActivityService.modelPhase(events: [headers, old], version: 4)
        XCTAssertEqual(connected?.detail, "已连接，等待模型响应内容")
        XCTAssertEqual(connected?.since, Date(timeIntervalSince1970: 2))
        let streaming = NativeLocalAgentPetActivityService.modelPhase(events: [output, headers, old], version: 4)
        XCTAssertEqual(streaming?.detail, "正在接收模型输出")
        XCTAssertEqual(streaming?.since, Date(timeIntervalSince1970: 3))
        XCTAssertNil(NativeLocalAgentPetActivityService.modelPhase(events: [old], version: 4))
    }

    func testMapsLocalRunsToPetActivities() async throws {
        let host = PetActivityHostStub()
        let service = NativeLocalAgentPetActivityService(host: host)
        await service.configure(ownerUserID: "user-1")

        let activities = try await service.fetchOpenActivities()

        let chat = try XCTUnwrap(activities.first(where: { $0.source == .chat }))
        XCTAssertEqual(chat.kind, .waitingForUser)
        XCTAssertEqual(chat.route.conversationID, "conversation-1")
        XCTAssertEqual(chat.route.turnID, "turn-1")
        XCTAssertEqual(chat.route.runID, "run-chat")
        XCTAssertEqual(chat.route.promptID, "local-ask:run-chat")
        XCTAssertEqual(chat.title, "等待用户补充部署范围")

        let task = try XCTUnwrap(activities.first(where: { $0.source == .taskExecution }))
        XCTAssertEqual(task.kind, .failed)
        XCTAssertEqual(task.route.taskID, "task-1")
        XCTAssertEqual(task.detail, "build failed")

        let commands = try await host.recordedCommands()
        let terminalCommand = try XCTUnwrap(commands.first(where: {
            $0["scope"] == .string("terminal")
        }))
        guard case let .number(cutoff)? = terminalCommand["updated_after_unix_ms"] else {
            return XCTFail("Expected a terminal Run cutoff")
        }
        XCTAssertGreaterThan(cutoff, 0)
        XCTAssertLessThanOrEqual(cutoff, Double(PetActivityHostStub.now))
    }

    func testSurveyWaitingActivityRoutesToExactSurveyInsteadOfChatPrompt() async throws {
        for taskSurvey in [false, true] {
            let host = PetActivityHostStub(hasSurvey: true, taskSurvey: taskSurvey)
            let service = NativeLocalAgentPetActivityService(host: host)
            await service.configure(ownerUserID: "user-1")
            let activities = try await service.fetchOpenActivities()
            let waiting = try XCTUnwrap(activities.first(where: { $0.kind == .waitingForUser }))
            XCTAssertEqual(waiting.route.requirementSurveyID, "survey-1")
            XCTAssertEqual(waiting.route.projectID, "project-1")
            XCTAssertNil(waiting.route.promptID)
            XCTAssertEqual(waiting.route.taskID, taskSurvey ? "task-survey" : nil)
            XCTAssertEqual(waiting.title, "明确项目目标")
        }
    }

    func testPlanWaitingActivityRoutesToResolvedSurveyConfirmation() async throws {
        let host = PetActivityHostStub(hasSurvey: true, resolvedSurvey: true)
        let service = NativeLocalAgentPetActivityService(host: host)
        await service.configure(ownerUserID: "user-1")

        let activities = try await service.fetchOpenActivities()
        let waiting = try XCTUnwrap(activities.first(where: { $0.kind == .waitingForUser }))

        XCTAssertEqual(waiting.route.requirementSurveyID, "survey-1")
        XCTAssertNil(waiting.route.promptID)
        XCTAssertEqual(waiting.detail, "方案已生成，请审阅当前版本。")
    }

    func testTeamExecutorActivityUsesSpecificTitleAndTeamTodoRoute() async throws {
        let service = NativeLocalAgentPetActivityService(
            host: PetActivityHostStub(includesTeamExecutorRun: true)
        )
        await service.configure(ownerUserID: "user-1")

        let activities = try await service.fetchOpenActivities()
        let activity = try XCTUnwrap(activities.first(where: {
            $0.route.runID == "run-team-todo"
        }))

        XCTAssertEqual(activity.title, "小说创作群 · B古今悬疑策划")
        XCTAssertEqual(activity.route.agentTeamRoomID, "team-room-1")
        XCTAssertEqual(activity.route.agentTodoID, "todo-1")
        XCTAssertNil(activity.route.taskID)
    }

    func testLocalEventStreamUsesHostLongPolling() async throws {
        let host = PetActivityHostStub()
        let service = NativeLocalAgentPetActivityService(host: host)
        await service.configure(ownerUserID: "user-1")
        let stream = await service.petActivityEvents()
        var iterator = stream.makeAsyncIterator()

        let initial = try await iterator.next()
        let changed = try await iterator.next()
        XCTAssertEqual(initial, .reconcile)
        XCTAssertEqual(changed, .reconcile)
        let commands = try await host.recordedCommands()
        XCTAssertEqual(Array(commands.prefix(2)).map { $0["type"] }, [
            .string("get_event_cursor"),
            .string("wait_events"),
        ])
        let command = try XCTUnwrap(commands.dropFirst().first)
        XCTAssertEqual(command["type"], .string("wait_events"))
        XCTAssertEqual(command["owner_user_id"], .string("user-1"))
        XCTAssertEqual(command["after_cursor"], .number(41))
        XCTAssertEqual(command["timeout_ms"], .number(60_000))
        XCTAssertEqual(command["payload_mode"], .string("routing"))
    }
}

private actor PetActivityHostStub: LocalAgentHostClientServicing {
    struct Attempt: Sendable {
        var id = "run-task"
        var taskStatus: String?
        var currentID: String?
        var report: String?
        var evidence = "Maven dependency unavailable"
        var agent = false
        var classification = "replan_required"
        var question: String?
        var action: String?

        func record(_ base: [String: Any]) -> [String: Any] {
            var task = base
            task["run_id"] = id
            task["status"] = "succeeded"
            task["task_status"] = taskStatus
            task["current_task_run_id"] = currentID ?? (taskStatus == nil || taskStatus == "ready" ? nil : id)
            var input: [String: Any] = ["agent_direct_room_id": "room", "acceptance_report_version": 1]
            if agent { input["agent_id"] = "agent" }
            task["input"] = input
            var blocker = ["classification": classification, "evidence": evidence]
            blocker["user_question"] = question
            blocker["user_action_kind"] = action
            task["terminal_outcome"] = report.map { status in
                ["task_acceptance": ["result_status": status, "blocker": blocker] as [String: Any]]
            }
            return task
        }
    }
    private let attempts: [Attempt]?
    private var commands: [Data] = []
    private let hasSurvey: Bool
    private let taskSurvey: Bool
    private let resolvedSurvey: Bool
    private let interruptedTask: Bool
    private let taskError: String
    private let terminalRunVersion: Int
    private let includesTeamExecutorRun: Bool

    init(
        hasSurvey: Bool = false,
        taskSurvey: Bool = false,
        resolvedSurvey: Bool = false,
        interruptedTask: Bool = false,
        taskError: String = "build failed",
        terminalRunVersion: Int = 4,
        includesTeamExecutorRun: Bool = false,
        attempts: [Attempt]? = nil
    ) {
        self.attempts = attempts
        self.hasSurvey = hasSurvey
        self.taskSurvey = taskSurvey
        self.resolvedSurvey = resolvedSurvey
        self.interruptedTask = interruptedTask
        self.taskError = taskError
        self.terminalRunVersion = terminalRunVersion
        self.includesTeamExecutorRun = includesTeamExecutorRun
    }

    func start(ownerUserID: String) async throws {}
    func stop() async {}

    func request(command: Data) async throws -> Data {
        commands.append(command)
        let object = try JSONSerialization.jsonObject(with: command) as? [String: Any]
        let type = object?["type"] as? String
        if type == "list_requirement_surveys" {
            let surveys: [[String: Any]] = hasSurvey ? [[
                "survey_id": "survey-1", "owner_user_id": "user-1",
                "project_resource_id": "project-1", "source_conversation_id": "conversation-1",
                "source_run_id": "run-chat", "source_task_id": taskSurvey ? "task-survey" : NSNull(),
                "title": "明确项目目标", "questions": [],
                "answers": resolvedSurvey ? [:] : NSNull(),
                "status": resolvedSurvey ? "resolved" : "open", "version": 1,
                "created_at_unix_ms": Self.now, "updated_at_unix_ms": Self.now,
                "resolved_at_unix_ms": resolvedSurvey ? Self.now : NSNull(),
            ]] : []
            return try JSONSerialization.data(withJSONObject: ["type": "requirement_surveys", "surveys": surveys])
        }
        if type == "get_requirement_plan" {
            return try JSONSerialization.data(withJSONObject: [
                "type": "requirement_plan",
                "plan": [
                    "plan_id": "requirement-plan:survey-1", "revision": 1,
                    "owner_user_id": "user-1", "project_resource_id": "project-1",
                    "source_conversation_id": "conversation-1",
                    "source_survey_id": "survey-1", "source_run_id": "run-chat",
                    "title": "明确项目目标", "markdown": "## 当前方案",
                    "created_at_unix_ms": Self.now, "confirmed_at_unix_ms": NSNull(),
                ],
            ])
        }
        if type == "get_event_cursor" {
            return try JSONSerialization.data(withJSONObject: [
                "type": "event_cursor",
                "cursor": 41,
            ])
        }
        if type == "wait_events" {
            return try JSONSerialization.data(withJSONObject: [
                "type": "events",
                "events": [[
                    "cursor": 1,
                    "event_id": "event-1",
                    "run_id": "run-chat",
                    "event_type": "run_updated",
                    "created_at_unix_ms": Self.now,
                ]],
                "next_cursor": 42,
            ])
        }

        let scope = object?["scope"] as? String
        var activeRuns: [[String: Any]] = [[
                "run_id": "run-chat",
                "owner_user_id": "user-1",
                "owner_entity_type": taskSurvey ? "task" : "conversation_turn",
                "owner_entity_id": taskSurvey ? "task-survey" : "turn-1",
                "profile_key": taskSurvey ? "task_execution" : "main_chat",
                "capability_policy_revision": "policy-1",
                "input": [
                    taskSurvey ? "source_conversation_id" : "conversation_id": "conversation-1",
                    taskSurvey ? "source_turn_id" : "turn_id": "turn-1",
                    "message": "等待用户补充部署范围\n请确认目标环境。",
                ],
                "status": "waiting_user",
                "version": 3,
                "created_at_unix_ms": Self.now - 1_000,
                "updated_at_unix_ms": Self.now,
            ]]
        if includesTeamExecutorRun {
            activeRuns.append([
                "run_id": "run-team-todo",
                "owner_user_id": "user-1",
                "owner_entity_type": "conversation_turn",
                "owner_entity_id": "team-turn-1",
                "profile_key": "task_execution",
                "capability_policy_revision": "policy-1",
                "input": [
                    "conversation_id": "agent-team-executor-delivery-1",
                    "conversation_title": "小说创作群 · B古今悬疑策划",
                    "todo_id": "todo-1",
                    "agent_execution_context": ["room_id": "team-room-1"],
                    "team_executor_context": ["todo_id": "todo-1"],
                ],
                "status": "model_running",
                "version": 8,
                "created_at_unix_ms": Self.now - 500,
                "updated_at_unix_ms": Self.now,
            ])
        }
        let terminalTask: [String: Any] = [
            "run_id": "run-task",
            "owner_user_id": "user-1",
            "owner_entity_type": "task",
            "owner_entity_id": "task-1",
            "profile_key": "task_execution",
            "capability_policy_revision": "policy-1",
            "input": [:],
            "status": interruptedTask ? "needs_review" : "failed",
            "version": terminalRunVersion,
            "terminal_outcome": interruptedTask
                ? ["reason_code": "execution_interrupted", "error": "Execution was interrupted"]
                : ["error": taskError],
            "created_at_unix_ms": Self.now - 2_000,
            "updated_at_unix_ms": Self.now,
        ]
        let runs = scope == "active" ? activeRuns : attempts?.map { $0.record(terminalTask) } ?? [terminalTask]
        return try JSONSerialization.data(withJSONObject: [
            "type": "runs",
            "page": [
                "runs": runs,
                "next_before_updated_at_unix_ms": NSNull(),
                "next_before_run_id": NSNull(),
            ],
        ])
    }

    func recordedCommands() throws -> [[String: LocalAgentJSONValue]] {
        try commands.map { data in
            let value = try JSONDecoder().decode(LocalAgentJSONValue.self, from: data)
            guard case let .object(object) = value else {
                throw CocoaError(.fileReadCorruptFile)
            }
            return object
        }
    }

    fileprivate static let now = Int64(Date().timeIntervalSince1970 * 1_000)
}
