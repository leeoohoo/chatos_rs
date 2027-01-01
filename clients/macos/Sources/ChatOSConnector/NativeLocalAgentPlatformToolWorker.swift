import ChatOSCore
import Foundation
import OSLog

enum NativeLocalAgentPlatformToolPollingPolicy {
  static let activityWindow = Duration.seconds(15)
  static let pollInterval = Duration.milliseconds(250)

  static func shouldWake(forEventTypes eventTypes: [String]) -> Bool {
    eventTypes.contains { eventType in
      eventType == "tool_batch_requested"
        || eventType == "tool_invocation_approved"
        || eventType == "tool_claim_expired_requeued"
    }
  }

  static func shouldReleaseRunResources(forEventType eventType: String) -> Bool {
    LocalAgentEventRecord.terminalRunEvents.contains(eventType)
  }
}

public actor NativeLocalAgentPlatformToolWorker {
  private static let logger = Logger(
    subsystem: "com.chatos.swift-client",
    category: "LocalAgentToolLease"
  )

  private enum ClaimLeaseLoss: Sendable {
    case rejected
    case renewalUnavailable(String)
  }

  private enum ClaimExecutionResult: Sendable {
    case outcome(LocalAgentToolOutcome)
    case leaseLost(ClaimLeaseLoss)
  }

  private enum PollGroupResult: Sendable {
    case claimFinished(Bool)
    case refill
  }

  /// Owned by the worker actor. Only the fallback timer is interruptible.
  /// A wake during IPC stays pending until the next lookup starts.
  private struct PollWake {
    private(set) var pending = false
    private var timer: Task<Void, Never>?

    mutating func signal() {
      pending = true
      timer?.cancel()
    }

    mutating func consume() -> Bool {
      defer { pending = false }
      return pending
    }

    mutating func delay(for duration: Duration) -> Task<Void, Never> {
      let task = Task<Void, Never> { try? await Task.sleep(for: duration) }
      timer = task
      return task
    }

    mutating func reset() {
      timer?.cancel()
      timer = nil
      pending = false
    }
  }

  private let client: NativeLocalAgentToolClient
  private let executor: any NativeLocalAgentPlatformToolExecuting
  private let terminalStore: NativeLocalAgentTerminalStore?
  private let taskClient: NativeLocalAgentTaskClient?
  private let approvalHandler: (any NativeLocalAgentToolApprovalHandling)?
  private let eventHub: NativeLocalAgentEventHub?
  private let workerID: String
  private let claimLeaseDurationMilliseconds: UInt64
  private let claimHeartbeatInterval: Duration
  private let activityWindow: Duration
  private let pollInterval: Duration
  private let maximumConcurrentClaims: Int
  private var ownerUserID: String?
  private var generation = UUID()
  private var pollingTask: Task<Void, Never>?
  private var approvalTask: Task<Void, Never>?
  private var eventWakeTask: Task<Void, Never>?
  private var claimWake = PollWake()
  private var approvalWake = PollWake()
  private var terminating = false
  private var claimsInFlight = 0

  public init(
    host: any LocalAgentHostClientServicing,
    attachmentRootURL: URL,
    projects: NativeLocalProjectsService,
    connector: NativeLocalConnectorService,
    agentGroupChatService: NativeAgentGroupChatService? = nil,
    remoteConnectionProvider: (any NativeRemoteConnectionRuntimeProviding)? = nil,
    eventHub: NativeLocalAgentEventHub? = nil,
    workerID: String = "macos-platform-tool-worker",
    maximumConcurrentClaims: Int = NativeLocalAgentConcurrencyPolicy.adaptiveDefault
  ) {
    client = .init(host: host)
    let writeStore = NativeMCPCodeWriteStore()
    let terminalStore = NativeLocalAgentTerminalStore(terminal: .init(
      registryDirectory: attachmentRootURL.deletingLastPathComponent()
        .appendingPathComponent("ManagedTerminals", isDirectory: true)
    ), history: agentGroupChatService.map { .live(client: .init(host: host), groupChat: $0) })
    self.terminalStore = terminalStore
    taskClient = .init(host: host)
    executor = NativeLocalAgentPlatformToolExecutor(
      host: host,
      attachmentRootURL: attachmentRootURL,
      projectTools: NativeLocalAgentProjectToolExecutor(
        host: host,
        projects: projects,
        connector: connector,
        groupChat: agentGroupChatService,
        remoteConnectionProvider: remoteConnectionProvider,
        writeStore: writeStore,
        terminalStore: terminalStore
      ),
      attachmentWorkspaceResolver: NativeLocalAgentProjectContextResolver(
        host: host, projects: projects, connector: connector, groupChat: agentGroupChatService
      ),
      connector: connector,
      agentGroupChatService: agentGroupChatService
    )
    approvalHandler = NativeLocalAgentToolApprovalHandler(
      host: host,
      projects: projects,
      connector: connector,
      groupChat: agentGroupChatService,
      terminalStore: terminalStore,
      editEvidenceProvider: writeStore,
      decisionJournalURL: attachmentRootURL.deletingLastPathComponent()
        .appendingPathComponent("approval-writebacks.json", isDirectory: false)
    )
    self.eventHub = eventHub
    self.workerID = workerID
    claimLeaseDurationMilliseconds = 30_000
    claimHeartbeatInterval = .seconds(10)
    activityWindow = NativeLocalAgentPlatformToolPollingPolicy.activityWindow
    pollInterval = NativeLocalAgentPlatformToolPollingPolicy.pollInterval
    self.maximumConcurrentClaims = NativeLocalAgentConcurrencyPolicy.validated(
      maximumConcurrentClaims
    ) ?? NativeLocalAgentConcurrencyPolicy.adaptiveDefault
  }

  init(
    client: NativeLocalAgentToolClient,
    executor: any NativeLocalAgentPlatformToolExecuting,
    approvalHandler: (any NativeLocalAgentToolApprovalHandling)? = nil,
    eventHub: NativeLocalAgentEventHub? = nil,
    workerID: String = "macos-platform-tool-worker",
    claimLeaseDurationMilliseconds: UInt64 = 30_000,
    claimHeartbeatInterval: Duration = .seconds(10),
    activityWindow: Duration = NativeLocalAgentPlatformToolPollingPolicy.activityWindow,
    pollInterval: Duration = NativeLocalAgentPlatformToolPollingPolicy.pollInterval,
    maximumConcurrentClaims: Int = NativeLocalAgentConcurrencyPolicy.adaptiveDefault
  ) {
    self.client = client
    self.executor = executor
    terminalStore = nil
    taskClient = nil
    self.approvalHandler = approvalHandler
    self.eventHub = eventHub
    self.workerID = workerID
    self.claimLeaseDurationMilliseconds = claimLeaseDurationMilliseconds
    self.claimHeartbeatInterval = claimHeartbeatInterval
    self.activityWindow = activityWindow
    self.pollInterval = pollInterval
    self.maximumConcurrentClaims = NativeLocalAgentConcurrencyPolicy.validated(
      maximumConcurrentClaims
    ) ?? NativeLocalAgentConcurrencyPolicy.adaptiveDefault
  }

  public func configure(ownerUserID: String) async {
    try? await configure(ownerUserID: ownerUserID, externalMCPConfigs: [])
  }

  public func configure(
    ownerUserID: String,
    externalMCPConfigs: [NativeLocalAgentExternalMCPConfig],
    refreshing: Bool = false
  ) async throws {
    guard !terminating else { throw CancellationError() }
    if refreshing, self.ownerUserID == ownerUserID {
      // The control plane can refresh while a tool is executing. Replace the
      // external routes without destroying terminals, browsers or claim leases.
      try await executor.configureExternalMCPs(externalMCPConfigs)
      wake()
      return
    }
    let cancelledTasks = resetLocked()
    let token = generation
    await executor.reset()
    for task in cancelledTasks { await task.value }
    guard !terminating, generation == token else { throw CancellationError() }
    try await executor.configureExternalMCPs(externalMCPConfigs)
    guard !terminating, generation == token else { throw CancellationError() }
    self.ownerUserID = ownerUserID
    // A model can spend longer than the short bootstrap claim window before
    // publishing its first platform-tool batch. Subscribe immediately so that
    // late batches wake a fresh bounded poll instead of remaining unclaimed.
    startEventMonitoring(ownerUserID: ownerUserID)
    if let taskClient {
      await terminalStore?.reconcileRecoveredRuns(owner: ownerUserID, client: taskClient)
      guard !terminating, generation == token else { throw CancellationError() }
    }
    // The Rust scheduler and this native worker start independently. Keep a
    // short reconciliation window so Tasks materialized just after bootstrap
    // cannot leave their first platform tool invocation pending forever.
    wake()
  }

  public func reset() async {
    let cancelledTasks = resetLocked()
    await executor.reset()
    for task in cancelledTasks { await task.value }
  }

  /// Stop admitting new work first. Keep renewing issued claims until the
  /// Host has received their outcomes, including claims still crossing IPC.
  /// Never replay a command if a forced exit leaves its result unknown.
  @discardableResult
  public func prepareForTermination(timeout: Duration = .seconds(30)) async -> Bool {
    terminating = true
    claimWake.reset()
    approvalWake.reset()
    approvalTask?.cancel()
    eventWakeTask?.cancel()
    let deadline = ContinuousClock.now.advanced(by: timeout)
    while claimsInFlight > 0, ContinuousClock.now < deadline {
      do { try await Task.sleep(for: .milliseconds(25)) } catch { break }
    }
    if claimsInFlight > 0 {
      Self.logger.warning("Exiting with \(self.claimsInFlight) unfinished platform claims")
    }
    await terminalStore?.prepareToExit()
    return claimsInFlight == 0
  }

  /// Releases resources owned by a terminal Run before a retry creates its successor.
  /// Browser CDP owns an exclusive Chrome Bridge, so waiting for idle expiration would
  /// leave the replacement Run with a paired mode but no usable bridge backend.
  public func releaseRun(_ runID: String) async {
    await executor.release(runID: runID)
  }

  public func terminalActivities(runIDs: Set<String>) async -> [String: MessageTaskRunActivity] {
    guard ownerUserID != nil, !runIDs.isEmpty else { return [:] }
    return await terminalStore?.activities(runIDs: runIDs) ?? [:]
  }

  public func requestTerminalInspection(runID: String, terminalID: String) async -> Bool {
    guard ownerUserID != nil else { return false }
    return await terminalStore?.requestInspection(runID: runID, terminalID: terminalID) ?? false
  }

  /// Starts a bounded reconciliation poll. The account-scoped event listener
  /// remains active independently, so arbitrarily long model think time can
  /// still wake a fresh poll when the next platform-tool batch is published.
  public func wake() {
    guard !terminating, let ownerUserID else { return }
    startEventMonitoring(ownerUserID: ownerUserID)
    scheduleApprovalResolution(ownerUserID: ownerUserID)
    schedulePolling(ownerUserID: ownerUserID)
  }

  private func scheduleApprovalResolution(ownerUserID: String) {
    guard approvalHandler != nil else { return }
    guard approvalTask == nil else {
      approvalWake.signal()
      return
    }
    let token = generation
    let maximumIdleDuration = activityWindow
    approvalTask = Task { [weak self] in
      await self?.resolveApprovals(
        ownerUserID: ownerUserID,
        generation: token,
        maximumIdleDuration: maximumIdleDuration
      )
    }
  }

  private func resolveApprovals(
    ownerUserID: String,
    generation expectedGeneration: UUID,
    maximumIdleDuration: Duration
  ) async {
    let clock = ContinuousClock()
    var deadline = clock.now.advanced(by: maximumIdleDuration)
    var idleDelay = pollInterval
    defer {
      if generation == expectedGeneration {
        approvalTask = nil
        let restart = approvalWake.pending && !terminating
        approvalWake.reset()
        if restart { scheduleApprovalResolution(ownerUserID: ownerUserID) }
      }
    }
    while !terminating, !Task.isCancelled,
      generation == expectedGeneration, self.ownerUserID == ownerUserID
    {
      if approvalWake.consume() {
        deadline = clock.now.advanced(by: maximumIdleDuration)
        idleDelay = pollInterval
      }
      do {
        if try await approvalHandler?.resolveNextPending(ownerUserID: ownerUserID) == true {
          guard !terminating, !Task.isCancelled, generation == expectedGeneration else { return }
          // The decision has been written back. Do not require its event to make
          // progress. The Host still admits only eligible, approved claims.
          schedulePolling(ownerUserID: ownerUserID)
          idleDelay = pollInterval
          continue
        }
      } catch is CancellationError {
        return
      } catch let error as NativeLocalAgentApprovalDecisionJournalError {
        Self.logger.error("\(error.localizedDescription, privacy: .public)")
        return
      } catch {}
      guard !terminating, !Task.isCancelled, generation == expectedGeneration else { return }
      if approvalWake.pending { continue }
      guard maximumIdleDuration != .zero, clock.now < deadline else { return }
      await approvalWake.delay(for: idleDelay).value
      idleDelay = min(idleDelay * 2, .seconds(2))
    }
  }

  private func startEventMonitoring(ownerUserID: String) {
    guard !terminating, let eventHub else { return }
    let expectedGeneration = generation
    guard eventWakeTask == nil else { return }
    eventWakeTask = Task { [weak self, eventHub] in
      guard !Task.isCancelled else { return }
      await eventHub.configure(ownerUserID: ownerUserID)
      let updates = await eventHub.updates()
      for await update in updates {
        guard !Task.isCancelled else { return }
        guard update.ownerUserID == ownerUserID else { continue }
        await self?.handleEventUpdate(update, generation: expectedGeneration)
      }
    }
  }

  private func handleEventUpdate(_ update: NativeLocalAgentEventHub.Update, generation: UUID) async {
    guard !terminating, self.ownerUserID == update.ownerUserID, self.generation == generation else { return }
    guard case .events(let events) = update.kind else {
      // Initial subscription, reconnect or a dropped page: consult durable state.
      wake()
      return
    }
    var releasedRunIDs = Set<String>()
    for event in events where
      NativeLocalAgentPlatformToolPollingPolicy.shouldReleaseRunResources(
        forEventType: event.eventType
      ) && releasedRunIDs.insert(event.runID).inserted
    {
      guard !Task.isCancelled, self.generation == generation else { return }
      await executor.release(runID: event.runID)
    }
    // A replacement in this page can need its predecessor's exclusive bridge.
    guard !terminating, !Task.isCancelled, self.generation == generation else { return }
    let types = events.map(\.eventType)
    if types.contains("tool_batch_requested") {
      scheduleApprovalResolution(ownerUserID: update.ownerUserID)
    }
    if NativeLocalAgentPlatformToolPollingPolicy.shouldWake(forEventTypes: types) {
      schedulePolling(ownerUserID: update.ownerUserID)
    }
  }

  private func schedulePolling(ownerUserID: String) {
    guard pollingTask == nil else {
      claimWake.signal()
      return
    }
    let maximumIdleDuration = activityWindow
    let token = generation
    pollingTask = Task { [weak self] in
      await self?.poll(
        ownerUserID: ownerUserID,
        generation: token,
        maximumIdleDuration: maximumIdleDuration
      )
    }
  }

  private func poll(
    ownerUserID: String,
    generation expectedGeneration: UUID,
    maximumIdleDuration: Duration
  ) async {
    let clock = ContinuousClock()
    var deadline = clock.now.advanced(by: maximumIdleDuration)
    var idleDelay = pollInterval
    defer {
      if generation == expectedGeneration {
        pollingTask = nil
        let restart = claimWake.pending && !terminating
        claimWake.reset()
        if restart { schedulePolling(ownerUserID: ownerUserID) }
      }
    }
    await withTaskGroup(of: PollGroupResult.self) { group in
      var activeClaimCount = 0
      var refillPending = false
      while !terminating, !Task.isCancelled,
        generation == expectedGeneration, self.ownerUserID == ownerUserID
      {
        do {
          while activeClaimCount < maximumConcurrentClaims,
            !terminating, !Task.isCancelled, generation == expectedGeneration
          {
            if claimWake.consume() {
              deadline = clock.now.advanced(by: maximumIdleDuration)
              idleDelay = pollInterval
            }
            claimsInFlight += 1
            var handedOff = false
            defer { if !handedOff { claimsInFlight -= 1 } }
            guard let claim = try await client.claimNext(
              ownerUserID: ownerUserID,
              workerID: workerID,
              leaseDurationMilliseconds: claimLeaseDurationMilliseconds
            ) else { break }
            activeClaimCount += 1
            handedOff = true
            group.addTask { [weak self] in
              guard let self else { return .claimFinished(false) }
              return .claimFinished(
                await self.executeAndCommit(
                  ownerUserID: ownerUserID,
                  claim: claim,
                  generation: expectedGeneration
                ))
            }
          }
        } catch {
          // A one-shot pass joins issued commands without cancelling them.
          // With active work, a transient refill error must not leave the group
          // waiting only on a long command and unable to respond to new work.
          if maximumIdleDuration == .zero, !claimWake.pending { return }
        }
        guard !terminating, !Task.isCancelled, generation == expectedGeneration else { return }
        if activeClaimCount < maximumConcurrentClaims {
          if claimWake.pending { continue }
          if activeClaimCount == 0, clock.now >= deadline { return }
          // The same wake interrupts both idle backoff and the refill timer
          // while independent commands are running. Never cancel the group.
          if !refillPending {
            refillPending = true
            let delay = claimWake.delay(for: activeClaimCount == 0 ? idleDelay : pollInterval)
            if activeClaimCount == 0 { idleDelay = min(idleDelay * 2, .seconds(2)) }
            group.addTask {
              await delay.value
              return .refill
            }
          }
        }
        guard let result = await group.next() else { return }
        switch result {
        case .claimFinished(let committed):
          activeClaimCount -= 1
          if committed {
            idleDelay = pollInterval
          } else if maximumIdleDuration == .zero {
            return
          }
        case .refill:
          refillPending = false
        }
      }
    }
  }

  private func executeAndCommit(
    ownerUserID: String,
    claim: LocalAgentToolClaim,
    generation expectedGeneration: UUID
  ) async -> Bool {
    defer { claimsInFlight -= 1 }
    guard !Task.isCancelled, generation == expectedGeneration, self.ownerUserID == ownerUserID else { return false }
    guard
      let outcome = await executeWhileRenewing(
        ownerUserID: ownerUserID,
        claim: claim
      ),
      !Task.isCancelled,
      generation == expectedGeneration,
      self.ownerUserID == ownerUserID
    else { return false }
    do {
      _ = try await client.commit(
        ownerUserID: ownerUserID,
        claim: claim,
        outcome: outcome
      )
      return true
    } catch {
      return false
    }
  }

  private func executeWhileRenewing(
    ownerUserID: String,
    claim: LocalAgentToolClaim
  ) async -> LocalAgentToolOutcome? {
    if let preflightOutcome = claim.preflightOutcome {
      return preflightOutcome
    }
    let client = self.client
    let executor = self.executor
    let leaseDurationMilliseconds = claimLeaseDurationMilliseconds
    let heartbeatInterval = claimHeartbeatInterval
    let leaseDuration = Duration.milliseconds(Int64(min(
      leaseDurationMilliseconds,
      UInt64(Int64.max)
    )))
    let currentUnixMilliseconds = Int64(Date().timeIntervalSince1970 * 1_000)
    let initialLeaseRemaining = claim.invocation.claimUntilUnixMs.map {
      Duration.milliseconds(max(0, $0 - currentUnixMilliseconds))
    } ?? leaseDuration
    return await withTaskGroup(
      of: ClaimExecutionResult.self,
      returning: LocalAgentToolOutcome?.self
    ) { group in
      group.addTask {
        let execute: @Sendable () async -> LocalAgentToolOutcome = {
          await Self.execute(executor: executor, ownerUserID: ownerUserID, claim: claim)
        }
        guard let deadline = NativeRemoteCommandDeadline.forInvocation(claim.invocation) else {
          return .outcome(await execute())
        }
        return .outcome(await deadline.run(execute))
      }
      group.addTask {
        let clock = ContinuousClock()
        var knownValidUntil = clock.now.advanced(by: initialLeaseRemaining)
        var nextDelay = min(heartbeatInterval, initialLeaseRemaining)
        do {
          while !Task.isCancelled {
            try await Task.sleep(for: nextDelay)
            try Task.checkCancellation()
            do {
              let renewalStartedAt = clock.now
              guard try await client.renew(
                ownerUserID: ownerUserID,
                claim: claim,
                leaseDurationMilliseconds: leaseDurationMilliseconds
              ) else {
                return .leaseLost(.rejected)
              }
              // The Host starts the renewed lease while handling this call. Measuring from
              // request start is conservative and never overstates the known-valid window.
              knownValidUntil = renewalStartedAt.advanced(by: leaseDuration)
              nextDelay = min(heartbeatInterval, leaseDuration)
            } catch is CancellationError {
              throw CancellationError()
            } catch {
              let errorType = String(reflecting: type(of: error))
              let now = clock.now
              guard now < knownValidUntil else {
                return .leaseLost(.renewalUnavailable(errorType))
              }
              let remaining = now.duration(to: knownValidUntil)
              nextDelay = min(.milliseconds(250), remaining)
              Self.logger.warning(
                "Tool claim renewal temporarily unavailable; retrying before lease expiry. invocation=\(claim.invocation.invocationID, privacy: .public) error_type=\(errorType, privacy: .public)"
              )
            }
          }
        } catch is CancellationError {
          return .leaseLost(.renewalUnavailable("cancelled"))
        } catch {
          return .leaseLost(.renewalUnavailable(String(reflecting: type(of: error))))
        }
        return .leaseLost(.renewalUnavailable("heartbeat_stopped"))
      }

      guard let first = await group.next() else {
        group.cancelAll()
        return nil
      }
      group.cancelAll()
      switch first {
      case .outcome(let outcome): return outcome
      case .leaseLost(let reason):
        switch reason {
        case .rejected:
          Self.logger.error(
            "Tool claim renewal was rejected; cancelling execution. invocation=\(claim.invocation.invocationID, privacy: .public)"
          )
        case .renewalUnavailable(let errorType):
          Self.logger.error(
            "Tool claim could not be renewed before expiry; cancelling execution. invocation=\(claim.invocation.invocationID, privacy: .public) error_type=\(errorType, privacy: .public)"
          )
        }
        return nil
      }
    }
  }

  private static func execute(
    executor: any NativeLocalAgentPlatformToolExecuting,
    ownerUserID: String,
    claim: LocalAgentToolClaim
  ) async -> LocalAgentToolOutcome {
    do {
      let output = try await executor.execute(
        ownerUserID: ownerUserID,
        invocation: claim.invocation
      )
      if case let .object(values) = output,
         NativeLocalAgentPlatformToolCatalog.taskExecutionRemoteToolNames.contains(claim.invocation.toolName) {
        // The client has returned. Commit the observation exactly once and let the
        // current run reconcile the remote state. Never enqueue the command again.
        if claim.invocation.toolName == NativeRemoteCommandDeadline.toolName,
           values["timed_out"] == .bool(true) || values["exit_code"] == .number(255) {
          var detail = values
          let code = values["timed_out"] == .bool(true) ? NativeRemoteFailure.timeout : .unavailable
          detail["success"] = .bool(false)
          detail["error_code"] = .string(code.rawValue)
          detail["remote_completion"] = .string("unknown")
          detail["automatic_retry_safe"] = .bool(false)
          detail["timeout_seconds"] = .number(Double(NativeRemoteCommandDeadline.timeoutSeconds(claim.invocation)))
          return .failed(error: code.rawValue, detail: .object(detail))
        }
        if values["error_code"] == .string(NativeRemoteFailure.uncertain.rawValue) {
          return .needsReview(reason: NativeRemoteFailure.uncertain.localizedDescription, detail: output)
        }
        if values["is_error"] == .bool(true), case let .string(code) = values["error_code"] {
          return .failed(error: code, detail: output)
        }
      }
      // A known nonzero exit is a command result, never an ambiguous side effect.
      // Return the original streams and exit code so the model can interpret them.
      if case let .object(values) = output, values["success"] == .bool(false),
         ["execute_command", "process_wait", "process_poll", NativeRemoteCommandDeadline.toolName]
          .contains(claim.invocation.toolName) {
        let error = values["timed_out"] == .bool(true) ? "command_timed_out" : "command_exited_nonzero"
        return .failed(error: error, detail: output)
      }
      if case let .object(values) = output,
         values["is_error"] == .bool(true) || values["isError"] == .bool(true) {
        // A returned tool error is a known failure, unlike a thrown transport error
        // where a side effect may already have happened. Preserve its structured
        // output, but never commit it as a successful Skill activation.
        return .failed(error: "native_tool_reported_error", detail: output)
      }
      return .succeeded(output)
    } catch let rawFailure as NativeRemoteFailure {
      // A thrown read error is about this call. A returned job_status payload
      // above can still report an earlier, unconfirmed import.
      let prefix = NativeLocalAgentPlatformToolCatalog.remoteConnectionToolPrefix
      let name = claim.invocation.toolName
      let readOnly = name.hasPrefix(prefix)
        && NativeMCPRemoteConnectionController.readOnlyNames.contains(String(name.dropFirst(prefix.count)))
      let failure = readOnly ? rawFailure.forRead : rawFailure
      var fields: [String: LocalAgentJSONValue] = [
        "tool_name": .string(claim.invocation.toolName), "error_code": .string(failure.rawValue),
        "success": .bool(false), "message": .string(failure.localizedDescription),
      ]
      if failure == .launchFailed { fields["side_effects_started"] = .bool(false) }
      if failure == .uncertain { fields["automatic_retry_safe"] = .bool(false) }
      let detail = LocalAgentJSONValue.object(fields)
      return failure == .uncertain
        ? .needsReview(reason: failure.localizedDescription, detail: detail)
        : .failed(error: failure.rawValue, detail: detail)
    } catch {
      let summary = Self.safeErrorSummary(error)
      var fields: [String: LocalAgentJSONValue] = [
        "tool_name": .string(claim.invocation.toolName),
        "phase": .string("native_platform_execution"),
      ]
      if case .invalidTaskToolOptions? = error as? NativeLocalAgentPlatformToolError {
        fields["error_code"] = .string("invalid_task_tool_options")
      }
      let knownPreEffectFailure =
        (error as? NativeLocalAgentPlatformToolError)?.isKnownPreEffectFailure == true
        || error is NativeLocalAgentPluginInstallerToolError
      if knownPreEffectFailure { fields["side_effects_started"] = .bool(false) }
      let detail = LocalAgentJSONValue.object(fields)
      let requiresReview = claim.invocation.sideEffecting && !knownPreEffectFailure
      return requiresReview
        ? .needsReview(reason: summary, detail: detail)
        : .failed(error: summary, detail: detail)
    }
  }

  private func resetLocked() -> [Task<Void, Never>] {
    let tasks = [pollingTask, approvalTask].compactMap { $0 }
    generation = UUID()
    ownerUserID = nil
    pollingTask?.cancel()
    pollingTask = nil
    approvalTask?.cancel()
    approvalTask = nil
    eventWakeTask?.cancel()
    eventWakeTask = nil
    claimWake.reset()
    approvalWake.reset()
    return tasks
  }

  private static func safeErrorSummary(_ error: Error) -> String {
    let raw: String
    switch error {
    case let error as NativeLocalAgentPlatformToolError:
      raw = error.errorDescription ?? "Local platform tool failed."
    case let error as NativeLocalAgentAttachmentVaultError:
      raw = error.errorDescription ?? "Local attachment access failed."
    case let error as NativeLocalAgentAttachmentModelInputError:
      raw = error.errorDescription ?? "The image could not be prepared."
    case let NativeLocalAgentHostError.hostError(code, message, _) where code == "image_interpretation_failed":
      raw = message
    case let error as NativeLocalAgentPluginInstallerToolError:
      raw = error.errorDescription ?? "Plugin installer rejected the request."
    default:
      // Do not forward arbitrary native error descriptions. They can
      // contain filesystem paths, process arguments, or credentials.
      raw = "Local platform tool failed."
    }
    let lowered = raw.lowercased()
    let sensitive = ["authorization", "api_key", "apikey", "access_token", "password"]
    guard !sensitive.contains(where: lowered.contains) else {
      return "Local platform tool failed; sensitive details were hidden."
    }
    return String(raw.prefix(1_000))
  }
}

enum NativeLocalAgentPlatformToolError: LocalizedError, Equatable {
  case unsupportedTool
  case invalidArguments
  case invalidField(String)
  case invalidRunContext
  case invalidTaskToolOptions
  case attachmentNotAuthorized
  case projectUnavailable
  case projectToolRejected(String)
  case projectToolFailed
  case pluginInstallerRejected(String)
  case pluginInstallerFileOperationFailed(Int)
  case approvalRequired
  case capabilityNotSelected

  var errorDescription: String? {
    switch self {
    case .unsupportedTool: "The requested local platform tool is unavailable."
    case .invalidArguments: "The local platform tool arguments are invalid."
    case .invalidField(let field): "The local platform tool field is invalid: \(field)."
    case .invalidRunContext: "The local platform tool Run context is invalid."
    case .invalidTaskToolOptions: "The Task's saved tool configuration is invalid."
    case .attachmentNotAuthorized: "The attachment is not authorized for this conversation."
    case .projectUnavailable: "The project is unavailable for this conversation."
    case .projectToolRejected(let reason): reason
    case .projectToolFailed: "The project tool arguments or state are invalid."
    case .pluginInstallerRejected(let reason): "Plugin 安装失败：\(reason)"
    case .pluginInstallerFileOperationFailed(let code):
      "Plugin 安装文件操作失败（错误码 \(code)），旧安装已保留。"
    case .approvalRequired: "The project change requires approval before execution."
    case .capabilityNotSelected: "This Task did not select the requested capability."
    }
  }

  /// These failures are known to occur before a native mutation is committed. They are
  /// ordinary tool results that the model can correct, not evidence of an unknown side effect.
  var isKnownPreEffectFailure: Bool {
    switch self {
    case .projectToolFailed, .pluginInstallerFileOperationFailed:
      false
    case .unsupportedTool, .invalidArguments, .invalidField, .invalidRunContext, .invalidTaskToolOptions,
         .attachmentNotAuthorized, .projectUnavailable, .projectToolRejected,
         .pluginInstallerRejected, .approvalRequired, .capabilityNotSelected:
      true
    }
  }
}
