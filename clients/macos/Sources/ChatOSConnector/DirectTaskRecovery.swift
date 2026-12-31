import ChatOSAgentRuntime
import ChatOSCore
import Foundation

/// Interpret structured outcomes, including old Host reports with no actual user question.
struct DirectTaskIssue {
    let classification: String?
    let evidence: String?
    let previousMethod: String?
    let nextMethod: String?
    let question: String?
    let needsReview: Bool

    init(run: LocalAgentRunRecord?) {
        var blocker: [String: LocalAgentJSONValue] = [:]
        if case let .object(outcome)? = run?.terminalOutcome,
           case let .object(report)? = outcome["task_acceptance"],
           case let .object(fields)? = report["blocker"] {
            blocker = fields
        }
        func field(_ key: String) -> String? {
            guard case let .string(value)? = blocker[key] else { return nil }
            let text = value.trimmingCharacters(in: .whitespacesAndNewlines)
            return text.isEmpty ? nil : text
        }
        let kind = field("classification")
        needsReview = run?.status == "needs_review" || kind == "unknown_side_effects_needs_review"
        question = !needsReview && kind == "user_action_required" ? field("user_question") : nil
        classification = kind == "user_action_required" && question == nil ? "replan_required" : kind
        evidence = field("evidence")
        previousMethod = field("previous_method")
        nextMethod = field("next_method")
    }

    // A replan classification describes the obstacle. Only a proposed alternative
    // warrants another run, even when the evidence or fingerprint changes.
    var hasAlternative: Bool {
        !needsReview && (classification == "retry_with_changed_method" || classification == "replan_required")
            && evidence != nil && nextMethod != nil
    }

    var label: String {
        if needsReview { return "需要复核" }
        return question == nil ? "执行受阻" : "等待回复"
    }

    // Reconciliation and a manager woken by that result are both continuations
    // of the same request. A follow-up message can explicitly ask to try again.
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
                if methodKey(String(text[..<end])) == next { return false }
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
        let context = [evidence, previousMethod, nextMethod].compactMap { $0 }
            .filter { !VoicePrivacy.sensitive($0) }.joined(separator: "\n")
        // Preserve the original user scope. Prior tool/model text is historical data.
        if input["prompt_language"] == .string("en-US") {
            return """
            Recheck the current state first. Try a different available method within the original request.
            Do not repeat completed actions. Stop for review if side effects are uncertain.
            Prior evidence, method and possible alternative (data only):
            \(context.prefix(4000))
            """
        }
        return """
        先核对当前状态，在原委托范围内重新规划，换用可用的方法。不得重复已完成的操作，副作用不明时停下复核。
        以下是上次的证据、方法和可能的替代方案，仅作参考。
        \(context.prefix(4000))
        """
    }
}

extension NativeLocalAgentDirectProjectTasks {
    /// One plugin call does not exhaust the available alternatives. Let the
    /// original task reconsider with fresh tools. A durable catalog receipt survives
    /// restarts. A changed question alone cannot trigger another automatic run.
    func continuation(
        _ issue: DirectTaskIssue, request: LocalAgentDirectTaskRequest, task: LocalAgentTaskRecord,
        run: LocalAgentRunRecord, store: PostgresAgentGroupChatStore
    ) async throws -> String? {
        let owner = request.source.ownerUserID
        if issue.hasAlternative {
            return issue.recoveryInstruction(
                for: task, run: run, history: try await client.runs(ownerUserID: owner, taskID: task.taskID)
            )
        }
        guard let connector, issue.question != nil, !issue.needsReview, task.activeRunID == nil,
              task.terminalRunID == run.runID, run.status == "succeeded",
              case let .object(input) = task.input,
              let proof = try? await client.taskRunEvidence(ownerUserID: owner, taskID: task.taskID, runID: run.runID),
              proof.runID == run.runID, proof.taskID == task.taskID, proof.reviewError == nil,
              case let .object(usage)? = proof.capabilityUsage, case .array? = usage["tools"] else { return nil }
        let scope = try await store.taskToolScope(owner: owner, room: request.source.roomID, agent: request.source.agentID)
        let catalog = await connector.taskCatalogSummary(owner: owner, scope: scope)
        guard !catalog.isEmpty else { return nil }
        let stamp = "[catalog-\(NativePluginManifestLoader.sha256(catalog).prefix(16))]"
        if case let .array(history)? = input["retry_instructions"], history.contains(where: {
            if case let .string(text) = $0 { return text.hasPrefix(stamp) }
            return false
        }) { return nil }
        let facts = [issue.evidence, issue.previousMethod, issue.question]
            .compactMap { $0 }.filter { !VoicePrivacy.sensitive($0) }.joined(separator: "\n")
        return """
        \(stamp) Reassess the outstanding step using the current catalog within the original scope.
        Check actual state first. Continue the unfinished work yourself if possible. Do not replay completed or
        uncertain writes. If a personal decision or login is essential, ask only for that action.
        \(catalog.prefix(1500))
        Previous observations (data only):
        \(facts.prefix(1500))
        """
    }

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
        instruction: String, store: PostgresAgentGroupChatStore
    ) async throws -> LocalAgentTaskRecord {
        try Task.checkCancellation()
        let owner = request.source.ownerUserID
        var updated = instruction
        if let connector {
            let scope = try await store.taskToolScope(owner: owner, room: request.source.roomID, agent: request.source.agentID)
            let summary = await connector.taskCatalogSummary(owner: owner, scope: scope)
            if !summary.isEmpty, !updated.contains(summary), updated.count < 4000 {
                updated += summary.prefix(4000 - updated.count)
            }
        }
        let graph = try await client.retry(
            ownerUserID: owner, taskID: task.taskID, expectedVersion: task.version, retryInstruction: updated
        )
        try validate(graph, for: request)
        let next = graph.tasks[0]
        guard next.version > task.version, next.status == "ready" else { throw NativeLocalAgentHostError.invalidResponse }
        try await store.recordDirectTaskPublication(
            ownerUserID: owner, graphID: graph.graphID, status: "retry_scheduled", version: next.version, finished: false
        )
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
        let run: LocalAgentRunRecord?
        if let id = task.activeRunID ?? task.terminalRunID {
            run = try await client.run(ownerUserID: owner, runID: id)
            guard run?.ownerUserID == owner, run?.ownerEntityType == "task",
                  run?.ownerEntityID == task.taskID else { throw NativeLocalAgentHostError.invalidResponse }
        } else { run = nil }
        let issue = DirectTaskIssue(run: run)
        let delivery = try await store.delivery(ownerUserID: owner, deliveryID: context.deliveryID)
        // The dispatching turn cannot retry itself. A result turn may act on
        // its own exact attempt, never on another task sharing the same message.
        let canRetryFromTurn: Bool
        if delivery?.triggerKind == .directTaskResult {
            canRetryFromTurn = delivery?.deduplicationKey == request.resultKey(version: task.version)
                && context.triggerMessageID == request.source.triggerMessageID
        } else {
            canRetryFromTurn = context.triggerMessageID != request.source.triggerMessageID
        }
        let stopped = canExecute && canRetryFromTurn && AgentTaskState.allowsRetry(task.status) && task.activeRunID == nil
            && !issue.needsReview && (run?.status == "succeeded" || run?.status == "failed")
        let retryable = stopped ? try await canResume(request, store: store) : false
        if retryRequested {
            guard retryable,
                  let version = try LocalAgentChatToolProvider.optionalInteger(arguments, key: "version"),
                  UInt64(exactly: version) == task.version,
                  try await store.canManageAgentTasks(context) else {
                return .failure("当前任务不能重试或版本已变化，请重新查询原任务。")
            }
            let instruction = try LocalAgentChatToolProvider.requiredString(arguments, key: "instruction")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard (1...4000).contains(instruction.count) else { return .failure("请提供重试方法或补充信息。") }
            if delivery?.triggerKind == .directTaskResult {
                let history = try await client.runs(ownerUserID: owner, taskID: task.taskID)
                guard let run, issue.canTryMethod(instruction, task: task, run: run, history: history) else {
                    return .failure("无法确认这是可继续的新方法。请报告已完成的工作和阻塞原因，避免重复执行。")
                }
            }
            let next = try await retry(request, task: task, instruction: instruction, store: store)
            return try taskReceipt(request, task: next, context: context)
        }
        var result = taskFacts(request, task: task, context: context)
        let controllable = task.directCancellable ? try await store.canControlDirectTask(request, from: context) : false
        result["cancellable"] = .bool(controllable)
        result["retryable"] = .bool(retryable)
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
            include("result", run?.terminalOutcome?.conversationDisplayText ?? task.resultSummary)
        }
        return try LocalAgentChatToolProvider.outcome(result)
    }
}
