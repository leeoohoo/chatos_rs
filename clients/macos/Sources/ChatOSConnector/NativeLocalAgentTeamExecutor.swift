import ChatOSAgentRuntime
import ChatOSCore
import Foundation

struct NativeLocalAgentTeamExecutorOutcome: Sendable, Equatable {
  enum State: Sendable, Equatable {
    case completed
    case suspended
    case waitingForUser
    case needsReview
    case failed
  }

  let state: State
  let detail: String?
}
/// Starts Agent-team Todo work on the same durable Rust Local Agent Host used by normal Tasks.
/// Team boards, members, deliveries and progress remain native collaboration objects.
public actor NativeLocalAgentTeamExecutor {
  struct Configuration: Sendable {
    let ownerUserID: String
    let models: [String: LocalAgentModelConfigSnapshot]
    let capabilities: [String: LocalAgentCapabilityPolicySnapshot]
  }

  private let conversations: NativeLocalAgentConversationClient
  private let runtime: NativeLocalAgentRuntimeClient
  private let platformToolWorker: NativeLocalAgentPlatformToolWorker?
  private let connector: NativeLocalConnectorService?
  private let groupChatService: NativeAgentGroupChatService
  private var configuration: Configuration?

  public init(
    host: any LocalAgentHostClientServicing,
    groupChatService: NativeAgentGroupChatService,
    connector: NativeLocalConnectorService? = nil,
    platformToolWorker: NativeLocalAgentPlatformToolWorker? = nil
  ) {
    conversations = .init(host: host)
    runtime = .init(host: host)
    self.connector = connector
    self.groupChatService = groupChatService
    self.platformToolWorker = platformToolWorker
  }

  func configure(
    ownerUserID: String,
    bootstrap: NativeLocalAgentBootstrapResult
  ) throws {
    let models = Dictionary(uniqueKeysWithValues: bootstrap.modelSnapshots.map {
      ($0.modelConfigRef, $0)
    })
    guard !models.isEmpty,
      bootstrap.modelSnapshots.allSatisfy({ $0.ownerUserID == ownerUserID }),
      bootstrap.capabilitySnapshotsByModelConfigRef.keys.allSatisfy({ models[$0] != nil })
    else {
      throw NativeLocalAgentConversationServiceError.notConfigured
    }
    configuration = .init(
      ownerUserID: ownerUserID,
      models: models,
      capabilities: bootstrap.capabilitySnapshotsByModelConfigRef
    )
  }

  func reset() {
    configuration = nil
  }

  func execute(
    profile: LocalAgentProfile,
    room: ProjectAgentRoom,
    member: ProjectAgentRoomMember,
    delivery: ProjectAgentDelivery,
    todo: LocalAgentTodo,
    groupRun: LocalAgentGroupChatRun,
    resumeRequested: Bool = false
  ) async throws -> NativeLocalAgentTeamExecutorOutcome {
    let config = try await configured(ownerUserID: room.ownerUserID)
    guard delivery.lane == .executor,
      delivery.triggerKind == .todo,
      delivery.targetAgentID == profile.id,
      delivery.roomID == room.id,
      member.agentID == profile.id,
      member.roomID == room.id,
      todo.agentID == profile.id,
      todo.teamRoomID == room.id,
      groupRun.context.deliveryID == delivery.id,
      groupRun.context.agentID == profile.id,
      groupRun.context.roomID == room.id,
      groupRun.context.projectID == room.projectID,
      let model = config.models[groupRun.modelConfigID],
      let capability = config.capabilities[groupRun.modelConfigID]
    else {
      throw NativeLocalAgentPlatformToolError.invalidRunContext
    }

    let conversationID = "agent-team-executor-\(delivery.id)"
    let conversation = try await ensureConversation(
      ownerUserID: room.ownerUserID,
      conversationID: conversationID,
      title: "\(room.draft.name) · \(todo.title)"
    )
    let baseRunID = "agent-team-run-\(groupRun.id.uuidString.lowercased())"
    // Reconcile the latest deterministic Host Run after an app restart instead of creating a
    // duplicate turn. A conversation with N turns resumes attempt N; a fresh one starts at 1.
    let attempt = max(1, conversation.turns.count)
    try Task.checkCancellation()
    let hostRunID = attempt == 1 ? baseRunID : "\(baseRunID)-\(attempt)"
    let turnID = "agent-team-turn-\(groupRun.id.uuidString.lowercased())-\(attempt)"
    let hostRun: LocalAgentRunRecord
    if let existing = try await existingRun(
      ownerUserID: room.ownerUserID,
      runID: hostRunID
    ) {
      hostRun = try await resumeHostRunIfRequested(
        ownerUserID: room.ownerUserID,
        conversationID: conversationID,
        run: existing,
        resumeRequested: resumeRequested
      )
    } else {
      let language = groupRun.checkpoint.agentPromptLanguage
      let metadata = try messageMetadata(
        language: language,
        identity: groupRun.identity ?? AgentIdentitySnapshot(profile),
        profile: profile,
        room: room,
        member: member,
        delivery: delivery,
        todo: todo
      )
      var message = Self.initialPrompt(todo: todo, groupRun: groupRun, language: language)
      if let connector, todo.executionPlan.requiresExecution {
        let scope = AgentTaskToolScope(defaults: profile.draft.defaultPluginIDs,
          allowlist: member.draft.pluginAllowlist)
        message += await connector.taskCatalogSummary(owner: room.ownerUserID, scope: scope)
      }
      let mutation = try await conversations.startTurn(.init(
        ownerUserID: room.ownerUserID,
        conversationID: conversationID,
        expectedConversationVersion: conversation.conversation.version,
        conversationIfMissing: conversation.conversation.version == 1
          && conversation.turns.isEmpty
          ? .init(
            title: "\(room.draft.name) · \(todo.title)"
          )
          : nil,
        turnID: turnID,
        messageID: "agent-team-message-\(groupRun.id.uuidString.lowercased())-\(attempt)",
        runID: hostRunID,
        message: message,
        messageMetadata: metadata,
        modelConfigRef: model.modelConfigRef,
        modelConfigRevision: model.modelConfigRevision,
        capabilityPolicyRevision: capability.capabilityPolicyRevision,
        maxIterations: UInt32(min(10_000, max(2, groupRun.policy.maximumModelCalls)))
      ))
      await platformToolWorker?.wake()
      hostRun = try await runtime.run(
        ownerUserID: room.ownerUserID,
        runID: mutation.turn.runID
      )
    }

    let terminal: LocalAgentRunRecord
    do {
      terminal = try await waitForTerminal(
        ownerUserID: room.ownerUserID,
        run: hostRun
      )
    } catch is CancellationError {
      let detail = try? await conversations.context(
        ownerUserID: room.ownerUserID,
        conversationID: conversationID
      )
      if let turn = detail?.turns.first(where: { $0.runID == hostRunID }) {
        _ = try? await conversations.cancelTurn(
          ownerUserID: room.ownerUserID,
          conversationID: conversationID,
          expectedConversationVersion: detail?.conversation.version ?? 0,
          turnID: turn.turnID,
          expectedRunVersion: nil,
          reason: "Agent team delivery cancelled"
        )
      }
      throw CancellationError()
    }
    let store = try await groupChatService.store()
    let currentDelivery = try await store.delivery(
      ownerUserID: room.ownerUserID,
      deliveryID: delivery.id
    )
    let currentTodo = try await store.todoForDelivery(
      ownerUserID: room.ownerUserID,
      deliveryID: delivery.id
    )
    if currentDelivery?.status == .completed || currentDelivery?.status == .cancelled {
      let detail = Self.nonempty(currentTodo?.result)
        ?? Self.nonempty(currentTodo?.blockedReason)
        ?? Self.nonempty(terminal.terminalOutcome?.conversationDisplayText)
      return .init(state: .completed, detail: detail)
    }
    switch terminal.status {
    case "succeeded":
      // A successful final model reply is the assignee's result. The explicit
      // completion, block and cancellation paths above always take precedence.
      guard currentDelivery?.status == .running, currentTodo?.id == todo.id else {
        throw AgentGroupChatError.conflict
      }
      let result = Self.finalReply(terminal.terminalOutcome)
      let provider = try await LocalAgentRelayMCPServer(service: groupChatService)
        .connect(context: groupRun.context)
      try await provider.finishFinalReply(result ?? "")
      return .init(state: .completed, detail: result)
    case "needs_review":
      return .init(
        state: .needsReview,
        detail: Self.nonempty(terminal.terminalOutcome?.conversationDisplayText)
          ?? "团队 Executor 的当前步骤已中断，需要确认后重试。"
      )
    case "waiting_user":
      return .init(state: .waitingForUser, detail: "等待需求调研或方案决定。")
    case "paused":
      return .init(
        state: .suspended,
        detail: Self.nonempty(terminal.terminalOutcome?.conversationDisplayText)
          ?? "团队 Executor 已暂停，等待恢复或检查。"
      )
    case "cancelled":
      return .init(state: .suspended, detail: "团队 Executor Host Run 已取消。")
    default:
      return .init(
        state: .failed,
        detail: Self.nonempty(terminal.terminalOutcome?.conversationDisplayText)
          ?? "团队 Executor Host Run 失败。"
      )
    }
  }

  // shortcut: poll startup configuration for 60 seconds, replace when bootstrap exposes readiness events.
  func configured(
    ownerUserID: String,
    timeout: Duration = .seconds(60)
  ) async throws -> Configuration {
    let deadline = ContinuousClock.now.advanced(by: timeout)
    while true {
      if let configuration, configuration.ownerUserID == ownerUserID {
        return configuration
      }
      try Task.checkCancellation()
      guard ContinuousClock.now < deadline else {
        throw NativeLocalAgentConversationServiceError.notConfigured
      }
      try await Task.sleep(for: .milliseconds(100))
    }
  }

  /// Reconcile an existing Run on startup; only an explicit recovery action resumes it.
  func resumeHostRunIfRequested(
    ownerUserID: String,
    conversationID: String,
    run: LocalAgentRunRecord,
    resumeRequested: Bool
  ) async throws -> LocalAgentRunRecord {
    guard resumeRequested, ["paused", "needs_review"].contains(run.status) else { return run }
    let detail = try await conversations.context(
      ownerUserID: ownerUserID, conversationID: conversationID
    )
    guard run.ownerUserID == ownerUserID,
      run.ownerEntityType == "conversation_turn",
      let turn = detail.turns.first(where: { $0.runID == run.runID }),
      turn.turnID == run.ownerEntityID else {
      throw NativeLocalAgentPlatformToolError.invalidRunContext
    }
    _ = try await conversations.resumeTurn(.init(
      ownerUserID: ownerUserID,
      conversationID: conversationID,
      expectedConversationVersion: detail.conversation.version,
      turnID: turn.turnID,
      expectedRunVersion: run.version,
      messageID: "agent-team-resume-\(UUID().uuidString.lowercased())",
      message: "继续当前 Todo，从已保存的任务进度和工具结果恢复。",
      messageMetadata: .object(["source": .string("human_team_run_resume")])
    ), expectedRunStatus: run.status, reason: "human_team_run_resume")
    await platformToolWorker?.wake()
    return try await runtime.run(ownerUserID: ownerUserID, runID: run.runID)
  }

  private func ensureConversation(
    ownerUserID: String,
    conversationID: String,
    title: String
  ) async throws -> LocalAgentConversationDetail {
    do {
      let existing = try await conversations.get(
        ownerUserID: ownerUserID,
        conversationID: conversationID
      )
      guard existing.conversation.resource == nil else {
        throw NativeLocalAgentPlatformToolError.invalidRunContext
      }
      return existing
    } catch let error as NativeLocalAgentHostError {
      guard case let .hostError(code, _, _) = error, code == "not_found" else { throw error }
    }
    // A fresh team executor conversation is inserted by start_conversation_turn in the
    // same database transaction as its first Turn. Keeping creation and start in one Host
    // command prevents a Host restart or package replacement from leaving a durable gap.
    return .init(
      conversation: .init(
        conversationID: conversationID,
        ownerUserID: ownerUserID,
        title: title,
        resource: nil,
        version: 1,
        createdAtUnixMs: 0,
        updatedAtUnixMs: 0
      ),
      turns: [],
      messages: [],
      attachments: []
    )
  }

  private func existingRun(
    ownerUserID: String,
    runID: String
  ) async throws -> LocalAgentRunRecord? {
    do {
      return try await runtime.run(ownerUserID: ownerUserID, runID: runID)
    } catch let error as NativeLocalAgentHostError {
      guard case let .hostError(code, _, _) = error, code == "not_found" else { throw error }
      return nil
    }
  }

  private func waitForTerminal(
    ownerUserID: String,
    run initial: LocalAgentRunRecord
  ) async throws -> LocalAgentRunRecord {
    var run = initial
    var cursor = try await runtime.latestEventCursor(ownerUserID: ownerUserID)
    while !Self.isTerminal(run.status) {
      try Task.checkCancellation()
      let page = try await runtime.waitEvents(
        ownerUserID: ownerUserID,
        afterCursor: cursor,
        timeoutMilliseconds: 20_000,
        payloadMode: .routing
      )
      cursor = page.nextCursor
      run = try await runtime.run(ownerUserID: ownerUserID, runID: run.runID)
    }
    return run
  }

  static func finalReply(_ outcome: LocalAgentJSONValue?) -> String? {
    if case let .string(text)? = outcome { return nonempty(text) }
    guard case let .object(fields)? = outcome,
          case let .string(text)? = fields["content"],
          fields["error"] == nil || fields["error"] == .null else { return nil }
    return nonempty(text)
  }

  private static func isTerminal(_ status: String) -> Bool {
    ["succeeded", "failed", "cancelled", "waiting_user", "paused", "needs_review"]
      .contains(status)
  }

  private static func nonempty(_ value: String?) -> String? {
    guard let value else { return nil }
    let normalized = value.trimmingCharacters(in: .whitespacesAndNewlines)
    return normalized.isEmpty ? nil : normalized
  }

  private func messageMetadata(
    language: ChatOSLanguage,
    identity: AgentIdentitySnapshot,
    profile: LocalAgentProfile,
    room: ProjectAgentRoom,
    member: ProjectAgentRoomMember,
    delivery: ProjectAgentDelivery,
    todo: LocalAgentTodo
  ) throws -> LocalAgentJSONValue {
    let capabilities = todo.executionPlan.effectiveBuiltinCapabilities
    let plugins = try todo.executionPlan.plugins.map { plugin -> LocalAgentJSONValue in
      guard !plugin.pluginKey.isEmpty,
        !plugin.releaseID.isEmpty,
        !plugin.version.isEmpty,
        !plugin.artifactSHA256.isEmpty
      else {
        throw NativeLocalAgentPlatformToolError.invalidRunContext
      }
      return .object([
        "installationId": .string(plugin.pluginID),
        "pluginId": .string(plugin.pluginKey),
        "componentKey": .string(plugin.componentKey),
        "componentRevision": .string(plugin.releaseID),
        "releaseId": .string(plugin.releaseID),
        "releaseDigest": .string(plugin.artifactSHA256),
        "manifestVersion": .string(plugin.version),
        "displayName": .string(plugin.displayName),
        "reason": .string(plugin.reason),
      ])
    }
    return .object([
      "prompt_language": .string(language.rawValue),
      "source": .string("native_agent_team"),
      "agent_thinking_level": .string(identity.thinkingLevel ?? "auto"),
      "agent_execution_context": .object([
        "schema_version": .number(2),
        "room_id": .string(room.id),
        "agent_id": .string(profile.id),
        "agent_name": .string(identity.name),
        "role_prompt": .string(identity.role),
        "default_plugin_ids": .array(profile.draft.defaultPluginIDs.map(LocalAgentJSONValue.string)),
        "default_skill_ids": .array(profile.draft.defaultSkillIDs.map(LocalAgentJSONValue.string)),
        "permission_ids": .array(profile.draft.permissionIDs.map(LocalAgentJSONValue.string)),
        "project_id": .string(room.projectID),
        "team_name": .string(room.draft.name),
        "team_goal": .string(room.draft.goal),
        "team_role": .string(member.draft.role),
        "team_responsibility": .string(member.draft.responsibility),
        "is_project_manager": .bool(room.projectManagerAgentID == profile.id),
      ]),
      "agent_team_execution": .object([
        "schema_version": .number(1),
        "delivery_lane": .string("executor"),
        "trigger_kind": .string("todo"),
        "delivery_id": .string(delivery.id),
        "todo_id": .string(todo.id),
        "team_id": .string(room.id),
        "agent_id": .string(profile.id),
        "project_id": .string(room.projectID),
        "execution_plan": .object([
          "requires_execution": .bool(todo.executionPlan.requiresExecution),
          "builtin_capabilities": .array(
            capabilities.map { .string($0.rawValue) }
          ),
          "plugins": .array(plugins),
        ]),
      ]),
    ])
  }

  private static func initialPrompt(
    todo: LocalAgentTodo,
    groupRun: LocalAgentGroupChatRun,
    language: ChatOSLanguage
  ) -> String {
    let hookContext = groupRun.checkpoint.messages.compactMap { message -> String? in
      guard message.role == .system,
        message.content.contains("\"type\":\"trusted_plugin_hook_context\"")
      else { return nil }
      return message.content
    }.joined(separator: "\n")
    let prompt = LocalAgentPromptCatalog.render(.taskTeam, language: language, values: [
      "title": todo.title, "detail": todo.detail,
    ])
    guard !hookContext.isEmpty else { return prompt }
    return prompt + "\n\n" + LocalAgentPromptCatalog.render(
      .taskHook, language: language, values: ["context": hookContext]
    )
  }
}
