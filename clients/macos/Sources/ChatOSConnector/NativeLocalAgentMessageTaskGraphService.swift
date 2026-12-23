import ChatOSCore
import Foundation

public actor NativeLocalAgentMessageTaskGraphService: MessageTaskGraphServicing {
    private struct TerminalRunCacheEntry: Sendable {
        let taskUpdatedAt: Date?
        let run: MessageTaskRun
    }

    let client: NativeLocalAgentTaskClient
    let toolClient: NativeLocalAgentToolClient
    let controlPlane: NativeLocalAgentControlPlaneClient
    private let beforeRetry: @Sendable (String) async -> Void
    private let afterRetry: @Sendable () async -> Void
    private let afterCancel: @Sendable (String) async -> Void
    private let pendingUserApprovalIDs: @Sendable () async -> Set<String>
    private let pluginActivities: @Sendable (Set<String>) async -> [String: MessageTaskRunActivity]
    private let terminalActivities: @Sendable (Set<String>) async -> [String: MessageTaskRunActivity]
    private var ownerUserID: String?
    private(set) var ownerGeneration = UUID()
    private var terminalRunCache: [String: TerminalRunCacheEntry] = [:]

    public init(
        host: any LocalAgentHostClientServicing,
        beforeRetry: @escaping @Sendable (String) async -> Void = { _ in },
        afterRetry: @escaping @Sendable () async -> Void = {},
        afterCancel: @escaping @Sendable (String) async -> Void = { _ in },
        pendingUserApprovalIDs: @escaping @Sendable () async -> Set<String> = { [] },
        pluginActivities: @escaping @Sendable (Set<String>) async -> [String: MessageTaskRunActivity] = { _ in [:] },
        terminalActivities: @escaping @Sendable (Set<String>) async -> [String: MessageTaskRunActivity] = { _ in [:] }
    ) {
        self.client = NativeLocalAgentTaskClient(host: host)
        self.toolClient = NativeLocalAgentToolClient(host: host)
        self.controlPlane = NativeLocalAgentControlPlaneClient(host: host)
        self.beforeRetry = beforeRetry
        self.afterRetry = afterRetry
        self.afterCancel = afterCancel
        self.pendingUserApprovalIDs = pendingUserApprovalIDs
        self.pluginActivities = pluginActivities
        self.terminalActivities = terminalActivities
    }

    public func configure(ownerUserID: String) {
        if self.ownerUserID != ownerUserID {
            ownerGeneration = UUID()
            terminalRunCache.removeAll()
        }
        self.ownerUserID = ownerUserID
    }

    public func reset() {
        ownerGeneration = UUID()
        ownerUserID = nil
        terminalRunCache.removeAll()
    }

    public func fetchGraph(
        messageID: String,
        lookup: MessageTaskLookup?
    ) async throws -> MessageTaskGraphSnapshot {
        try await readWorkspaceGraph(messageID: messageID, lookup: lookup).graph
    }

    public func readWorkspaceGraph(
        messageID: String,
        lookup: MessageTaskLookup?
    ) async throws -> MessageTaskGraphRead {
        let generation = ownerGeneration
        guard let graph = try await messageGraph(lookup: lookup) else {
            let graphs = try await matchingGraphs(lookup: lookup)
            let snapshot = await addingTerminalResults(mapGraphs(graphs, messageID: messageID, lookup: lookup))
            return MessageTaskGraphRead(graph: snapshot)
        }
        let owner = try requireOwner()
        guard generation == ownerGeneration,
              graph.sourceConversationID == lookup?.sessionID,
              graph.sourceTurnID == lookup?.turnID,
              graph.nodes.allSatisfy({ $0.task.ownerUserID == owner }) else {
            throw NativeLocalAgentHostError.invalidResponse
        }
        let snapshot = try await workspaceSnapshot(graph, messageID: messageID, lookup: lookup)
        guard generation == ownerGeneration else { throw CancellationError() }
        return MessageTaskGraphRead(
            graph: snapshot,
            inspector: NativeWorkspaceInspectorReader(
                service: self, graph: graph, owner: owner, generation: generation, messageID: messageID, lookup: lookup
            )
        )
    }

    private func workspaceSnapshot(
        _ graph: LocalAgentMessageTaskGraph, messageID: String, lookup: MessageTaskLookup?
    ) async throws -> MessageTaskGraphSnapshot {
        guard graph.nodes.allSatisfy(\.hasEmbeddedLatestRun) else {
            let snapshot = mapMessageGraph(
                graph,
                messageID: messageID,
                lookup: lookup,
                pendingApprovals: []
            )
            return await addingTerminalResults(snapshot)
        }
        let activeRunIDs = Set(graph.nodes.compactMap { node in
            node.linkedRun.flatMap { Self.isTerminal($0.status) ? nil : $0.runID }
        })
        let owner = try requireOwner()
        async let pendingApprovalsRequest = loadPendingApprovals(
            ownerUserID: owner,
            required: !activeRunIDs.isEmpty
        )
        async let pluginActivitiesRequest = liveActivities(activeRunIDs)
        let (pendingApprovals, livePluginActivities) = await (
            pendingApprovalsRequest,
            pluginActivitiesRequest
        )
        let snapshot = mapMessageGraph(
            graph,
            messageID: messageID,
            lookup: lookup,
            pendingApprovals: pendingApprovals,
            livePluginActivities: livePluginActivities
        )
        return applyingDependencyPresentations(to: snapshot)
    }

    private func addingTerminalResults(_ snapshot: MessageTaskGraphSnapshot) async -> MessageTaskGraphSnapshot {
        guard let owner = ownerUserID else { return snapshot }
        var result = snapshot
        if terminalRunCache.count > 500 { terminalRunCache.removeAll() }
        var runsToFetch: [(taskID: String, runID: String)] = []
        for index in result.nodes.indices {
            let task = result.nodes[index].task
            let isTerminal = ["succeeded", "completed", "failed", "blocked"].contains(
                task.status ?? ""
            )
            guard isTerminal || task.isActive, let runID = task.lastRunID else { continue }
            if isTerminal,
               let cached = terminalRunCache[task.id],
               cached.taskUpdatedAt == task.updatedAt,
               cached.run.id == runID {
                result.nodes[index].task = task.merging(run: cached.run)
            } else {
                runsToFetch.append((task.id, runID))
            }
        }

        let activeTaskIDs = Set(result.nodes.lazy.filter { $0.task.isActive }.map(\.task.id))
        async let pendingApprovalsRequest = loadPendingApprovals(
            ownerUserID: owner,
            required: runsToFetch.contains { activeTaskIDs.contains($0.taskID) }
        )
        // A graph can contain many sibling Tasks. Fetch linked Runs with bounded
        // concurrency; serial N+1 IPC delayed first paint, while an unbounded fan-out
        // would overload the Host on unusually large graphs.
        let fetchedRuns = await Self.fetchLinkedRuns(
            client: client,
            ownerUserID: owner,
            runs: runsToFetch
        )
        let activeRunIDs = Set(fetchedRuns.values.lazy
            .filter { !Self.isTerminal($0.status) }
            .map(\.runID))
        async let pluginActivitiesRequest = liveActivities(activeRunIDs)
        let (pendingApprovals, livePluginActivities) = await (
            pendingApprovalsRequest,
            pluginActivitiesRequest
        )

        for index in result.nodes.indices {
            let task = result.nodes[index].task
            let isTerminal = ["succeeded", "completed", "failed", "blocked"].contains(
                task.status ?? ""
            )
            guard let run = fetchedRuns[task.id] else { continue }
            let mapped = mapRun(
                run,
                pendingApprovals: pendingApprovals,
                livePluginActivity: livePluginActivities[run.runID]
            )
            result.nodes[index].task = task.merging(run: mapped)
            if isTerminal {
                terminalRunCache[task.id] = TerminalRunCacheEntry(
                    taskUpdatedAt: task.updatedAt,
                    run: mapped
                )
            }
        }
        return applyingDependencyPresentations(to: result)
    }

    private static func fetchLinkedRuns(
        client: NativeLocalAgentTaskClient,
        ownerUserID: String,
        runs: [(taskID: String, runID: String)]
    ) async -> [String: LocalAgentRunRecord] {
        let maximumConcurrentRequests = 8
        return await withTaskGroup(
            of: (String, LocalAgentRunRecord?).self,
            returning: [String: LocalAgentRunRecord].self
        ) { group in
            var iterator = runs.makeIterator()
            for _ in 0..<min(maximumConcurrentRequests, runs.count) {
                guard let linked = iterator.next() else { break }
                group.addTask {
                    await Self.fetchLinkedRun(client: client, ownerUserID: ownerUserID, linked: linked)
                }
            }
            var resultsByTaskID: [String: LocalAgentRunRecord] = [:]
            while let (taskID, result) = await group.next() {
                resultsByTaskID[taskID] = result
                guard let linked = iterator.next() else { continue }
                group.addTask {
                    await Self.fetchLinkedRun(client: client, ownerUserID: ownerUserID, linked: linked)
                }
            }
            return resultsByTaskID
        }
    }

    private static func fetchLinkedRun(
        client: NativeLocalAgentTaskClient,
        ownerUserID: String,
        linked: (taskID: String, runID: String)
    ) async -> (String, LocalAgentRunRecord?) {
        guard let run = try? await client.run(ownerUserID: ownerUserID, runID: linked.runID),
              run.ownerUserID == ownerUserID,
              run.ownerEntityType == "task",
              run.ownerEntityID == linked.taskID else {
            return (linked.taskID, nil)
        }
        return (linked.taskID, run)
    }

    func loadPendingApprovals(
        ownerUserID: String,
        required: Bool
    ) async -> [LocalAgentToolInvocationRecord] {
        guard required else { return [] }
        // A durable approval can still be undergoing automatic policy checks.
        // Only show "waiting for approval" if the user has a matching prompt.
        let prompts = await pendingUserApprovalIDs()
        guard !prompts.isEmpty else { return [] }
        let pending = (try? await toolClient.pendingApprovals(ownerUserID: ownerUserID, limit: 100)) ?? []
        return pending.filter { prompts.contains($0.invocationID) }
    }

    private func applyingDependencyPresentations(
        to snapshot: MessageTaskGraphSnapshot
    ) -> MessageTaskGraphSnapshot {
        var result = snapshot
        let tasksByID = Dictionary(uniqueKeysWithValues: result.nodes.map { ($0.task.id, $0.task) })
        for index in result.nodes.indices {
            let previousReferences = Dictionary(uniqueKeysWithValues:
                result.nodes[index].task.prerequisiteTasks.map { ($0.id, $0) })
            result.nodes[index].task.prerequisiteTasks = result.nodes[index].task
                .prerequisiteTaskIDs.map { prerequisiteID in
                    guard let prerequisite = tasksByID[prerequisiteID] else {
                        return previousReferences[prerequisiteID]
                            ?? MessageTaskReference(id: prerequisiteID)
                    }
                    return MessageTaskReference(
                        id: prerequisite.id,
                        title: prerequisite.title,
                        status: prerequisite.status,
                        resultStatus: prerequisite.lastRun?.acceptanceReport?.resultStatus,
                        displayStatus: prerequisite.presentationStatus.rawValue
                    )
                }
        }
        return result
    }

    public func fetchTask(
        messageID _: String,
        taskID: String,
        lookup: MessageTaskLookup?
    ) async throws -> MessageTask {
        try await loadTask(taskID, lookup: lookup).task
    }

    public func fetchTaskProcess(
        taskID: String,
        runID: String?,
        lookup: MessageTaskLookup?
    ) async throws -> MessageTask {
        let owner = try requireOwner()
        let requestedRun: LocalAgentRunRecord?
        if let runID {
            requestedRun = try await client.run(ownerUserID: owner, runID: runID)
        } else {
            requestedRun = nil
        }
        let detail = try await loadTask(taskID, lookup: lookup, run: requestedRun)
        var task = detail.task
        if let requestedRun, Self.isTerminal(requestedRun.status) {
            task.status = requestedRun.status
        }
        let existingProcess = task.processLog?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard let run = detail.run, existingProcess.isEmpty,
              let page = try? await client.events(
                ownerUserID: owner,
                runID: run.id,
                limit: 40,
                newestFirst: true
              ), !page.events.isEmpty else { return task }

        let formatter = ISO8601DateFormatter()
        task.processLog = page.events.map { record in
            let event = mapEvent(record)
            let timestamp = event.createdAt.map(formatter.string(from:)) ?? "事件"
            let title = event.eventType.trimmingCharacters(in: .whitespacesAndNewlines)
            let detail = event.message?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return "[\(timestamp)] \(title.isEmpty ? "过程更新" : title)\n"
                + (detail.isEmpty ? "已记录该执行事件" : detail)
        }.joined(separator: "\n")
        return task
    }

    private func loadTask(
        _ taskID: String,
        lookup: MessageTaskLookup?,
        run: LocalAgentRunRecord? = nil
    ) async throws -> (task: MessageTask, run: MessageTaskRun?) {
        if let messageGraph = try await messageGraph(lookup: lookup),
           let node = messageGraph.nodes.first(where: { $0.task.taskID == taskID }) {
            return try await mapInspectorTask(node, in: messageGraph, run: run)
        }
        let (graph, task) = try await graphTask(taskID, lookup: lookup)
        return try await mapTask(task, dependencies: graph.dependencies, run: run)
    }

    func mapInspectorTask(
        _ node: LocalAgentMessageTaskGraphNode,
        in messageGraph: LocalAgentMessageTaskGraph,
        run: LocalAgentRunRecord? = nil
    ) async throws -> (task: MessageTask, run: MessageTaskRun?) {
        guard node.task.ownerUserID == (try requireOwner()) else {
            throw NativeLocalAgentHostError.invalidResponse
        }
        let dependencies = messageGraph.edges.compactMap { edge in
            edge.kind == "prerequisite"
                ? LocalAgentTaskDependency(
                    taskID: edge.targetTaskID,
                    prerequisiteTaskID: edge.sourceTaskID
                )
                : nil
        }
        var detail = try await mapTask(node.task, dependencies: dependencies, run: run)
        detail.task.writeLockBlocker = node.writeLockBlocker
        detail.task.hostPresentation = matchingPresentation(for: node, run: detail.run)
        return detail
    }

    public func fetchRun(
        messageID _: String,
        runID: String,
        lookup: MessageTaskLookup?,
        includeEvents: Bool,
        eventLimit: Int,
        eventOffset: Int
    ) async throws -> MessageTaskRunDetail {
        let owner = try requireOwner()
        let run = try await client.run(ownerUserID: owner, runID: runID)
        let (task, mappedRun) = try await loadTask(run.ownerEntityID, lookup: lookup, run: run)
        guard let mappedRun else { throw NativeLocalAgentHostError.invalidResponse }
        return try await runPage(
            owner: owner, task: task, run: mappedRun,
            includeEvents: includeEvents, eventLimit: eventLimit, eventOffset: eventOffset
        )
    }

    func runPage(
        owner: String, task: MessageTask, run mappedRun: MessageTaskRun,
        includeEvents: Bool, eventLimit: Int, eventOffset: Int
    ) async throws -> MessageTaskRunDetail {
        guard owner == (try requireOwner()) else { throw CancellationError() }
        let runID = mappedRun.id
        let offset = max(0, eventOffset)
        let limit = max(1, min(100, eventLimit))
        // Run details are an operational view, so the first page must contain the newest
        // records. Fetch one look-ahead item to tell the UI whether an older page exists.
        let requestedEventCount = max(1, min(100, offset + limit + 1))
        let page = includeEvents
            ? try await client.events(
                ownerUserID: owner,
                runID: runID,
                limit: UInt32(requestedEventCount),
                newestFirst: true
            )
            : LocalAgentEventPage(events: [], nextCursor: 0)
        let selected = page.events.dropFirst(offset).prefix(limit)
        let hasMoreEvents = page.events.count > offset + selected.count
        return MessageTaskRunDetail(
            task: task,
            run: mappedRun,
            events: selected.map(mapEvent),
            eventsTotal: offset + selected.count + (hasMoreEvents ? 1 : 0),
            eventsHasMore: hasMoreEvents
        )
    }

    public func retryRun(
        messageID: String,
        taskID: String,
        lookup: MessageTaskLookup?,
        instruction: String?
    ) async throws -> MessageTaskRun {
        let owner = try requireOwner()
        let current = try await taskRecord(taskID, lookup: lookup)
        let previousRunID = current.activeRunID ?? current.terminalRunID
        if let previousRunID { await beforeRetry(previousRunID) }
        let graph: LocalAgentTaskGraph
        do {
            graph = try await client.retry(
                ownerUserID: owner,
                taskID: current.taskID,
                expectedVersion: current.version,
                retryInstruction: instruction?.trimmingCharacters(in: .whitespacesAndNewlines)
                    .nonEmptyTaskGraphValue
            )
        } catch let NativeLocalAgentHostError.hostError(code, message, _)
            where code == "conflict" && message.contains("task prerequisites are not satisfied") {
            throw NativeLocalAgentMessageTaskGraphServiceError.prerequisitesNotSatisfied
        }
        await afterRetry()
        guard let retried = graph.tasks.first(where: { $0.taskID == current.taskID }) else {
            throw NativeLocalAgentMessageTaskGraphServiceError.taskNotFound
        }
        return MessageTaskRun(
            id: retried.activeRunID ?? "pending-\(retried.taskID)-\(retried.version)",
            taskID: retried.taskID,
            status: retried.status,
            startedAt: Self.date(retried.updatedAtUnixMs)
        )
    }

    public func cancelTask(
        messageID: String,
        taskID: String,
        lookup: MessageTaskLookup?,
        reason: String?
    ) async throws {
        let owner = try requireOwner()
        let task = try await taskRecord(taskID, lookup: lookup)
        _ = try await client.cancel(
            ownerUserID: owner,
            taskID: taskID,
            expectedVersion: task.version,
            reason: reason?.trimmingCharacters(in: .whitespacesAndNewlines)
                .nonEmptyTaskGraphValue ?? "user requested cancellation"
        )
        if let runID = task.activeRunID {
            // Do not wait for the realtime event loop to observe run_cancelled before
            // releasing an in-flight MCP process. The event remains the durable fallback,
            // while this direct path makes the user's Stop action immediate.
            await afterCancel(runID)
        }
    }

    public func startTaskWithoutTerminal(
        taskID: String,
        lookup: MessageTaskLookup?
    ) async throws {
        let owner = try requireOwner()
        guard let graph = try await messageGraph(lookup: lookup),
              let node = graph.nodes.first(where: { $0.task.taskID == taskID }) else {
            throw NativeLocalAgentMessageTaskGraphServiceError.taskNotFound
        }
        try await client.startWithoutTerminal(
            ownerUserID: owner,
            taskID: taskID,
            expectedVersion: node.task.version
        )
        await afterRetry()
    }

    public func restartTask(
        messageID _: String,
        taskID: String,
        lookup: MessageTaskLookup?,
        reason: String
    ) async throws -> MessageTaskRun {
        let owner = try requireOwner()
        let current = try await taskRecord(taskID, lookup: lookup)
        let previousRunID = current.activeRunID
        let graph = try await client.restart(
            ownerUserID: owner,
            taskID: current.taskID,
            expectedVersion: current.version,
            reason: reason.trimmingCharacters(in: .whitespacesAndNewlines)
                .nonEmptyTaskGraphValue ?? "user requested recovery"
        )
        // restart_task atomically cancels the old durable Run and resets the Task. Release
        // its live Plugin only after that state transition succeeds, then wake scheduling.
        if let previousRunID {
            await afterCancel(previousRunID)
        }
        await afterRetry()
        guard let restarted = graph.tasks.first(where: { $0.taskID == current.taskID }) else {
            throw NativeLocalAgentMessageTaskGraphServiceError.taskNotFound
        }
        return MessageTaskRun(
            id: restarted.activeRunID ?? "pending-\(restarted.taskID)-\(restarted.version)",
            taskID: restarted.taskID,
            status: restarted.status,
            startedAt: Self.date(restarted.updatedAtUnixMs)
        )
    }

    private func mapRun(
        _ run: LocalAgentRunRecord,
        pendingApprovals: [LocalAgentToolInvocationRecord] = [],
        livePluginActivity: MessageTaskRunActivity? = nil
    ) -> MessageTaskRun {
        let modelOutput = run.terminalOutcome.flatMap(Self.modelOutput)
        return MessageTaskRun(
            id: run.runID,
            taskID: run.ownerEntityID,
            status: run.status,
            modelPhaseStatus: run.status,
            startedAt: Self.date(run.createdAtUnixMs),
            finishedAt: (Self.isTerminal(run.status) || run.status == "needs_review") ? Self.date(run.updatedAtUnixMs) : nil,
            resultSummary: modelOutput,
            reportContent: run.terminalOutcome.flatMap {
                Self.string("report", in: $0) ?? Self.modelOutput($0)
            },
            errorMessage: run.terminalOutcome.flatMap(Self.executionError),
            acceptanceReport: run.terminalOutcome.flatMap {
                Self.value("task_acceptance", in: $0).flatMap { MessageTaskAcceptanceReport.decode(json: Self.json($0)) }
            },
            activity: Self.activityOverride(livePluginActivity, status: run.status, runID: run.runID,
                                            pendingApprovals: pendingApprovals)
                ?? NativeLocalAgentRunActivityProjector.project(
                    run: run,
                    pendingApprovals: pendingApprovals
                )
        )
    }

    func mapRun(
        _ run: LocalAgentMessageTaskGraphRunSummary,
        pendingApprovals: [LocalAgentToolInvocationRecord] = [],
        livePluginActivity: MessageTaskRunActivity? = nil
    ) -> MessageTaskRun {
        let modelOutput = run.terminalOutcome.flatMap(Self.modelOutput)
        return MessageTaskRun(
            id: run.runID,
            taskID: run.ownerEntityID,
            status: run.status,
            modelPhaseStatus: run.status,
            startedAt: Self.date(run.createdAtUnixMs),
            finishedAt: (Self.isTerminal(run.status) || run.status == "needs_review")
                ? Self.date(run.updatedAtUnixMs) : nil,
            resultSummary: modelOutput,
            reportContent: run.terminalOutcome.flatMap {
                Self.string("report", in: $0) ?? Self.modelOutput($0)
            },
            errorMessage: run.terminalOutcome.flatMap(Self.executionError),
            acceptanceReport: run.terminalOutcome.flatMap {
                Self.value("task_acceptance", in: $0).flatMap {
                    MessageTaskAcceptanceReport.decode(json: Self.json($0))
                }
            },
            activity: Self.activityOverride(livePluginActivity, status: run.status, runID: run.runID,
                                            pendingApprovals: pendingApprovals)
                ?? Self.graphActivity(run, pendingApprovals: pendingApprovals)
        )
    }

    func mapRunWithLiveActivity(
        _ run: LocalAgentRunRecord,
        pendingApprovals: [LocalAgentToolInvocationRecord] = []
    ) async -> MessageTaskRun {
        let activity = Self.isTerminal(run.status) ? nil : await liveActivities([run.runID])[run.runID]
        return mapRun(run, pendingApprovals: pendingApprovals, livePluginActivity: activity)
    }

    private func liveActivities(_ runIDs: Set<String>) async -> [String: MessageTaskRunActivity] {
        guard !runIDs.isEmpty else { return [:] }
        async let plugin = pluginActivities(runIDs)
        async let terminal = terminalActivities(runIDs)
        let (plugins, terminals) = await (plugin, terminal)
        return terminals.merging(plugins) { _, plugin in plugin }
    }

    private static func activityOverride(
        _ activity: MessageTaskRunActivity?,
        status: String,
        runID: String,
        pendingApprovals: [LocalAgentToolInvocationRecord]
    ) -> MessageTaskRunActivity? {
        if activity?.terminal != nil,
           status != "waiting_tool_result" || pendingApprovals.contains(where: { $0.runID == runID }) {
            return nil
        }
        return activity
    }

    private static func graphActivity(
        _ run: LocalAgentMessageTaskGraphRunSummary,
        pendingApprovals: [LocalAgentToolInvocationRecord]
    ) -> MessageTaskRunActivity? {
        let startedAt = date(run.updatedAtUnixMs)
        let approval = pendingApprovals.first { $0.runID == run.runID }
        if let approval, ["waiting_tool_result", "needs_review"].contains(run.status) {
            return .init(
                kind: .waitingApproval,
                operation: approval.toolName,
                detail: approval.approvalReason,
                startedAt: startedAt
            )
        }
        switch run.status {
        case "queued", "model_ready", "continuation_ready":
            return .init(kind: .waitingModel, startedAt: startedAt)
        case "model_running":
            return .init(kind: .runningModel, startedAt: startedAt)
        case "waiting_user":
            return .init(kind: .waitingUser, startedAt: startedAt)
        case "needs_review":
            return .init(kind: .paused, startedAt: startedAt)
        case "waiting_tool_result":
            return .init(kind: .waitingTool, startedAt: startedAt)
        case "retry_scheduled":
            return .init(
                kind: .retryScheduled,
                detail: run.nextAttemptAtUnixMs.map { date($0).formatted() },
                startedAt: startedAt
            )
        case "paused":
            return .init(kind: .paused, startedAt: startedAt)
        default:
            return nil
        }
    }

    func requireOwner() throws -> String {
        guard let ownerUserID else {
            throw NativeLocalAgentMessageTaskGraphServiceError.notConfigured
        }
        return ownerUserID
    }

    static func string(_ key: String, in value: LocalAgentJSONValue) -> String? {
        guard case let .object(object) = value,
              case let .string(result)? = object[key] else { return nil }
        return result
    }

    static func value(_ key: String, in value: LocalAgentJSONValue) -> LocalAgentJSONValue? {
        guard case let .object(object) = value else { return nil }
        return object[key]
    }

    static func strings(_ key: String, in value: LocalAgentJSONValue) -> [String] {
        guard case let .object(object) = value,
              case let .array(values)? = object[key] else { return [] }
        return values.compactMap { value in
            guard case let .string(result) = value else { return nil }
            return result
        }
    }

    static func bool(_ key: String, in value: LocalAgentJSONValue) -> Bool? {
        guard case let .object(object) = value,
              case let .bool(result)? = object[key] else { return nil }
        return result
    }

    static func json(_ value: LocalAgentJSONValue) -> String? {
        guard let data = try? JSONEncoder().encode(value) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    static func date(_ milliseconds: Int64) -> Date {
        Date(timeIntervalSince1970: Double(milliseconds) / 1_000)
    }

    private static func isTerminal(_ status: String) -> Bool {
        status == "succeeded" || status == "failed" || status == "cancelled"
    }
}

public enum NativeLocalAgentMessageTaskGraphServiceError: LocalizedError {
    case notConfigured
    case taskNotFound
    case prerequisitesNotSatisfied

    public var errorDescription: String? {
        switch self {
        case .notConfigured: "task service is not configured."
        case .taskNotFound: "The task does not exist."
        case .prerequisitesNotSatisfied: "该任务尚未启动，必须先处理未满足的前置任务。"
        }
    }
}

extension String {
    var nonEmptyTaskGraphValue: String? { isEmpty ? nil : self }
}
