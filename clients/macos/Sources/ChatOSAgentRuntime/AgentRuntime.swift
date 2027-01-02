import CryptoKit
import Foundation

public struct AgentRuntime: Sendable {
    public static let runtimeStateMarker = "<!-- chatos-runtime-state -->"
    package static let toolResultReadToolName = "tool_result_read"
    private static let inlineToolResultMaximumCharacters = 160_000
    private static let inlineToolResultBatchMaximumCharacters = 800_000
    private static let toolResultReadMaximumCharacters = 8_000

    public typealias RetrySleeper = @Sendable (Duration) async throws -> Void
    private let retrySleeper: RetrySleeper

    public init(retrySleeper: @escaping RetrySleeper = { duration in
        try await Task.sleep(for: duration)
    }) {
        self.retrySleeper = retrySleeper
    }
    public typealias Executor = @Sendable (AgentToolCall) async throws -> AgentToolOutcome
    public typealias CompletionCheck = @Sendable () async throws -> String?
    public typealias IncompletionReminder = @Sendable () async throws -> String?
    public typealias Recorder = @Sendable (AgentRunCheckpoint, AgentRunEvent) async throws -> Void

    public func run(
        checkpoint initial: AgentRunCheckpoint, scope: String, policy: AgentRunPolicy,
        model: any AgentModelClient, tools: [AgentToolDefinition],
        execute: @escaping Executor,
        completionCheck: @escaping CompletionCheck = { nil },
        incompletionReminder: @escaping IncompletionReminder = { nil },
        contextProvider: (any AgentContextProviding)? = nil,
        shouldPause: @escaping @Sendable () async -> Bool = { false },
        onModelStreamEvent: @escaping @Sendable (AgentModelStreamEvent) async -> Void = { _ in },
        record: @escaping Recorder = { _, _ in }
    ) async throws -> AgentRunCheckpoint {
        try policy.validate()
        guard initial.scope == scope else { throw AgentRuntimeError.scopeMismatch }
        guard Set(tools.map(\.name)).count == tools.count,
              !tools.contains(where: { $0.name == Self.toolResultReadToolName }) else {
            throw AgentRuntimeError.invalidResponse
        }
        let registeredTools = tools + [Self.toolResultReadDefinition]
        let allTools = registeredTools.map { tool in
            var projected = tool
            projected.schema = tool.modelSchema ?? tool.schema
            return projected
        }
        func visibleTools(_ checkpoint: AgentRunCheckpoint) -> [AgentToolDefinition] {
            guard let visibility = checkpoint.toolVisibility else { return allTools }
            var names = Set(visibility.names)
            if checkpoint.hasPagedToolResults == true, visibility.requiredName == nil {
                names.insert(Self.toolResultReadToolName)
            }
            let visible = allTools.filter { names.contains($0.name) }.map { definition in
                guard visibility.hasAttachmentDraft == false, let rule = definition.payloadRule,
                      var schema = try? JSONSerialization.jsonObject(with: definition.schema) as? [String: Any]
                else { return definition }
                var projected = definition
                var required = schema["required"] as? [String] ?? []
                if !required.contains(rule.text) { required.append(rule.text) }
                schema["required"] = required
                projected.schema = (try? JSONSerialization.data(withJSONObject: schema, options: .sortedKeys))
                    ?? definition.schema
                projected.modelSchema = nil
                return projected
            }
            guard visibility.requiredName == nil, let rejected = checkpoint.invalidToolInputs else { return visible }
            // Skip only the next model selection after repeated invalid inputs.
            // Never hide a required tool, completion, or the only way forward.
            let available = visible.filter { tool in
                guard let failure = rejected[tool.name], tool.effect != .terminal else { return true }
                return failure.count < 2 || failure.round != checkpoint.modelCalls
            }
            return available.contains(where: { $0.effect != .terminal }) ? available : visible
        }
        if let inFlight = initial.inFlightCallID, !initial.pendingCalls.contains(where: { $0.id == inFlight }) {
            throw AgentRuntimeError.invalidResponse
        }
        let reply = AgentReplyControl.current
        var state = initial
        if state.status == .completed || state.status == .superseded { return state }
        let started = Date()
        let elapsedBefore = state.elapsedSeconds
        let registry = Dictionary(uniqueKeysWithValues: registeredTools.map { ($0.name, $0) })
        let modelCapability = model.memoryCapabilitySnapshot
        if contextProvider != nil, modelCapability == nil {
            throw AgentRuntimeError.modelConfigurationUnavailable
        }
        if contextProvider != nil {
            guard var memory = state.memory, let modelCapability else {
                throw AgentRuntimeError.modelConfigurationUnavailable
            }
            // Capacity is live Configuration Center policy. Resume recomposes Memory
            // against the current policy while preserving the execution checkpoint.
            memory.modelCapability = modelCapability
            state.memory = memory
        }
        // Keep one stable model continuation during normal tool-loop growth. If newly appended
        // messages consume the reserved Memory headroom, the preflight path below re-composes
        // Memory (and runs its required summary) before it pauses. Responses server compaction is
        // still preserved when the configured provider supports it, but it is not the only
        // overflow recovery mechanism.
        let liveTools = Set(contextProvider?.liveContextTools ?? [])
        var activeModelMessages: [AgentMessage]?
        var activeCheckpointMessageCount = state.messages.count
        let deadline = started.addingTimeInterval(Double(policy.runTimeoutSeconds) - elapsedBefore)
        func snapshot(_ value: AgentRunCheckpoint) -> AgentRunCheckpoint {
            var copy = value; copy.elapsedSeconds = elapsedBefore + Date().timeIntervalSince(started); return copy
        }
        func emit(_ kind: String, _ detail: String) async throws {
            try await record(snapshot(state), .init(kind: kind, detail: detail, modelCalls: state.modelCalls))
        }
        func remainingTime() -> Double { Double(policy.runTimeoutSeconds) - elapsedBefore - Date().timeIntervalSince(started) }
        if let id = state.inFlightCallID, let call = state.pendingCalls.first(where: { $0.id == id }),
           registry[call.name]?.effect != .readOnly ||
           state.inFlightTool.map({ $0.name != call.name || $0.effect != .readOnly }) == true {
            state.status = .needsReview
            state.stopReason = "上次副作用工具执行结果不明，需要核实原任务，不能自动重放。"
            try await emit("needs_review", "上次副作用工具执行结果不明，需要核实原任务，不能自动重放。")
            return snapshot(state)
        }
        // A paused checkpoint has already consumed its previous no-progress window. Invoking
        // `run` again is the resume boundary, so grant a fresh progress window while preserving
        // the elapsed run deadline, model/tool history, receipts, and durable side-effect guards.
        if state.status == .paused {
            state.noProgressRounds = 0
        }
        state.status = .running
        state.stopReason = nil
        state.pausedByUser = nil
        state.contextFailure = nil
        try await emit("started", "Agent 运行开始 / 恢复")
        do {
            while true {
                if reply?.isInterrupted == true { throw CancellationError() }
                try Task.checkCancellation()
                // Flush every newly appended user/assistant/tool message before
                // handling another tool or taking any normal early-exit path.
                // This keeps Memory Engine as the complete audit transcript even
                // though it is composed only once per run/resume boundary.
                if let contextProvider, let memory = state.memory,
                   memory.syncedMessageCount < state.messages.count {
                    let synced = try await contextProvider.prepare(
                        checkpoint: snapshot(state), tools: visibleTools(state),
                        modelCapability: modelCapability!,
                        deadline: deadline, synchronizeOnly: true,
                        shouldPause: { false }, record: record
                    )
                    state = synced.checkpoint
                    if activeModelMessages != nil {
                        guard activeCheckpointMessageCount <= state.messages.count else {
                            throw AgentContextError.invalidHistory
                        }
                        activeModelMessages!.append(
                            contentsOf: state.messages[activeCheckpointMessageCount...]
                        )
                        activeCheckpointMessageCount = state.messages.count
                    }
                } else if state.memory != nil, contextProvider == nil {
                    throw AgentContextError.unavailable
                }
                if state.completionResult == nil, await shouldPause() {
                    state.status = .paused
                    state.pausedByUser = true
                    try await emit("paused", "已保存检查点，后续步骤暂停")
                    return snapshot(state)
                }
                guard remainingTime() > 0 else { throw AgentRuntimeError.timeout }
                if state.completionResult == nil, state.pendingCalls.isEmpty,
                   let completion = try await completionCheck() {
                    state.completionResult = completion
                    try await emit("completion_detected", "已收到本轮处理结果，无需再次调用模型")
                }
                if let completion = state.completionResult {
                    if let contextProvider {
                        let synced = try await contextProvider.prepare(checkpoint: snapshot(state), tools: visibleTools(state),
                            modelCapability: modelCapability!,
                            deadline: deadline, synchronizeOnly: true, shouldPause: shouldPause, record: record)
                        state = synced.checkpoint
                    } else if state.memory != nil { throw AgentContextError.unavailable }
                    state.status = .completed; state.result = completion
                    try await emit("completed", "本轮运行已结束")
                    try await contextProvider?.finalizeMemory()
                    return snapshot(state)
                }
                if !state.pendingCalls.isEmpty {
                    let call = state.pendingCalls[0]
                    let wasVisible = state.pendingToolNames?.contains(call.name) ?? true
                    let definition = wasVisible ? registry[call.name] : nil
                    var outcome: AgentToolOutcome
                    if let saved = state.receipts[call.id] { outcome = saved }
                    else if let definition {
                        let rejection: String?
                        if let feedback = definition.payloadRule?.rejection(call.arguments) {
                            rejection = feedback
                        } else {
                            do {
                                try AgentSchemaValidator.validate(arguments: call.arguments, schema: definition.schema)
                                rejection = nil
                            } catch { rejection = error.localizedDescription }
                        }
                        if let rejection {
                            let count = (state.invalidToolInputs?[call.name]?.count ?? 0) + 1
                            if state.invalidToolInputs == nil { state.invalidToolInputs = [:] }
                            let round = state.modelCalls
                            state.invalidToolInputs?[call.name] = .init(count: count, round: round)
                            outcome = .failure(count == 1 ? rejection :
                                "\(rejection) (\(call.name) × \(count)) 请修正参数或继续其他步骤，勿重复提交无效输入。")
                            state.receipts[call.id] = outcome
                            state.messages.append(.init(role: .tool, content: outcome.content, toolCallID: call.id))
                            state.pendingCalls.removeFirst()
                            if state.pendingCalls.isEmpty { state.pendingToolNames = nil }
                            try await emit("tool_rejected", "\(call.name)：\(outcome.content)")
                            continue
                        }
                        state.inFlightCallID = call.id
                        state.inFlightTool = .init(name: call.name, effect: definition.effect)
                        try await emit("tool_started", call.name) // Durable before execution.
                        if reply?.isInterrupted == true { throw CancellationError() }
                        do {
                            if call.name == Self.toolResultReadToolName {
                                outcome = Self.readToolResult(call: call, receipts: state.receipts)
                            } else {
                                outcome = try await withAgentTimeout(seconds: remainingTime()) { try await execute(call) }
                            }
                        } catch {
                            if error is CancellationError { throw error }
                            let interruption = if let runtimeError = error as? AgentRuntimeError,
                                                  case .timeout = runtimeError {
                                "工具在 Agent 剩余运行时限内没有返回（本次 Agent 总时限为 \(policy.runTimeoutSeconds) 秒）。工具结果可能不完整；请检查副作用后再重试。"
                            } else {
                                error.localizedDescription
                            }
                            if definition.effect == .billable || definition.effect == .write {
                                state.status = .needsReview
                                state.stopReason = "\(call.name) 执行中断：\(interruption)"
                                try await emit("needs_review", state.stopReason ?? interruption)
                                return snapshot(state)
                            }
                            outcome = .failure(interruption)
                        }
                    } else { outcome = .failure("工具不可用：\(call.name)。请选择本次提供的工具。") }

                    // Keep the complete result in the durable checkpoint receipt. Only the model
                    // projection is replaced with a reference when the per-result or current
                    // tool-batch budget is exceeded; tool_result_read pages the preserved receipt.
                    let persistedOutcome = outcome
                    let currentBatchCharacters = state.messages.reversed()
                        .prefix(while: {
                            $0.role == .tool || ($0.role == .system && $0.content.hasPrefix(Self.runtimeStateMarker))
                        })
                        .filter { $0.role == .tool }
                        .reduce(into: 0) { total, message in
                            total = total.saturatingAdding(message.content.unicodeScalars.count)
                        }
                    let signature = fingerprint(call)
                    // Full text already lives in receipts. Keep the comparison
                    // key bounded even when a provider returns megabytes.
                    let digest = outcome.content.utf8.count > 512 ? Self.sha256(outcome.content) : nil
                    let observation = digest.map { "sha256:" + $0 } ?? outcome.content
                    let unchanged = state.observations[signature] == observation
                    state.observations[signature] = observation
                    if unchanged { outcome.madeProgress = false }
                    if let reference = Self.pagedOutcomeReference(
                        outcome, call: call, currentBatchCharacters: currentBatchCharacters, digest: digest,
                        unchanged: unchanged && state.toolVisibility != nil && definition?.effect == .readOnly
                            && !outcome.isError && outcome.modelImage == nil && call.name != Self.toolResultReadToolName
                    ) {
                        outcome = reference
                        state.hasPagedToolResults = true
                    }
                    // Identical provider failures survive unrelated successful
                    // calls too. Preserve the original receipt for reconciliation.
                    if unchanged, outcome.isError, definition != nil, state.toolVisibility != nil {
                        let round = state.modelCalls
                        let count = (state.invalidToolInputs?[call.name]?.count ?? 1) + 1
                        if state.invalidToolInputs == nil { state.invalidToolInputs = [:] }
                        state.invalidToolInputs?[call.name] = .init(count: count, round: round)
                    }
                    state.receipts[call.id] = persistedOutcome
                    if state.toolVisibility != nil, let visibility = persistedOutcome.toolVisibility {
                        state.toolVisibility = visibility
                    }
                    state.callFingerprints[call.id] = signature
                    state.inFlightCallID = nil
                    state.messages.append(.init(role: .tool, content: outcome.content, toolCallID: call.id))
                    state.pendingCalls.removeFirst()
                    if state.pendingCalls.isEmpty { state.pendingToolNames = nil }
                    if !outcome.isError { state.invalidToolInputs?[call.name] = nil }
                    if outcome.madeProgress && !outcome.isError { state.noProgressRounds = 0 }
                    if definition?.effect == .terminal && !persistedOutcome.isError {
                        state.completionResult = persistedOutcome.content
                    }
                    try await emit(outcome.isError ? "tool_rejected" : "tool_completed", "\(call.name)：\(outcome.content.prefix(400))")
                    continue
                }
                if state.modelCalls >= policy.maximumModelCalls {
                    state.stopReason = "已达到设置中的模型调用上限 \(policy.maximumModelCalls)，未完成的操作需要人工确认。"
                    state.status = .limitReached; try await emit("limit_reached", "已达到设置中的模型调用上限 \(policy.maximumModelCalls)，未宣称业务完成")
                    return snapshot(state)
                }
                if let required = state.toolVisibility?.requiredName, state.noProgressRounds >= 3 {
                    state.stopReason = "待办调度没有完成必要步骤（\(required)）。"
                    state.contextFailure = .requiredTool
                    state.status = .paused
                    try await emit("required_tool_stalled", state.stopReason ?? "")
                    return snapshot(state)
                }
                if state.noProgressRounds >= policy.maximumNoProgressRounds {
                    state.stopReason = "连续无进展，已暂停。请检查工具错误或调整设置后继续。"
                    state.status = .paused; try await emit("no_progress", "连续无进展，已暂停。请检查工具错误或调整设置后继续。")
                    return snapshot(state)
                }
                let modelTools = visibleTools(state)
                var messages: [AgentMessage]
                let reusedActiveContext = activeModelMessages != nil
                if let contextProvider {
                    if activeModelMessages == nil {
                        let prepared = try await contextProvider.prepare(
                            checkpoint: snapshot(state), tools: modelTools,
                            modelCapability: modelCapability!,
                            deadline: deadline, synchronizeOnly: false,
                            shouldPause: shouldPause, record: record
                        )
                        state = prepared.checkpoint
                        activeModelMessages = prepared.messages
                        activeCheckpointMessageCount = state.messages.count
                    }
                    messages = activeModelMessages!
                } else {
                    guard state.memory == nil else { throw AgentContextError.unavailable }
                    messages = state.messages
                }
                if let modelCapability, modelCapability.contextWindowTokens > 0 {
                    let softLimit = modelCapability.contextWindowTokens - modelCapability.outputReserveTokens
                    var inputTokens = try AgentContextBudget.estimate(messages: messages, tools: modelTools)
                    // The active projection is intentionally stable throughout a tool loop, but
                    // newly appended tool results can consume the headroom reserved for recalled
                    // history. Ask Memory Engine for a smaller projection. Its
                    // compose path owns any required summary/compaction and preserves the exact
                    // live turn from the durable checkpoint.
                    if inputTokens > softLimit, !model.usesRuntimeCompaction, reusedActiveContext, let contextProvider {
                        try await emit(
                            "memory_recomposing",
                            "当前运行上下文接近窗口预算，正在重新组合 Memory Engine 上下文"
                        )
                        let prepared = try await contextProvider.prepare(
                            checkpoint: snapshot(state), tools: modelTools,
                            modelCapability: modelCapability,
                            deadline: deadline, synchronizeOnly: false,
                            shouldPause: shouldPause, record: record
                        )
                        state = prepared.checkpoint
                        activeModelMessages = prepared.messages
                        activeCheckpointMessageCount = state.messages.count
                        messages = prepared.messages
                        inputTokens = try AgentContextBudget.estimate(
                            messages: messages,
                            tools: modelTools
                        )
                    }
                    // Catalog limits guide recall. Only the provider knows the
                    // actual token count of tools, attachments and active messages.
                    if inputTokens > softLimit && model.usesServerSideCompaction {
                        try await emit(
                            "responses_compaction_pending",
                            "输入已超过 Memory 软预算（\(inputTokens)/\(softLimit) tokens），正在交由 Responses compaction 处理"
                        )
                    }
                }
                messages = Self.projectToolImages(messages, receipts: state.receipts)
                var observation: AgentLiveContext?
                var response: AgentMessage?
                for attempt in 0...policy.maximumRequestRetries {
                    try Task.checkCancellation()
                    if await shouldPause() {
                        state.status = .paused
                        state.pausedByUser = true
                        try await emit("paused", "已保存检查点，后续步骤暂停")
                        return snapshot(state)
                    }
                    guard state.modelCalls < policy.maximumModelCalls else { break }
                    state.modelCalls += 1
                    try await emit("model_request", "模型调用 \(state.modelCalls) / \(policy.maximumModelCalls)")
                    if !liveTools.isEmpty {
                        observation = try await contextProvider?.liveContext(beforeModel: true)
                    }
                    let requestMessages = messages + (observation?.content.map {
                        [AgentMessage(role: .user, content: $0)]
                    } ?? [])
                    let inactivityTimeout = min(Double(policy.requestTimeoutSeconds), remainingTime())
                    let telemetry = AgentModelAttemptTelemetry()
                    let attemptID = try reply?.beginAttempt()
                    do {
                        response = try await withAgentTimeout(seconds: remainingTime(), interrupt: reply?.proxyInWorker == true ? nil : reply) {
                            try await withAgentInactivityTimeout(seconds: inactivityTimeout) { markActivity in
                                try await model.stream(
                                    messages: requestMessages,
                                    tools: modelTools,
                                    timeout: inactivityTimeout,
                                    onEvent: { event in
                                        if let attemptID, reply?.receive(event, attempt: attemptID) == false { return }
                                        telemetry.record(event)
                                        markActivity()
                                        await onModelStreamEvent(event)
                                    }
                                )
                            }
                        }
                        if reply?.isInterrupted == true { throw CancellationError() }
                        try await emit("model_stream_completed", telemetry.detail)
                        break
                    } catch {
                        if reply?.isInterrupted == true { throw CancellationError() }
                        reply?.closeAttempt()
                        let telemetryDetail = telemetry.detail
                        let transient = AgentRuntimeError.isTransient(error)
                        let retryUnknownStreamError: Bool
                        if case .responsesStreamError("unknown") = error as? AgentRuntimeError {
                            retryUnknownStreamError = attempt == 0
                        } else {
                            retryUnknownStreamError = false
                        }
                        guard attempt < policy.maximumRequestRetries, transient || retryUnknownStreamError else {
                            try await emit(
                                Self.modelFailureKind(error),
                                "模型请求失败（\(telemetryDetail)）：\(error.localizedDescription)"
                            )
                            throw error
                        }
                        // Let the normal call-limit path finish immediately. There is
                        // no next inference to wait for when the budget is exhausted.
                        guard state.modelCalls < policy.maximumModelCalls else { break }
                        let retryNumber = attempt + 1
                        let normalDelay = Self.retryDelaySeconds(forRetry: retryNumber)
                        // A pair of immediate retries often hits the same outage. Respect the
                        // configured attempt count and keep short runs within their deadline.
                        let localDelay = Self.serviceUnavailable(error)
                            ? min(30, normalDelay * 4, max(normalDelay, Int(remainingTime() / 3)))
                            : normalDelay
                        // The provider's cooldown is a floor, even when the
                        // local backoff is capped by the remaining run budget.
                        let delaySeconds = max(localDelay, AgentRuntimeError.minimumRetryDelay(error) ?? 0)
                        guard remainingTime() > Double(delaySeconds) else {
                            let reason = AgentRuntimeError.minimumRetryDelay(error).map {
                                "模型服务要求至少等待 \($0) 秒，本轮剩余时间不足，已停止重试。"
                            }
                            try await emit(Self.modelFailureKind(error), reason ?? "模型请求失败，剩余时间不足以继续重试。")
                            if let reason { throw AgentRuntimeError.delayedModelRequest(detail: reason, minimumSeconds: delaySeconds) }
                            throw AgentRuntimeError.timeout
                        }
                        let reason = transient ? "暂时性模型请求失败" : "模型响应流返回未分类错误"
                        try await emit(
                            "model_retry",
                            "\(reason)（\(telemetryDetail)）；第 \(retryNumber) / \(policy.maximumRequestRetries) 次重试将在 \(delaySeconds) 秒后开始"
                        )
                        if let reply {
                            try await withAgentTimeout(seconds: remainingTime(), interrupt: reply) {
                                try await retrySleeper(.seconds(delaySeconds))
                            }
                        } else {
                            try await retrySleeper(.seconds(delaySeconds))
                        }
                    }
                }
                if reply?.isInterrupted == true { throw CancellationError() }
                guard let response else { continue }
                guard response.role == .assistant, response.toolCalls.count <= 32,
                      Set(response.toolCalls.map(\.id)).count == response.toolCalls.count,
                      response.toolCalls.allSatisfy({ !$0.id.isEmpty && state.receipts[$0.id] == nil }) else { throw AgentRuntimeError.invalidResponse }
                state.noProgressRounds += 1
                var accumulatedUsage = state.usage ?? AgentUsage()
                accumulatedUsage.add(response.usage)
                state.usage = accumulatedUsage
                // Only an uncommitted proposal can be refreshed. Do not inspect
                // prose, replay tools or spin on ordinary progress updates.
                if let observation, state.modelCalls < policy.maximumModelCalls,
                   response.toolCalls.contains(where: { liveTools.contains($0.name) }),
                   let latest = try await contextProvider?.liveContext(beforeModel: false),
                   latest.revisions != observation.revisions {
                    reply?.closeAttempt()
                    state.noProgressRounds = 0
                    try await emit("live_context_changed", "执行结果已更新，正在使用最新状态生成回复")
                    continue
                }
                // A provider may echo the entire projected input in its compaction
                // envelope. Retain it for this loop's next request, never for Memory
                // or restart. Normal responses keep the original append path.
                if activeModelMessages != nil,
                   observation?.content != nil || (reply != nil && messages.contains(where: {
                       $0.role == .system && $0.content.hasPrefix(AgentMessage.previousTurnMarker)
                   })),
                   let sanitized = try response.withoutTemporaryCompaction() {
                    activeModelMessages!.append(response)
                    state.messages.append(sanitized)
                    activeCheckpointMessageCount = state.messages.count
                } else {
                    state.messages.append(response)
                }
                if response.toolCalls.isEmpty, state.acceptsFinalReply == true {
                    state.completionResult = response.content
                } else if response.toolCalls.isEmpty {
                    let specificReminder = try await incompletionReminder()?
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    state.messages.append(.init(
                        role: .user,
                        content: specificReminder.flatMap { $0.isEmpty ? nil : $0 }
                            ?? "请根据已保存的业务状态继续调用工具；只有调用结束工具并通过业务校验才能结束。"
                    ))
                } else if response.toolCalls.count > 1 && response.toolCalls.contains(where: { registry[$0.name]?.effect == .terminal }) {
                    for call in response.toolCalls {
                        let rejection = AgentToolOutcome.failure("结束工具必须单独调用；本批次没有执行任何工具。")
                        state.receipts[call.id] = rejection
                        state.messages.append(.init(role: .tool, content: rejection.content, toolCallID: call.id))
                    }
                } else {
                    state.pendingCalls = response.toolCalls
                    state.pendingToolNames = state.toolVisibility.map { _ in modelTools.map(\.name) }
                }
                reply?.closeAttempt()
                try await emit("model_response", "收到 \(response.toolCalls.count) 个工具调用")
            }
        } catch {
            if reply?.isInterrupted == true {
                state.status = .superseded
                state.stopReason = nil
                return snapshot(state)
            }
            if let failure = error as? AgentContextPreparationFailure {
                state = failure.checkpoint; state.status = .paused
                state.stopReason = failure.reason
                try await emit("context_paused", failure.reason)
            } else {
                state.status = error is CancellationError || error is AgentContextError ? .paused : .failed
                state.stopReason = error.localizedDescription
                try await emit("stopped", error.localizedDescription)
            }
            return snapshot(state)
        }
    }

    private func fingerprint(_ call: AgentToolCall) -> String {
        if let data = call.arguments.data(using: .utf8), let value = try? JSONSerialization.jsonObject(with: data),
           let normalized = try? JSONSerialization.data(withJSONObject: value, options: [.sortedKeys]) {
            return call.name + ":" + String(decoding: normalized, as: UTF8.self)
        }
        return call.name + ":" + call.arguments
    }

    // Only a timeout inside the model request is resumable. A tool timeout
    // might already have changed external state and must keep its review path.
    private static func modelFailureKind(_ error: Error) -> String {
        if serviceUnavailable(error) { return "model_service_unavailable" }
        if (error as? URLError)?.code == .timedOut { return "model_request_timeout" }
        switch error as? AgentRuntimeError {
        case .timeout, .provider(408), .providerDetail(408, _): return "model_request_timeout"
        default: return "model_request_failed"
        }
    }

    private static func serviceUnavailable(_ error: Error) -> Bool {
        if let remote = error as? AgentRemoteCallbackError {
            // Older workers only carry a transient flag and the localized provider error.
            return remote.transient && (AgentRuntimeError.unavailableHTTPStatus(in: remote.detail) != nil
                || remote.detail.hasPrefix("模型请求暂时失败"))
        }
        switch error as? AgentRuntimeError {
        case .provider(let status), .providerDetail(let status, _):
            return AgentRuntimeError.unavailableHTTPStatuses.contains(status)
        case .delayedModelRequest(let detail, _):
            return AgentRuntimeError.unavailableHTTPStatus(in: detail) != nil || detail.hasPrefix("模型请求暂时失败")
        case .retryableModelRequest: return true
        default: return false
        }
    }

    static func retryDelaySeconds(forRetry retryNumber: Int) -> Int {
        guard retryNumber > 0 else { return 1 }
        return min(16, 1 << min(retryNumber - 1, 4))
    }

    private static let toolResultReadDefinition = AgentToolDefinition(
        name: toolResultReadToolName,
        description: "分页读取当前 Agent Run 中已完整保存的超大工具结果。按照 next_offset 连续读取并校验 sha256。",
        schema: Data(#"{"type":"object","properties":{"source_call_id":{"type":"string","minLength":1},"offset":{"type":"integer","minimum":0,"default":0},"limit":{"type":"integer","minimum":1,"maximum":8000,"default":8000}},"required":["source_call_id"],"additionalProperties":false}"#.utf8),
        effect: .readOnly
    )

    private struct ToolResultReadArguments: Decodable {
        let sourceCallID: String
        let offset: Int?
        let limit: Int?

        enum CodingKeys: String, CodingKey {
            case sourceCallID = "source_call_id"
            case offset
            case limit
        }
    }

    private static func pagedOutcomeReference(
        _ outcome: AgentToolOutcome,
        call: AgentToolCall,
        currentBatchCharacters: Int,
        digest: String?,
        unchanged: Bool
    ) -> AgentToolOutcome? {
        let characters = outcome.content.unicodeScalars.count
        let repeated = unchanged && characters > 512
        guard repeated || characters > inlineToolResultMaximumCharacters
                || currentBatchCharacters.saturatingAdding(characters)
                    > inlineToolResultBatchMaximumCharacters else {
            return nil
        }
        let descriptor: [String: Any] = [
            "type": "tool_result_reference",
            "source_call_id": call.id,
            "source_tool_name": call.name,
            "total_chars": characters,
            "sha256": digest ?? sha256(outcome.content),
            "read_tool": toolResultReadToolName,
            "max_page_chars": toolResultReadMaximumCharacters,
            "complete": false,
            "guidance": repeated ? "本次结果与上次完全相同。沿用已有证据，仅在需要原文时用 tool_result_read 按页读取。" : "完整结果已保存在当前 Agent Run。请从 offset=0 开始调用 tool_result_read，按 next_offset 顺序拼接 content，直到 complete=true，并校验 sha256。源结果没有被静默截断。",
        ]
        return .init(
            canonicalJSONString(descriptor),
            madeProgress: outcome.madeProgress,
            isError: outcome.isError
        )
    }

    private static func readToolResult(
        call: AgentToolCall,
        receipts: [String: AgentToolOutcome]
    ) -> AgentToolOutcome {
        guard let data = call.arguments.data(using: .utf8),
              let arguments = try? JSONDecoder().decode(ToolResultReadArguments.self, from: data) else {
            return .failure("tool_result_read 参数无效。")
        }
        guard arguments.sourceCallID != call.id else {
            return .failure("tool_result_read 不能读取自身尚未完成的结果。")
        }
        guard let source = receipts[arguments.sourceCallID] else {
            return .failure("当前 Agent Run 中不存在这个 source_call_id。")
        }
        let offset = arguments.offset ?? 0
        let limit = arguments.limit ?? toolResultReadMaximumCharacters
        let scalars = source.content.unicodeScalars
        let totalCharacters = scalars.count
        guard offset >= 0, offset <= totalCharacters,
              limit > 0, limit <= toolResultReadMaximumCharacters else {
            return .failure("tool_result_read 的 offset 或 limit 超出允许范围。")
        }
        let endOffset = min(totalCharacters, offset.saturatingAdding(limit))
        let start = scalars.index(scalars.startIndex, offsetBy: offset)
        let end = scalars.index(start, offsetBy: endOffset - offset)
        let complete = endOffset == totalCharacters
        let page: [String: Any] = [
            "source_call_id": arguments.sourceCallID,
            "content": String(scalars[start..<end]),
            "offset": offset,
            "returned_chars": endOffset - offset,
            "next_offset": complete ? NSNull() : endOffset,
            "total_chars": totalCharacters,
            "sha256": sha256(source.content),
            "complete": complete,
        ]
        return .init(canonicalJSONString(page))
    }

    private static func sha256(_ content: String) -> String {
        SHA256.hash(data: Data(content.utf8))
            .map { String(format: "%02x", $0) }
            .joined()
    }

    private static func canonicalJSONString(_ value: [String: Any]) -> String {
        guard JSONSerialization.isValidJSONObject(value),
              let data = try? JSONSerialization.data(withJSONObject: value, options: [.sortedKeys]) else {
            return #"{"error":"tool_result_reference_encoding_failed"}"#
        }
        return String(decoding: data, as: UTF8.self)
    }
}

private extension Int {
    func saturatingAdding(_ other: Int) -> Int {
        let (result, overflow) = addingReportingOverflow(other)
        return overflow ? .max : result
    }
}

/// Applies an inactivity timeout which is renewed whenever the stream reports transport
/// activity. The enclosing run deadline remains a separate absolute timeout.
func withAgentInactivityTimeout<T: Sendable>(
    seconds: Double,
    operation: @escaping @Sendable (@escaping @Sendable () -> Void) async throws -> T
) async throws -> T {
    guard seconds > 0 else { throw AgentRuntimeError.timeout }
    let race = AgentInactivityTimeoutRace<T>(seconds: seconds)
    return try await race.run(operation)
}

private final class AgentInactivityTimeoutRace<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private let seconds: Double
    private var continuation: CheckedContinuation<Value, Error>?
    private var pendingResult: Result<Value, Error>?
    private var operationTask: Task<Void, Never>?
    private var timerTask: Task<Void, Never>?
    private var timerGeneration = 0
    private var isResolved = false

    init(seconds: Double) { self.seconds = seconds }

    func run(
        _ operation: @escaping @Sendable (@escaping @Sendable () -> Void) async throws -> Value
    ) async throws -> Value {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                install(continuation)
                touch()
                let task = Task { [self] in
                    do {
                        let value = try await operation { self.touch() }
                        self.resolve(.success(value))
                    } catch {
                        self.resolve(.failure(error))
                    }
                }
                installOperation(task)
            }
        } onCancel: {
            resolve(.failure(CancellationError()))
        }
    }

    private func install(_ value: CheckedContinuation<Value, Error>) {
        lock.lock()
        if let pendingResult {
            self.pendingResult = nil
            lock.unlock()
            value.resume(with: pendingResult)
        } else {
            continuation = value
            lock.unlock()
        }
    }

    private func installOperation(_ task: Task<Void, Never>) {
        lock.lock()
        if isResolved {
            lock.unlock()
            task.cancel()
        } else {
            operationTask = task
            lock.unlock()
        }
    }

    private func touch() {
        lock.lock()
        guard !isResolved else { lock.unlock(); return }
        timerGeneration += 1
        let generation = timerGeneration
        let previous = timerTask
        let seconds = seconds
        timerTask = Task { [weak self] in
            do {
                try await Task.sleep(for: .seconds(seconds))
                self?.resolve(.failure(AgentRuntimeError.timeout), timer: generation)
            } catch {
                // Replaced by a later activity timer.
            }
        }
        lock.unlock()
        previous?.cancel()
    }

    private func resolve(_ result: Result<Value, Error>, timer: Int? = nil) {
        lock.lock()
        // A chunk can renew the timer right as the old deadline fires.
        // Check the generation and commit the timeout under the same lock.
        guard !isResolved, timer == nil || timer == timerGeneration else { lock.unlock(); return }
        isResolved = true
        let continuation = continuation
        self.continuation = nil
        if continuation == nil { pendingResult = result }
        let operationTask = operationTask
        let timerTask = timerTask
        self.operationTask = nil
        self.timerTask = nil
        lock.unlock()
        operationTask?.cancel()
        timerTask?.cancel()
        continuation?.resume(with: result)
    }
}

private final class AgentModelAttemptTelemetry: @unchecked Sendable {
    private let lock = NSLock()
    private let startedAt = Date()
    private var headersReceived = false
    private var firstActivityAt: Date?
    private var lastActivityAt: Date?
    private var activityEvents = 0
    private var activityBytes = 0
    private var completionObserved = false

    func record(_ event: AgentModelStreamEvent) {
        let now = Date()
        lock.lock()
        firstActivityAt = firstActivityAt ?? now
        lastActivityAt = now
        switch event {
        case let .activity(bytes):
            activityEvents += 1
            activityBytes += max(0, bytes)
        case .responseCreated:
            headersReceived = true
        case .completed:
            completionObserved = true
        case .textDelta, .toolCallDelta:
            break
        }
        lock.unlock()
    }

    var detail: String {
        lock.lock()
        defer { lock.unlock() }
        let first = firstActivityAt.map { String(format: "%.1fs", $0.timeIntervalSince(startedAt)) } ?? "none"
        let last = lastActivityAt.map { String(format: "%.1fs", $0.timeIntervalSince(startedAt)) } ?? "none"
        return "headers=\(headersReceived), first=\(first), last=\(last), chunks=\(activityEvents), bytes=\(activityBytes), completed=\(completionObserved)"
    }
}

/// Races an operation against a deadline without waiting for a losing child task to unwind.
///
/// A throwing task group cannot provide this guarantee: its scope waits for every child even
/// after `cancelAll()`. Some provider transports only observe cancellation after their socket
/// returns, which used to leave an Agent Run durably stuck at `model_request`. The losing task is
/// still cancelled, but the caller is released immediately so it can persist a terminal state.
public func withAgentTimeout<T: Sendable>(
    seconds: Double,
    operation: @escaping @Sendable () async throws -> T
) async throws -> T {
    try await withAgentTimeout(seconds: seconds, interrupt: nil, operation: operation)
}

package func withAgentTimeout<T: Sendable>(
    seconds: Double, interrupt: AgentReplyControl?,
    operation: @escaping @Sendable () async throws -> T
) async throws -> T {
    guard seconds > 0 else { throw AgentRuntimeError.timeout }
    let race = AgentTimeoutRace<T>()
    let token = interrupt?.onInterrupt { race.resolve(.failure(CancellationError())) }
    defer { if let token { interrupt?.remove(token) } }
    return try await withTaskCancellationHandler {
        try await withCheckedThrowingContinuation { continuation in
            race.install(continuation)
            let operationTask = Task {
                do {
                    if interrupt?.isInterrupted == true { throw CancellationError() }
                    race.resolve(.success(try await operation()))
                } catch {
                    race.resolve(.failure(error))
                }
            }
            let timeoutTask = Task {
                do {
                    try await Task.sleep(for: .seconds(seconds))
                    race.resolve(.failure(AgentRuntimeError.timeout))
                } catch {
                    // The winner cancels this timer. Its result was already delivered.
                }
            }
            race.installTasks(operationTask, timeoutTask)
        }
    } onCancel: {
        race.resolve(.failure(CancellationError()))
    }
}

private final class AgentTimeoutRace<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Value, Error>?
    private var pendingResult: Result<Value, Error>?
    private var tasks: [Task<Void, Never>] = []
    private var isResolved = false

    func install(_ continuation: CheckedContinuation<Value, Error>) {
        lock.lock()
        if let pendingResult {
            self.pendingResult = nil
            lock.unlock()
            continuation.resume(with: pendingResult)
        } else {
            self.continuation = continuation
            lock.unlock()
        }
    }

    func installTasks(_ tasks: Task<Void, Never>...) {
        lock.lock()
        if isResolved {
            lock.unlock()
            tasks.forEach { $0.cancel() }
        } else {
            self.tasks = tasks
            lock.unlock()
        }
    }

    func resolve(_ result: Result<Value, Error>) {
        lock.lock()
        guard !isResolved else {
            lock.unlock()
            return
        }
        isResolved = true
        let continuation = continuation
        self.continuation = nil
        if continuation == nil {
            pendingResult = result
        }
        let tasks = tasks
        self.tasks.removeAll()
        lock.unlock()

        tasks.forEach { $0.cancel() }
        continuation?.resume(with: result)
    }
}
