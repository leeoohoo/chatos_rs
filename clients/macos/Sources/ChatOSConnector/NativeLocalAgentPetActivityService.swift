import ChatOSCore
import Foundation

public actor NativeLocalAgentPetActivityService: PetActivityStreaming {
    private let client: NativeLocalAgentRuntimeClient
    private let taskClient: NativeLocalAgentTaskClient
    private let eventHub: NativeLocalAgentEventHub
    private let surveyClient: NativeLocalAgentRequirementSurveyClient
    private let dismissalStore: NativeLocalAgentPetActivityDismissalStore
    private let terminalActivities: @Sendable (Set<String>) async -> [String: MessageTaskRunActivity]
    private var ownerUserID: String?

    public init(
        host: any LocalAgentHostClientServicing,
        eventHub: NativeLocalAgentEventHub? = nil,
        dismissalDefaultsSuiteName: String? = nil,
        terminalActivities: @escaping @Sendable (Set<String>) async -> [String: MessageTaskRunActivity] = { _ in [:] }
    ) {
        self.client = NativeLocalAgentRuntimeClient(host: host)
        self.taskClient = NativeLocalAgentTaskClient(host: host)
        self.surveyClient = NativeLocalAgentRequirementSurveyClient(host: host)
        self.eventHub = eventHub ?? NativeLocalAgentEventHub(host: host)
        self.terminalActivities = terminalActivities
        self.dismissalStore = NativeLocalAgentPetActivityDismissalStore(
            defaultsSuiteName: dismissalDefaultsSuiteName
        )
    }

    public func configure(ownerUserID: String) async {
        self.ownerUserID = ownerUserID
        await eventHub.configure(ownerUserID: ownerUserID)
    }

    public func reset() async {
        ownerUserID = nil
        await eventHub.reset()
    }

    public func fetchOpenActivities(limit: Int = 100) async throws -> [PetActivity] {
        guard let ownerUserID else {
            throw NativeLocalAgentPetActivityServiceError.notConfigured
        }
        let recentCutoff = Date().addingTimeInterval(-15 * 60)
        let recentCutoffUnixMs = Int64(recentCutoff.timeIntervalSince1970 * 1_000)
        async let active = client.listRuns(
            ownerUserID: ownerUserID,
            scope: "active",
            limit: UInt32(max(1, min(100, limit)))
        )
        async let terminal = client.listRuns(
            ownerUserID: ownerUserID,
            scope: "terminal",
            updatedAfterUnixMs: recentCutoffUnixMs,
            limit: UInt32(max(1, min(100, limit)))
        )
        let pages = try await (active, terminal)
        // Active first, newest first within each page. A retry clears the task's
        // current run until a new one starts. Older hosts only expose run history.
        var seenTasks = Set<String>()
        let runs = (pages.0.runs + pages.1.runs).filter { run in
            if Self.isTerminal(run.status) && run.updatedAtUnixMs < recentCutoffUnixMs { return false }
            guard run.ownerEntityType == "task" else { return true }
            if run.taskStatus != nil && run.currentTaskRunID != run.runID { return false }
            guard seenTasks.insert(run.ownerEntityID).inserted else { return false }
            // The agent delivers technical blockers in the originating conversation.
            // Keep them in execution history without a second prompt to retry.
            if Self.delegatedBlockRoom(run) != nil {
                let issue = DirectTaskIssue(run: run)
                if !issue.needsReview, issue.question == nil, let outcome = run.terminalOutcome,
                   Self.string("result_status", inObject: "task_acceptance", in: outcome) == "blocked" {
                    return false
                }
            }
            return true
        }.prefix(max(1, limit))
        let waitingRunIDs = Set(runs.filter { $0.status == "waiting_user" }.map(\.runID))
        var surveysByRun: [String: LocalAgentHostRequirementSurvey] = [:]
        for runID in waitingRunIDs {
            do {
                let page = try await surveyClient.inbox(owner: ownerUserID, run: runID, pending: true, limit: 1)
                if let item = page.items.first {
                    surveysByRun[runID] = try await surveyClient.get(ownerUserID: ownerUserID, surveyID: item.id)
                }
            } catch {
                // Older hosts have no run-scoped summary command.
                let legacy = try await surveyClient.list(ownerUserID: ownerUserID, includeRemoved: true)
                for survey in legacy where waitingRunIDs.contains(survey.sourceRunID) {
                    if survey.status == .open {
                        surveysByRun[survey.sourceRunID] = survey
                    } else if let plan = try? await surveyClient.planClient.get(ownerUserID: ownerUserID, survey: survey),
                              plan.confirmedAtUnixMs == nil {
                        surveysByRun[survey.sourceRunID] = survey
                    }
                }
                break
            }
        }
        let terminals = await terminalActivities(Set(runs.lazy
            .filter { $0.status == "waiting_tool_result" }.map(\.runID)))
        var activities: [PetActivity] = []
        for run in runs {
            activities.append(await Self.activity(
                for: run, survey: surveysByRun[run.runID], taskClient: taskClient,
                terminalActivity: terminals[run.runID]
            ))
        }
        return activities.filter {
            !dismissalStore.contains(ownerUserID: ownerUserID, activity: $0)
        }
    }

    public func apply(
        _ disposition: PetActivityDisposition,
        to activity: PetActivity
    ) async throws {
        guard let ownerUserID,
              Self.isLocalRunActivity(activity) else { return }
        // Keep dismissal separate from the durable Run. The Run remains available
        // in execution history while this exact user-visible version stays hidden.
        try dismissalStore.record(
            ownerUserID: ownerUserID,
            activity: activity,
            disposition: disposition
        )
    }

    public func petActivityEvents() async -> AsyncThrowingStream<PetActivityEvent, Error> {
        let updates = await eventHub.updates()
        return AsyncThrowingStream<PetActivityEvent, Error>(
            bufferingPolicy: .bufferingNewest(1)
        ) { continuation in
            let task = Task { [weak self] in
                for await update in updates {
                    guard let self, !Task.isCancelled else { return }
                    guard await self.configuredOwner() == update.ownerUserID else { continue }
                    switch update.kind {
                    case .reconcile:
                        continuation.yield(PetActivityEvent.reconcile)
                    case let .events(events):
                        guard Self.shouldRefresh(
                            forEventTypes: events.map(\.eventType)
                        ) else { continue }
                        continuation.yield(PetActivityEvent.reconcile)
                    }
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    static func shouldRefresh(forEventTypes eventTypes: [String]) -> Bool {
        let runProjectionNeutralEvents: Set<String> = [
            "model_step_diagnostic",
            "task_graph_written_back",
            "tool_invocation_approved",
            "tool_invocation_claimed",
            "tool_invocation_completed",
        ]
        return eventTypes.contains { !runProjectionNeutralEvents.contains($0) }
    }

    private func configuredOwner() -> String? {
        ownerUserID
    }

    private static func latestModelPhase(
        run: LocalAgentRunRecord, taskClient: NativeLocalAgentTaskClient
    ) async -> (detail: String, since: Date)? {
        guard let page = try? await taskClient.events(
            ownerUserID: run.ownerUserID,
            runID: run.runID,
            limit: 24,
            newestFirst: true,
            payloadMode: .process
        ) else { return nil }
        return Self.modelPhase(events: page.events, version: run.version)
    }

    static func modelPhase(
        events: [LocalAgentEventRecord],
        version: UInt64
    ) -> (detail: String, since: Date)? {
        let current = events.compactMap { event -> (phase: String, since: Date)? in
            guard case let .object(payload)? = event.payload,
                  case let .number(runVersion)? = payload["run_version"],
                  runVersion == Double(version) else { return nil }
            let phase: String
            switch event.eventType {
            case "model_response_saved":
                phase = "response_saved"
            case "run_claimed" where payload["resume_saved_response"] == .bool(true):
                phase = "response_saved"
            case "model_request_dispatched":
                phase = "request_started"
            case "model_transport_phase":
                guard case let .string(value)? = payload["phase"] else { return nil }
                phase = value
            default:
                return nil
            }
            return (phase, date(event.createdAtUnixMs))
        }
        if let saved = current.first(where: { $0.phase == "response_saved" }) {
            return ("模型响应已保存，正在处理", saved.since)
        }
        guard let latest = current.first else { return nil }
        switch latest.phase {
        case "request_finished", "response_terminal": return ("正在保存模型响应", latest.since)
        case "request_failed", "step_timeout": return ("模型请求已中断，正在处理", latest.since)
        default: break
        }
        if let output = current.first(where: { $0.phase == "first_model_output" }) {
            return ("正在接收模型输出", output.since)
        }
        switch latest.phase {
        case "compaction_started", "compaction_progress": return ("正在压缩对话上下文", latest.since)
        case "compaction_skipped": return ("已保留原文，等待模型响应", latest.since)
        case "compaction_received": return ("已收到上下文压缩结果，等待模型输出", latest.since)
        case "first_response_event": return ("已收到模型事件，等待正文或工具调用", latest.since)
        case "response_headers": return ("已连接，等待模型响应内容", latest.since)
        case "request_started": return ("等待模型响应", latest.since)
        default: return nil
        }
    }

    static func activity(
        for run: LocalAgentRunRecord,
        survey: LocalAgentHostRequirementSurvey? = nil,
        taskClient: NativeLocalAgentTaskClient,
        terminalActivity: MessageTaskRunActivity? = nil
    ) async -> PetActivity {
        let phase = run.status == "model_running" ? await latestModelPhase(run: run, taskClient: taskClient) : nil
        var activity = Self.activity(run, survey: survey, modelPhase: phase)
        if let terminalActivity, terminalActivity.terminal?.isRunning == true {
            let running = NSLocalizedString(
                "后台命令仍在运行",
                comment: "Pet activity while the observed terminal process is running"
            )
            activity.detail = [running, terminalActivity.detail].compactMap { $0 }.joined(separator: " · ")
        }
        return activity
    }

    private static func activity(
        _ run: LocalAgentRunRecord,
        survey: LocalAgentHostRequirementSurvey?,
        modelPhase: (detail: String, since: Date)?
    ) -> PetActivity {
        let source: PetActivitySource = run.profileKey == "main_chat" ? .chat : .taskExecution
        let conversationID = string("conversation_id", in: run.input)
            ?? string("source_conversation_id", in: run.input)
        let turnID = string("turn_id", in: run.input)
            ?? string("source_turn_id", in: run.input)
            ?? (run.ownerEntityType == "conversation_turn" ? run.ownerEntityID : nil)
        let taskID = run.ownerEntityType == "task" ? run.ownerEntityID : nil
        let agentTeamRoomID = delegatedBlockRoom(run)
            ?? string("room_id", inObject: "agent_execution_context", in: run.input)
            ?? string("team_id", inObject: "team_executor_context", in: run.input)
        let agentTodoID = string("todo_id", in: run.input)
            ?? string("todo_id", inObject: "team_executor_context", in: run.input)
        let updatedAt = modelPhase?.since ?? date(run.updatedAtUnixMs)
        let kind = activityKind(run)
        return PetActivity(
            id: "local-run:\(run.runID)",
            source: source,
            kind: kind,
            title: survey?.title ?? activityTitle(run, source: source),
            detail: survey.map {
                $0.status == .open
                    ? "请填写需求调研，帮助我理解你的目标和想法。"
                    : "方案已生成，请审阅当前版本。"
            } ?? modelPhase?.detail ?? detail(run, kind: kind),
            route: .init(
                projectID: survey?.projectResourceID,
                conversationID: conversationID,
                turnID: turnID,
                promptID: run.status == "waiting_user" && survey == nil ? "local-ask:\(run.runID)" : nil,
                taskID: taskID,
                runID: run.runID,
                requirementSurveyID: survey?.id,
                agentTeamRoomID: agentTeamRoomID,
                agentTodoID: agentTodoID
            ),
            eventID: "local-run:\(run.runID):\(run.version)",
            eventSequence: Int64(clamping: run.version),
            activityVersion: String(run.version),
            updatedAt: updatedAt,
            expiresAt: kind == .succeeded || kind == .cancelled
                ? updatedAt.addingTimeInterval(15)
                : nil
        )
    }

    private static func delegatedBlockRoom(_ run: LocalAgentRunRecord) -> String? {
        guard run.ownerEntityType == "task", run.status == "succeeded",
              case let .object(input) = run.input, input["team_executor_context"] == nil,
              input["acceptance_report_version"] == .number(1),
              nonEmptyString("agent_id", in: run.input) != nil,
              (run.taskStatus ?? legacyTaskStatus(run)) == "blocked" else { return nil }
        return nonEmptyString("agent_direct_room_id", in: run.input)
    }

    private static func activityKind(_ run: LocalAgentRunRecord) -> PetActivityKind {
        if run.ownerEntityType == "task", isTerminal(run.status) {
            switch run.taskStatus ?? legacyTaskStatus(run) {
            case "blocked":
                if delegatedBlockRoom(run) != nil {
                    let issue = DirectTaskIssue(run: run)
                    if issue.needsReview { return .reviewing }
                    if issue.question != nil { return .waitingForUser }
                }
                return .blocked
            case "failed": return .failed
            case "cancelled": return .cancelled
            case "succeeded": return .succeeded
            default: break
            }
        }
        if run.status == "needs_review", let outcome = run.terminalOutcome {
            switch string("classification", in: outcome) {
            case "failed_internal", "iteration_exhausted": return .failed
            case "user_action_required": return .waitingForUser
            default: break
            }
        }
        return switch run.status {
        case "waiting_user": .waitingForUser
        case "paused", "needs_review": .reviewing
        case "succeeded": .succeeded
        case "failed": .failed
        case "cancelled": .cancelled
        default: .working
        }
    }

    private static func legacyTaskStatus(_ run: LocalAgentRunRecord) -> String? {
        guard run.status == "succeeded" else { return nil }
        if let outcome = run.terminalOutcome,
           let result = string("result_status", inObject: "task_acceptance", in: outcome)
                ?? string("status", inObject: "task_acceptance", in: outcome) {
            return result
        }
        if case let .object(input) = run.input,
           case .string? = input["agent_direct_room_id"], input["team_executor_context"] == nil,
           input["acceptance_report_version"] == .number(1) {
            return "blocked"
        }
        return nil
    }

    private static func detail(_ run: LocalAgentRunRecord, kind: PetActivityKind) -> String? {
        if run.ownerEntityType == "task", run.status == "succeeded",
           kind == .blocked || kind == .failed || delegatedBlockRoom(run) != nil {
            let issue = DirectTaskIssue(run: run, delegated: delegatedBlockRoom(run) != nil)
            let reason = run.terminalOutcome.flatMap { string("reason", inObject: "task_acceptance", in: $0) }
            return [issue.question, issue.evidence, reason].compactMap { $0 }.first {
                !$0.isEmpty && !VoicePrivacy.sensitive($0)
            }
        }
        if let outcome = run.terminalOutcome {
            switch string("classification", in: outcome) {
            case "failed_internal": return "内部流程状态冲突，已停止自动重试。可以重试任务；如果再次出现，请检查插件策略和任务日志。"
            case "iteration_exhausted": return "模型执行已达到迭代上限，任务已停止，未要求你检查未知执行结果。"
            case "user_action_required": return string("reason", in: outcome) ?? "需要你的输入后才能继续"
            default: break
            }
            if string("reason_code", in: outcome) == "execution_interrupted" {
                return NativeLocalAgentMessageTaskGraphService.executionError(outcome)
            }
            return string("error", in: outcome)
                ?? string("text", in: outcome)
                ?? string("reason", in: outcome)
        }
        return switch run.status {
        case "waiting_user": "等待你的回复"
        case "waiting_tool_result": "正在执行本地工具"
        case "model_running": "正在准备模型请求"
        case "retry_scheduled": "等待本地重试"
        case "needs_review": "需要检查执行结果"
        default: nil
        }
    }

    private static func string(_ key: String, in value: LocalAgentJSONValue) -> String? {
        guard case let .object(object) = value,
              case let .string(result)? = object[key] else { return nil }
        return result
    }

    private static func nonEmptyString(_ key: String, in value: LocalAgentJSONValue) -> String? {
        guard let result = string(key, in: value)?
            .trimmingCharacters(in: .whitespacesAndNewlines),
            !result.isEmpty else { return nil }
        return result
    }

    private static func activityTitle(
        _ run: LocalAgentRunRecord,
        source: PetActivitySource
    ) -> String {
        for key in ["title", "conversation_title", "message", "objective"] {
            guard let value = nonEmptyString(key, in: run.input),
                  let firstLine = value.split(whereSeparator: \Character.isNewline).first else {
                continue
            }
            let title = String(firstLine)
            return title.count > 60 ? String(title.prefix(60)) + "…" : title
        }
        return source == .chat ? "对话" : "任务"
    }

    private static func string(
        _ key: String,
        inObject objectKey: String,
        in value: LocalAgentJSONValue
    ) -> String? {
        guard case let .object(object) = value,
              case let .object(nested)? = object[objectKey],
              case let .string(result)? = nested[key] else { return nil }
        return result
    }

    private static func isTerminal(_ status: String) -> Bool {
        status == "succeeded" || status == "failed" || status == "cancelled"
    }

    private static func isLocalRunActivity(_ activity: PetActivity) -> Bool {
        guard let runID = activity.route.runID else { return false }
        return activity.id == "local-run:\(runID)"
    }

    private static func date(_ unixMilliseconds: Int64) -> Date {
        Date(timeIntervalSince1970: Double(unixMilliseconds) / 1_000)
    }
}

private struct NativeLocalAgentPetActivityDismissalStore: @unchecked Sendable {
    private struct Entry: Codable {
        let disposition: PetActivityDisposition
        let recordedAt: Date
    }

    private let defaults: UserDefaults
    private let storageKey = "ChatOS.localAgentPetActivityDismissals.v1"
    private let maximumEntries = 512

    init(defaultsSuiteName: String?) {
        self.defaults = defaultsSuiteName.flatMap(UserDefaults.init(suiteName:)) ?? .standard
    }

    func contains(ownerUserID: String, activity: PetActivity) -> Bool {
        load()[identity(ownerUserID: ownerUserID, activity: activity)] != nil
    }

    func record(
        ownerUserID: String,
        activity: PetActivity,
        disposition: PetActivityDisposition
    ) throws {
        var entries = load()
        entries[identity(ownerUserID: ownerUserID, activity: activity)] = Entry(
            disposition: disposition,
            recordedAt: Date()
        )
        if entries.count > maximumEntries {
            entries = Dictionary(
                uniqueKeysWithValues: entries
                    .sorted { $0.value.recordedAt > $1.value.recordedAt }
                    .prefix(maximumEntries)
                    .map { ($0.key, $0.value) }
            )
        }
        defaults.set(try JSONEncoder().encode(entries), forKey: storageKey)
    }

    private func load() -> [String: Entry] {
        guard let data = defaults.data(forKey: storageKey),
              let entries = try? JSONDecoder().decode([String: Entry].self, from: data) else {
            return [:]
        }
        return entries
    }

    private func identity(ownerUserID: String, activity: PetActivity) -> String {
        let version = activity.activityVersion
            ?? activity.eventID
            ?? activity.route.runID
            ?? "1"
        return "\(ownerUserID)|\(activity.id)|\(version)"
    }
}

public enum NativeLocalAgentPetActivityServiceError: LocalizedError {
    case notConfigured

    public var errorDescription: String? {
        "Local Agent pet activity service is not configured."
    }
}
