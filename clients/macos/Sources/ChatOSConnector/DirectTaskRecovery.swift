import ChatOSAgentRuntime
import ChatOSCore
import Foundation

/// Display the Agent’s reported result without re-evaluating its evidence.
struct DirectTaskIssue {
    let classification: String?
    let evidence: String?
    let previousMethod: String?
    let nextMethod: String?
    let userActionKind: String?
    let question: String?
    let needsReview: Bool
    let diagnostic: String?

    /// Legacy tool reviews saved the command evidence only in continuation_input.
    /// Decode that evidence for display only. Never reopen an old run here.
    static func diagnostic(_ run: LocalAgentRunRecord) -> String? {
        guard case let .object(outcome)? = run.terminalOutcome else { return nil }
        if outcome["reason_code"] == .string("iteration_exhausted") {
            return "模型执行已达到本次运行的轮次上限，任务未完成。"
        }
        if case let .object(detail)? = outcome["detail"] {
            switch detail["reason_code"] {
            case .string("profile_unavailable"): return "未找到本次任务的执行配置，执行步骤未启动。"
            case .string("profile_step_failed"): return "执行流程发生内部错误，没有可恢复的模型步骤。"
            default: break
            }
        }
        guard run.status == "needs_review", outcome["reason_code"] == .string("tool_result_requires_review"),
              case let .object(input)? = run.continuationInput,
              case let .array(calls)? = input["invocations"] else { return nil }
        for case let .object(call) in calls where call["status"] == .string("needs_review") {
            guard call["tool_name"] == .string(NativeRemoteCommandDeadline.toolName),
                  case let .object(detail)? = call["result"] else { continue }
            let reason: String
            if detail["error_code"] == .string("remote_command_result_timeout") {
                reason = "远程命令超过等待时限，SSH 客户端未返回结果"
            } else if detail["timed_out"] == .bool(true) {
                reason = "远程命令超时"
            } else if detail["exit_code"] == .number(255) {
                reason = "SSH 返回 255，无法确认远端结果"
            } else { continue }
            var parts = [reason]
            if let code = detail["exit_code"], case let .number(raw) = code, let exit = Int(exactly: raw),
               detail["timed_out"] == .bool(true) { parts.append("本机退出码 \(exit)") }
            if ["stdout", "stderr"].contains(where: { key in
                if case let .string(text)? = detail[key] { return !text.isEmpty }
                return false
            }) { parts.append("已保存部分输出") }
            return parts.joined(separator: "，") + "。远端操作是否生效仍需核实，未自动重放。"
        }
        return nil
    }

    init(run: LocalAgentRunRecord?) {
        diagnostic = run.flatMap(Self.diagnostic)
        var blocker: [String: LocalAgentJSONValue] = [:]
        var report: [String: LocalAgentJSONValue] = [:]
        if case let .object(outcome)? = run?.terminalOutcome,
           case let .object(fields)? = outcome["task_acceptance"] {
            report = fields
        }
        if case let .object(fields)? = report["blocker"] { blocker = fields }
        func field(_ key: String) -> String? {
            guard case let .string(value)? = blocker[key] else { return nil }
            let text = value.trimmingCharacters(in: .whitespacesAndNewlines)
            return text.isEmpty ? nil : text
        }
        classification = field("classification")
        needsReview = run?.status == "needs_review" || classification == "unknown_side_effects_needs_review"
        evidence = field("evidence")
        previousMethod = field("previous_method")
        nextMethod = field("next_method")
        question = classification == "user_action_required" && !needsReview ? field("user_question") : nil
        userActionKind = question == nil ? nil : field("user_action_kind")
    }

    // A replan classification describes the obstacle. Only a proposed alternative
    // warrants another run, even when the evidence or fingerprint changes.
    var hasAlternative: Bool {
        !needsReview && (classification == "retry_with_changed_method" || classification == "replan_required")
            && nextMethod != nil
    }

    var label: String {
        if needsReview { return "需要复核" }
        return question == nil ? "执行受阻" : "等待回复"
    }

    // The executor and result manager share the history and iteration budget.
    func canTryMethod(
        _ method: String, task: LocalAgentTaskRecord, run: LocalAgentRunRecord, history: [LocalAgentRunRecord]
    ) -> Bool {
        guard task.activeRunID == nil, task.terminalRunID == run.runID,
              case let .object(input) = task.input, history.first?.runID == run.runID else { return false }
        func methodKey(_ method: String) -> String {
            method.lowercased().split(whereSeparator: \.isWhitespace).joined(separator: " ")
        }
        let next = methodKey(method)
        guard !next.isEmpty, previousMethod.map(methodKey) != next, evidence.map(methodKey) != next else { return false }
        // The original suggestion, when present, is the last section of the frozen prompt.
        if case let .string(prompt)? = input["prompt"] {
            let language: ChatOSLanguage = input["prompt_language"] == .string("en-US") ? .english : .simplifiedChinese
            let hint = LocalAgentPromptCatalog.render(.taskMethod, language: language, values: ["suggestion": method])
            if methodKey(prompt).hasSuffix(methodKey(hint)) { return false }
        }
        // Don't reset the Host's iteration budget on every automatic replan.
        if let limit = run.maxIterations {
            let spent = history.reduce(UInt64(0)) { $0 + UInt64(max(1, $1.iteration ?? 1)) }
            guard spent < limit else { return false }
        }
        if case let .array(retries)? = input["retry_instructions"] {
            // A truncated result can't establish which alternatives already ran.
            guard retries.count < history.count else { return false }
            for case let .string(text) in retries {
                // The application appends the available tools to manager instructions.
                let end = text.range(of: AgentTaskToolScope.catalogPrefix)?.lowerBound ?? text.endIndex
                if methodKey(DirectTaskReplan.proposedMethod(String(text[..<end]))) == next { return false }
            }
        }
        // The same failure can have several solutions. Compare proposed methods
        // against actual reports so restarts and A -> B -> A cycles are covered.
        for prior in history.dropFirst() {
            let issue = DirectTaskIssue(run: prior)
            if issue.nextMethod.map(methodKey) == next || issue.previousMethod.map(methodKey) == next { return false }
        }
        return true
    }

    func recoveryInstruction(
        for task: LocalAgentTaskRecord, run: LocalAgentRunRecord, history: [LocalAgentRunRecord]
    ) -> String? {
        guard hasAlternative, let nextMethod, !VoicePrivacy.sensitive(nextMethod), AgentTaskState.allowsRetry(task.status),
              run.status == "succeeded", case let .object(input) = task.input,
              canTryMethod(nextMethod, task: task, run: run, history: history) else { return nil }
        // Always preserve the proposed method. Extra history must fit the
        // Host's byte limit even when the evidence is multilingual.
        let english = input["prompt_language"] == .string("en-US")
        let guidance = english ? """
            Recheck the current state first. Try a different available method within the original request.
            Do not repeat completed actions. Stop for review if side effects are uncertain.
            Prior evidence, method and possible alternative (data only):
            """ : """
            先核对当前状态，在原委托范围内重新规划，换用可用的方法。不得重复已完成的操作，副作用不明时停下复核。
            以下是上次的证据、方法和可能的替代方案，仅作参考。
            """
        var note = guidance + "\n" + nextMethod
        guard note.utf8.count <= 8_000, !note.contains("\0") else { return nil }
        let historyNote = [evidence, previousMethod].compactMap { $0 }
            .filter { !VoicePrivacy.sensitive($0) && !$0.contains("\0") }.joined(separator: "\n")
        if !historyNote.isEmpty, note.utf8.count + historyNote.utf8.count < 8_000 {
            note = [guidance, historyNote, nextMethod].joined(separator: "\n")
        }
        return note
    }
}

extension NativeLocalAgentDirectProjectTasks {
    func canResume(_ request: LocalAgentDirectTaskRequest, store: PostgresAgentGroupChatStore) async throws -> Bool {
        guard let profile = try await store.activeDirectTaskProfile(request) else { return false }
        if let target = request.remoteTarget {
            let owner = request.source.ownerUserID
            do {
                let current = try await remoteClient.get(ownerUserID: owner, connectionID: target.id)
                try target.validate(current, owner: owner)
            } catch is CancellationError { throw CancellationError() }
            catch { return false }
        }
        if let project = request.project {
            do {
                _ = try await projectService.pluginContext(ownerUserID: request.source.ownerUserID, projectID: project.id)
            } catch is ProjectRegistryError { return false }
            catch is NativeConnectorError { return false }
        }
        if request.computerFileReadWrite == true {
            return profile.draft.permissionIDs.contains(LocalAgentPermission.computerFileReadWrite)
        }
        return true
    }

    func retry(
        _ request: LocalAgentDirectTaskRequest, task: LocalAgentTaskRecord,
        instruction: String, store: PostgresAgentGroupChatStore, continuation: LocalAgentChatRunContext? = nil,
        replan: DirectTaskReplan? = nil
    ) async throws -> LocalAgentTaskRecord {
        try Task.checkCancellation()
        let owner = request.source.ownerUserID
        guard retryingGraphs.insert(request.graphID).inserted else {
            throw DirectTaskDecisionError("正在处理该任务的重试，请勿重复提交。")
        }
        defer { retryingGraphs.remove(request.graphID) }
        if let continuation,
           try await store.taskReportingID(owner: owner, graph: request.graphID) == continuation.triggerMessageID {
            throw DirectTaskDecisionError("本条消息已经续办过该任务，请核实最新结果。")
        }
        // Host validates UTF-8 bytes. Never truncate a user instruction to fit a tool catalog.
        guard instruction.utf8.count <= 8_000, !instruction.contains("\0") else {
            throw DirectTaskDecisionError("续办说明超过 8000 字节或含空字符，请精简后再提交。")
        }
        var updated = instruction
        if let connector {
            let scope = try await store.taskToolScope(owner: owner, room: request.source.roomID, agent: request.source.agentID)
            let summary = await connector.taskCatalogSummary(owner: owner, scope: scope)
            if !summary.isEmpty, !updated.contains(summary), updated.count < 4000 {
                let catalog = summary.prefix(4000 - updated.count)
                if updated.utf8.count + catalog.utf8.count <= 8_000 { updated += catalog }
            }
        }
        if let replan {
            do {
                try await verifyTaskResult(replan.context, store: store)
                guard try await canResume(request, store: store),
                      try await store.permitsReplan(replan.context, request: request, task: task,
                                                   reportingID: replan.reportingID) else {
                    throw PostgresAgentGroupChatStore.expiredTaskResult
                }
            } catch is CancellationError { throw CancellationError() }
            catch { throw PostgresAgentGroupChatStore.expiredTaskResult }
        }
        let operation: UUID?
        if let continuation {
            let note = VoicePrivacy.sensitive(instruction) ? nil : DirectTaskInboxItem.preview(instruction, limit: 600)
            operation = try await store.prepareResume(continuation, request: request, task: task, instruction: updated, note: note)
        } else { operation = nil }
        let graph = try await client.retry(
            ownerUserID: owner, taskID: task.taskID, expectedVersion: task.version,
            retryInstruction: updated, operation: operation
        )
        try validate(graph, for: request)
        let next = graph.tasks[0]
        guard next.version > task.version, next.status == "ready" else { throw NativeLocalAgentHostError.invalidResponse }
        if operation != nil {
            try await store.reconcileResume(request, task: next)
        } else {
            try await store.recordDirectTaskPublication(
                ownerUserID: owner, graphID: graph.graphID, status: "retry_scheduled", version: next.version, finished: false
            )
        }
        // Schedule a fresh drain. The retry receipt belongs to the ready version only.
        await wakeWorker()
        return next
    }

    func manage(context: LocalAgentChatRunContext, call: AgentToolCall) async throws -> AgentToolOutcome {
        let store = try await groupChat.store()
        let owner = context.ownerUserID
        let denied = AgentToolOutcome.failure("任务不可用或不在当前会话和所选项目范围内。")
        guard context.messageTools.contains(.tasks), try await store.canManageAgentTasks(context),
              let selection = context.selectedProjects else {
            return denied
        }
        let arguments = try LocalAgentChatToolProvider.arguments(call)
        let retryRequested = call.name == LocalAgentTaskTools.retryTaskName
        let cancelRequested = call.name == LocalAgentTaskTools.cancelTaskName
        guard cancelRequested || retryRequested || call.name == LocalAgentTaskTools.getTaskName else { return denied }
        guard let reference = try LocalAgentChatToolProvider.optionalString(arguments, key: "task_ref") else {
            guard !retryRequested, !cancelRequested else { return denied }
            let before = try LocalAgentChatToolProvider.optionalString(arguments, key: "before_task_ref")
            return try LocalAgentChatToolProvider.outcome(try await store.directTaskPage(context, before: before))
        }
        guard let request = try await store.directTaskRequest(ownerUserID: owner, graphID: reference),
              request.graphID == reference, request.source.ownerUserID == owner,
              request.source.roomID == context.roomID, request.source.agentID == context.agentID,
              try await store.activeDirectTaskProfile(request) != nil else { return denied }
        // A new project selection may narrow file access, never transfer a task to
        // another project. Outside the selection expose only control metadata.
        let inSelection = request.project.map { project in selection.contains { $0.id == project.id } } ?? selection.isEmpty
        if !inSelection {
            guard !retryRequested, try await store.canControlDirectTask(request, from: context) else { return denied }
        }
        let canExecute = context.messageTools.contains(.taskExecution) && (request.composeReadProjects ?? []).allSatisfy { peer in
            selection.contains { $0.id == peer.id }
        }
        if retryRequested && !canExecute { return denied }
        if cancelRequested {
            guard Set(arguments.keys) == ["task_ref", "version"],
                  let expected = try LocalAgentChatToolProvider.optionalInteger(arguments, key: "version"),
                  expected > 0, try await store.canControlDirectTask(request, from: context) else { return denied }
            do {
                let task = try await cancelVerified(request, version: UInt64(expected), origin: .message(context), store: store)
                var facts = taskFacts(request, task: task, context: context)
                facts["cancellation_verified"] = .bool(true)
                facts["instruction"] = .string("已核实任务取消。已发出的命令和外部服务需单独核实。")
                return try LocalAgentChatToolProvider.outcome(facts)
            } catch is CancellationError { throw CancellationError() }
            catch { return .failure("未能确认取消，任务状态或版本可能已变化。请用 agent_project_get_task 重新核实，不要声称已停止。") }
        }
        let graph: LocalAgentTaskGraph
        do {
            graph = try await ensureGraph(request, createIfMissing: false)
        } catch NativeLocalAgentHostError.hostError("not_found", _, _) {
            // Losing live Host history must not cause a duplicate dispatch.
            guard inSelection else { return denied }
            guard !retryRequested else { return .failure("原执行记录不可用，无法重试。请先查询留存的报告。") }
            guard let final = try await store.publishedDirectTaskNotice(request) else {
                return .failure("暂时无法核实原任务的实时状态。请勿重复提交任务。")
            }
            var archived: [String: LocalAgentJSONValue] = [
                "task_ref": .string(reference), "status": .string(final.kind.rawValue),
                "archived": .bool(true), "retryable": .bool(false)
            ]
            if !VoicePrivacy.sensitive(final.text) { archived["result"] = .string(String(final.text.prefix(4000))) }
            return try LocalAgentChatToolProvider.outcome(archived)
        }
        let task = graph.tasks[0]
        if !inSelection {
            guard try await store.canControlDirectTask(request, from: context) else { return denied }
            var result = taskFacts(request, task: task, context: context)
            result["cancellable"] = .bool(task.directCancellable)
            return try LocalAgentChatToolProvider.outcome(result)
        }
        if call.name == LocalAgentTaskTools.getTaskName, LocalAgentCommunicationToolDisclosure.sendingSession != nil {
            // Sending only compares phases. Avoid fetching run transcripts, resolving
            // pending continuations or evaluating retry eligibility on this path.
            let facts = taskFacts(request, task: task, context: context)
            return try LocalAgentChatToolProvider.outcome(facts.filter {
                ["task_ref", "started", "status", "waiting_for"].contains($0.key)
            })
        }
        let run: LocalAgentRunRecord?
        if let id = task.activeRunID ?? task.terminalRunID {
            run = try await client.run(ownerUserID: owner, runID: id)
            guard run?.ownerUserID == owner, run?.ownerEntityType == "task",
                  run?.ownerEntityID == task.taskID else { throw NativeLocalAgentHostError.invalidResponse }
        } else { run = nil }
        let issue = DirectTaskIssue(run: run)
        let delivery = try await store.delivery(ownerUserID: owner, deliveryID: context.deliveryID)
        // A receipt reuses the original message ID. Rewording a retry instruction
        // on that wake cannot turn it into a new request.
        let canRetryFromTurn = delivery.map {
            [.mention, .agentMention, .defaultAgent].contains($0.triggerKind)
                && $0.status == .running && $0.messageID == context.triggerMessageID
                && $0.messageID != request.source.triggerMessageID
        } ?? false
        let reportingID = try await store.taskReportingID(
            owner: owner, graph: request.graphID,
            resolving: retryingGraphs.contains(request.graphID) ? nil : (request, task)
        )
        let currentID: String
        if delivery?.triggerKind == .directTaskResult, let parent = try await store.currentTaskResult(context)?.request {
            currentID = try await store.taskReportingID(owner: owner, graph: parent.graphID) ?? context.triggerMessageID
        } else {
            currentID = context.triggerMessageID
        }
        // Explicit retry consumes this message once. The executor's separate
        // changed-method recovery still operates within the original budget.
        let sameRequest = reportingID == currentID
        let stopped = canExecute && canRetryFromTurn && !sameRequest && !retryingGraphs.contains(request.graphID)
            && AgentTaskState.allowsRetry(task.status) && task.activeRunID == nil
            && !issue.needsReview && (run?.status == "succeeded" || run?.status == "failed")
        let replan = canExecute && sameRequest && delivery?.triggerKind == .directTaskResult
            ? try await managerReplan(context: context, request: request, task: task, run: run, issue: issue,
                                      reportingID: currentID, store: store) : nil
        let retryable = stopped ? try await canResume(request, store: store) : replan != nil
        if retryRequested {
            if delivery?.triggerKind == .directTaskResult && replan == nil {
                return .failure("本次回执没有可安全续办的技术阻碍。请核实最新结果，不得重复派发。")
            }
            guard !sameRequest || replan != nil, !retryingGraphs.contains(request.graphID) else {
                return .failure("本条消息已经创建或续办过该任务。请沿用当前进度或结果，不要重复重试。")
            }
            guard retryable,
                  let version = try LocalAgentChatToolProvider.optionalInteger(arguments, key: "version"),
                  UInt64(exactly: version) == task.version,
                  try await store.canManageAgentTasks(context) else {
                return .failure("当前任务不能重试或版本已变化，请重新查询原任务。")
            }
            let instruction = try LocalAgentChatToolProvider.requiredString(arguments, key: "instruction")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard (1...4000).contains(instruction.count) else { return .failure("请提供重试方法或补充信息。") }
            let next: LocalAgentTaskRecord
            do {
                if let replan {
                    guard let run, let alternative = replan.instruction(instruction, issue: issue, task: task, run: run) else {
                        return .failure("须提出与历史方法不同、可执行且不含敏感信息的具体方案，不能重复原步骤。")
                    }
                    next = try await retry(request, task: task, instruction: alternative, store: store, replan: replan)
                } else {
                    next = try await retry(request, task: task, instruction: instruction, store: store, continuation: context)
                }
            } catch let error as DirectTaskDecisionError { return .failure(error.message) }
            var receipt = taskFacts(request, task: next, context: context)
            receipt["same_request"] = .bool(true)
            return try LocalAgentChatToolProvider.outcome(receipt)
        }
        var result = taskFacts(request, task: task, context: context)
        result["same_request"] = .bool(sameRequest)
        let controllable = task.directCancellable ? try await store.canControlDirectTask(request, from: context) : false
        result["cancellable"] = .bool(controllable)
        result["requires_dispatch_decision"] = .bool(controllable && !sameRequest && AgentTaskState.active(task.status))
        result["retryable"] = .bool(retryable)
        if replan != nil {
            result["requires_replan"] = .bool(true)
            result["instruction"] = .string("核对原目标和当前证据。有不同的具体方案时用 agent_project_retry_task 在原任务上续办，说明改动、复测和验收方法。不要重放既有操作或另建副本。")
        }
        result["needs_review"] = .bool(issue.needsReview)
        func include(_ key: String, _ value: String?) {
            guard let value, !value.isEmpty, !VoicePrivacy.sensitive(value) else { return }
            result[key] = .string(String(value.prefix(4000)))
        }
        include("remote_target", request.remoteLabel)
        if case let .object(options)? = request.input?["tool_options"],
           case let .array(kinds)? = options["enabled_builtin_kinds"] {
            let allowed = LocalAgentTaskTools.capabilities(for: request.source)
            result["capabilities"] = .array(allowed.keys.sorted().compactMap { key in
                guard let kind = allowed[key], kinds.contains(.string(kind)) else { return nil }
                return .string(key)
            })
        }
        if stopped && !retryable {
            result["retry_unavailable"] = .string("暂时无法核实原任务的项目、连接或授权。请核对当前范围和剩余工作，不要反复重试原任务。")
        }
        include("run_status", run?.status)
        include("classification", issue.classification)
        include("user_action_kind", issue.userActionKind)
        include("user_question", issue.question)
        include("evidence", issue.evidence)
        include("previous_method", issue.previousMethod)
        include("next_method", issue.nextMethod)
        if let run, task.activeRunID != nil {
            if let evidence = try? await client.taskRunEvidence(ownerUserID: owner, taskID: task.taskID, runID: run.runID) {
                include("progress", evidence.processEntries.last?.content)
            }
            try Task.checkCancellation()
        } else {
            let result = issue.diagnostic ?? run?.terminalOutcome?.conversationDisplayText ?? task.displayResultSummary
            include("result", result ?? issue.evidence)
        }
        return try LocalAgentChatToolProvider.outcome(result)
    }
}
