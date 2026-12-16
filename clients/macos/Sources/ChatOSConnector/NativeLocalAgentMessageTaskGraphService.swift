import ChatOSCore
import Foundation

public actor NativeLocalAgentMessageTaskGraphService: MessageTaskGraphServicing {
    private struct TerminalRunCacheEntry: Sendable {
        let taskUpdatedAt: Date?
        let run: MessageTaskRun
    }

    private struct TaskPluginDescriptor: Sendable {
        let id: String
        let key: String
        let componentKey: String?
        let displayName: String
    }

    private struct TaskToolCall: Sendable {
        let callID: String
        let name: String
        let displayName: String
        let route: String
        let pluginID: String?
        let pluginName: String?
        let status: String
        let occurredAtUnixMs: Int64
    }

    private static let taskProcessRecordTool = "task_run_process_record_process"
    private static let taskOutcomeReportTool = "task_run_process_report_outcome"
    private static let eventPageLimit: UInt32 = 500
    private static let maximumProcessEventPages = 10

    private let client: NativeLocalAgentTaskClient
    private let toolClient: NativeLocalAgentToolClient
    private let controlPlane: NativeLocalAgentControlPlaneClient
    private let beforeRetry: @Sendable (String) async -> Void
    private let afterRetry: @Sendable () async -> Void
    private let afterCancel: @Sendable (String) async -> Void
    private let pluginActivities: @Sendable (Set<String>) async -> [String: MessageTaskRunActivity]
    private let terminalActivities: @Sendable (Set<String>) async -> [String: MessageTaskRunActivity]
    private var ownerUserID: String?
    private var terminalRunCache: [String: TerminalRunCacheEntry] = [:]

    public init(
        host: any LocalAgentHostClientServicing,
        beforeRetry: @escaping @Sendable (String) async -> Void = { _ in },
        afterRetry: @escaping @Sendable () async -> Void = {},
        afterCancel: @escaping @Sendable (String) async -> Void = { _ in },
        pluginActivities: @escaping @Sendable (Set<String>) async -> [String: MessageTaskRunActivity] = { _ in [:] },
        terminalActivities: @escaping @Sendable (Set<String>) async -> [String: MessageTaskRunActivity] = { _ in [:] }
    ) {
        self.client = NativeLocalAgentTaskClient(host: host)
        self.toolClient = NativeLocalAgentToolClient(host: host)
        self.controlPlane = NativeLocalAgentControlPlaneClient(host: host)
        self.beforeRetry = beforeRetry
        self.afterRetry = afterRetry
        self.afterCancel = afterCancel
        self.pluginActivities = pluginActivities
        self.terminalActivities = terminalActivities
    }

    public func configure(ownerUserID: String) {
        if self.ownerUserID != ownerUserID { terminalRunCache.removeAll() }
        self.ownerUserID = ownerUserID
    }

    public func reset() {
        ownerUserID = nil
        terminalRunCache.removeAll()
    }

    public func fetchGraph(
        messageID: String,
        lookup: MessageTaskLookup?
    ) async throws -> MessageTaskGraphSnapshot {
        if let graph = try await messageGraph(lookup: lookup) {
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
                node.latestRun.flatMap { Self.isTerminal($0.status) ? nil : $0.runID }
            })
            let owner = try requireOwner()
            async let pendingApprovalsRequest = Self.loadPendingApprovals(
                client: toolClient,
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
        let graphs = try await matchingGraphs(lookup: lookup)
        return await addingTerminalResults(mapGraphs(graphs, messageID: messageID, lookup: lookup))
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
        async let pendingApprovalsRequest = Self.loadPendingApprovals(
            client: toolClient,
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

    private static func loadPendingApprovals(
        client: NativeLocalAgentToolClient,
        ownerUserID: String,
        required: Bool
    ) async -> [LocalAgentToolInvocationRecord] {
        guard required else { return [] }
        return (try? await client.pendingApprovals(
            ownerUserID: ownerUserID,
            limit: 100
        )) ?? []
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
            return detail
        }
        let (graph, task) = try await graphTask(taskID, lookup: lookup)
        return try await mapTask(task, dependencies: graph.dependencies, run: run)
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
                    .nilIfEmpty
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
                .nilIfEmpty ?? "user requested cancellation"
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
                .nilIfEmpty ?? "user requested recovery"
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

    private func messageGraph(
        lookup: MessageTaskLookup?
    ) async throws -> LocalAgentMessageTaskGraph? {
        guard let conversationID = lookup?.sessionID?.nilIfEmpty,
              let turnID = lookup?.turnID?.nilIfEmpty else { return nil }
        return try await client.messageGraph(
            ownerUserID: requireOwner(),
            sourceConversationID: conversationID,
            sourceTurnID: turnID,
            sourceUserMessageID: lookup?.sourceUserMessageID
        )
    }

    private func mapMessageGraph(
        _ graph: LocalAgentMessageTaskGraph,
        messageID: String,
        lookup: MessageTaskLookup?,
        pendingApprovals: [LocalAgentToolInvocationRecord],
        livePluginActivities: [String: MessageTaskRunActivity] = [:]
    ) -> MessageTaskGraphSnapshot {
        let prerequisiteIDsByTask = Dictionary(grouping: graph.edges.filter {
            $0.kind == "prerequisite"
        }, by: \.targetTaskID)
        let tasksByID = Dictionary(uniqueKeysWithValues: graph.nodes.map {
            ($0.task.taskID, $0.task)
        })
        var nodes: [MessageTaskGraphNode] = []
        nodes.reserveCapacity(graph.nodes.count)
        for node in graph.nodes {
            var task = mapTaskWithoutRun(
                node.task,
                dependencies: (prerequisiteIDsByTask[node.task.taskID] ?? []).map {
                    LocalAgentTaskDependency(
                        taskID: $0.targetTaskID,
                        prerequisiteTaskID: $0.sourceTaskID
                    )
                }
            )
            task.writeLockBlocker = node.writeLockBlocker
            task.prerequisiteTasks = task.prerequisiteTaskIDs.compactMap { taskID in
                tasksByID[taskID].map {
                    MessageTaskReference(
                        id: taskID,
                        title: $0.title,
                        status: Self.taskDisplayStatus($0)
                    )
                }
            }
            if let run = node.latestRun {
                task = task.merging(run: mapRun(
                    run,
                    pendingApprovals: pendingApprovals,
                    livePluginActivity: livePluginActivities[run.runID]
                ))
            }
            nodes.append(MessageTaskGraphNode(
                task: task,
                depth: Int(node.depth),
                isRoot: node.isRoot,
                isCurrentMessage: node.isCurrentMessage
            ))
        }
        return MessageTaskGraphSnapshot(
            rootTaskIDs: graph.rootTaskIDs,
            nodes: nodes,
            edges: graph.edges.map { edge in
                MessageTaskGraphEdge(
                    id: "\(edge.sourceTaskID)->\(edge.targetTaskID)",
                    sourceID: edge.sourceTaskID,
                    targetID: edge.targetTaskID,
                    kind: edge.kind
                )
            },
            goal: graph.nodes.lazy.compactMap {
                Self.string("graph_goal", in: $0.task.input)
            }.first,
            decompositionRationale: graph.nodes.lazy.compactMap {
                Self.string("decomposition_rationale", in: $0.task.input)
            }.first,
            finalDeliveryTaskID: graph.nodes.first(where: {
                Self.bool("final_delivery", in: $0.task.input) == true
            })?.task.taskID,
            sourceSessionID: graph.sourceConversationID,
            sourceTurnID: graph.sourceTurnID,
            sourceUserMessageID: graph.sourceUserMessageID
                ?? lookup?.sourceUserMessageID
                ?? messageID
        )
    }

    private func taskRecord(_ taskID: String, lookup: MessageTaskLookup?) async throws -> LocalAgentTaskRecord {
        if let graph = try await messageGraph(lookup: lookup) {
            guard let task = graph.nodes.lazy.map(\.task).first(where: { $0.taskID == taskID }) else {
                throw NativeLocalAgentMessageTaskGraphServiceError.taskNotFound
            }
            return task
        }
        return try await graphTask(taskID, lookup: lookup).task
    }

    private func graphTask(
        _ taskID: String,
        lookup: MessageTaskLookup?
    ) async throws -> (graph: LocalAgentTaskGraph, task: LocalAgentTaskRecord) {
        let graph: LocalAgentTaskGraph
        do {
            graph = try await client.graph(ownerUserID: requireOwner(), containingTaskID: taskID)
        } catch let NativeLocalAgentHostError.hostError(code, _, _) where code == "not_found" {
            throw NativeLocalAgentMessageTaskGraphServiceError.taskNotFound
        }
        if let turnID = lookup?.turnID,
           graph.sourceEntityType != "conversation_turn" || graph.sourceEntityID != turnID {
            throw NativeLocalAgentMessageTaskGraphServiceError.taskNotFound
        }
        guard let task = graph.tasks.first(where: { $0.taskID == taskID }) else {
            throw NativeLocalAgentMessageTaskGraphServiceError.taskNotFound
        }
        return (graph, task)
    }

    private func matchingGraphs(lookup: MessageTaskLookup?) async throws -> [LocalAgentTaskGraph] {
        let owner = try requireOwner()
        var summaries: [LocalAgentTaskGraphSummary] = []
        var beforeTimestamp: Int64?
        var beforeID: String?
        repeat {
            let page = try await client.listGraphs(
                ownerUserID: owner,
                sourceEntityType: lookup?.turnID == nil ? nil : "conversation_turn",
                sourceEntityID: lookup?.turnID,
                beforeUpdatedAtUnixMs: beforeTimestamp,
                beforeGraphID: beforeID
            )
            summaries.append(contentsOf: page.graphs)
            beforeTimestamp = page.nextBeforeUpdatedAtUnixMs
            beforeID = page.nextBeforeGraphID
        } while beforeTimestamp != nil && summaries.count < 500

        var graphs: [LocalAgentTaskGraph] = []
        for summary in summaries {
            let graph = try await client.graph(ownerUserID: owner, graphID: summary.graphID)
            graphs.append(graph)
        }
        return graphs
    }

    private func mapGraphs(
        _ graphs: [LocalAgentTaskGraph],
        messageID: String,
        lookup: MessageTaskLookup?
    ) -> MessageTaskGraphSnapshot {
        let tasks = graphs.flatMap(\.tasks)
        let dependencies = graphs.flatMap(\.dependencies)
        let prerequisiteIDs = Set(dependencies.map(\.taskID))
        let roots = tasks.map(\.taskID).filter { !prerequisiteIDs.contains($0) }
        let depths = Self.depths(tasks: tasks, dependencies: dependencies)
        let tasksByID = Dictionary(uniqueKeysWithValues: tasks.map { ($0.taskID, $0) })
        let mappedTasks = tasks.map { record in
            var task = mapTaskWithoutRun(record, dependencies: dependencies)
            task.prerequisiteTasks = task.prerequisiteTaskIDs.compactMap { taskID in
                tasksByID[taskID].map {
                    MessageTaskReference(
                        id: taskID,
                        title: $0.title,
                        status: Self.taskDisplayStatus($0)
                    )
                }
            }
            return task
        }
        let nodes = mappedTasks.map { task in
            MessageTaskGraphNode(
                task: task,
                depth: depths[task.id] ?? 0,
                isRoot: roots.contains(task.id),
                isCurrentMessage: true
            )
        }
        var edges = dependencies.map { dependency in
            MessageTaskGraphEdge(
                id: "\(dependency.prerequisiteTaskID)->\(dependency.taskID)",
                sourceID: dependency.prerequisiteTaskID,
                targetID: dependency.taskID
            )
        }
        var edgeIDs = Set(edges.map(\.id))
        for graph in graphs {
            let graphTasks = graph.tasks.map { mapTaskWithoutRun($0) }
            var taskIDByClientRef: [String: String] = [:]
            for task in graphTasks {
                if let clientRef = task.executionClientRef {
                    taskIDByClientRef[clientRef] = task.id
                }
            }
            for task in graphTasks {
                for contextRef in task.dependencyContextRefs {
                    guard let sourceID = taskIDByClientRef[contextRef], sourceID != task.id else {
                        continue
                    }
                    let edgeID = "\(sourceID)->\(task.id)"
                    guard edgeIDs.insert(edgeID).inserted else { continue }
                    edges.append(MessageTaskGraphEdge(
                        id: edgeID,
                        sourceID: sourceID,
                        targetID: task.id,
                        kind: "context"
                    ))
                }
            }
        }
        return MessageTaskGraphSnapshot(
            rootTaskIDs: roots,
            nodes: nodes,
            edges: edges,
            goal: tasks.lazy.compactMap {
                Self.string("graph_goal", in: $0.input)
            }.first,
            decompositionRationale: tasks.lazy.compactMap {
                Self.string("decomposition_rationale", in: $0.input)
            }.first,
            finalDeliveryTaskID: tasks.first(where: {
                Self.bool("final_delivery", in: $0.input) == true
            })?.taskID,
            sourceSessionID: lookup?.sessionID,
            sourceTurnID: lookup?.turnID,
            sourceUserMessageID: lookup?.sourceUserMessageID ?? messageID
        )
    }

    private func mapTask(
        _ task: LocalAgentTaskRecord,
        dependencies: [LocalAgentTaskDependency],
        run requestedRun: LocalAgentRunRecord?
    ) async throws -> (task: MessageTask, run: MessageTaskRun?) {
        var mapped = mapTaskWithoutRun(task, dependencies: dependencies)
        let owner = try requireOwner()
        let run: LocalAgentRunRecord?
        if let requestedRun {
            run = requestedRun
        } else if let runID = task.activeRunID ?? task.terminalRunID {
            run = try await client.run(ownerUserID: owner, runID: runID)
        } else {
            run = nil
        }
        if let run, run.ownerUserID != owner || run.ownerEntityType != "task" || run.ownerEntityID != task.taskID {
            throw NativeLocalAgentHostError.invalidResponse
        }
        if let revision = task.modelConfigRevision,
           let snapshot = try? await controlPlane.model(
            ownerUserID: owner,
            modelConfigRef: task.modelConfigRef,
            modelConfigRevision: revision
           ) {
            mapped.defaultModelConfig = MessageTaskModelConfigSummary(
                id: snapshot.modelConfigRef,
                provider: snapshot.provider,
                model: snapshot.model
            )
            if mapped.thinkingLevel == nil {
                mapped.thinkingLevel = snapshot.thinkingLevel
            }
        }
        guard let run else { return (mapped, nil) }
        let pendingApprovals = await Self.loadPendingApprovals(
            client: toolClient,
            ownerUserID: owner,
            required: ["waiting_tool_result", "needs_review"].contains(run.status)
        )
        var mappedRun = await mapRunWithLiveActivity(run, pendingApprovals: pendingApprovals)
        if mappedRun.errorMessage == nil, run.status == "needs_review" {
            mappedRun.errorMessage = try? await needsReviewError(
                ownerUserID: owner,
                runID: run.runID
            )
        }
        mapped = mapped.merging(run: mappedRun)
        if requestedRun != nil {
            mapped.resultSummary = mappedRun.resultSummary ?? mappedRun.reportContent
        }
        let completedToolEvents = (try? await events(
            ownerUserID: owner,
            runID: run.runID,
            eventType: "tool_batch_completed"
        )) ?? []
        mapped.processLog = Self.processLog(from: completedToolEvents)
        mapped.acceptanceProgress = Self.acceptanceProgress(from: completedToolEvents)
        mapped.taskToolStateJSON = try? await taskToolUsageJSON(
            ownerUserID: owner,
            runID: run.runID,
            taskInput: task.input,
            completedEvents: completedToolEvents
        )
        return (mapped, mappedRun)
    }

    private func mapTaskWithoutRun(
        _ task: LocalAgentTaskRecord,
        dependencies: [LocalAgentTaskDependency] = []
    ) -> MessageTask {
        let inputPayload = Self.value("input_payload", in: task.input)
        return MessageTask(
            id: task.taskID,
            title: task.title,
            description: Self.string("description", in: task.input),
            objective: Self.string("objective", in: task.input),
            acceptanceCriteria: Self.strings("acceptance_criteria", in: task.input),
            status: Self.taskDisplayStatus(task),
            defaultModelConfigID: task.modelConfigRef,
            thinkingLevel: Self.taskThinkingLevel(in: task.input),
            resultSummary: task.resultSummary,
            lastRunID: task.activeRunID ?? task.terminalRunID,
            sourceTurnID: task.sourceEntityType == "conversation_turn"
                ? task.sourceEntityID : nil,
            prerequisiteTaskIDs: dependencies.filter { $0.taskID == task.taskID }
                .map(\.prerequisiteTaskID),
            executionClientRef: inputPayload.flatMap {
                Self.string("execution_client_ref", in: $0)
            } ?? Self.string("client_ref", in: task.input),
            dependencyContextRefs: inputPayload.map {
                Self.strings("dependency_context_refs", in: $0)
            } ?? [],
            inputPayloadJSON: Self.json(task.input),
            createdAt: Self.date(task.createdAtUnixMs),
            updatedAt: Self.date(task.updatedAtUnixMs)
        )
    }

    static func taskDisplayStatus(_ task: LocalAgentTaskRecord) -> String {
        if ["pending", "ready", "running"].contains(task.status) {
            switch Self.string("followup_review_state", in: task.input) {
            case "pending": return "reviewing_followup"
            case "held": return "waiting_confirmation"
            default: break
            }
        }
        return task.status == "ready" && task.activeRunID != nil ? "queued" : task.status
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

    private func mapRun(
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

    private func mapRunWithLiveActivity(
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
            return .init(kind: .waitingApproval, startedAt: startedAt)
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

    static func executionError(_ outcome: LocalAgentJSONValue) -> String? {
        if string("reason_code", in: outcome) == "execution_interrupted" {
            return NSLocalizedString("任务执行意外中断，无法确认当前步骤的结果。请先检查执行记录，再决定是否重试，避免重复操作。", comment: "Interrupted task execution")
        }
        return string("error", in: outcome) ?? string("reason", in: outcome)
    }

    private static func modelOutput(_ outcome: LocalAgentJSONValue) -> String? {
        string("content", in: outcome)
            ?? string("answer", in: outcome)
            ?? string("text", in: outcome)
            ?? string("output", in: outcome)
    }

    private static func taskThinkingLevel(in input: LocalAgentJSONValue) -> String? {
        guard let settings = value("runtime_settings", in: input) else { return nil }
        if bool("reasoning_enabled", in: settings) == false { return "none" }
        return string("selected_thinking_level", in: settings)
    }

    static func processLog(from events: [LocalAgentEventRecord]) -> String? {
        let formatter = ISO8601DateFormatter()
        var entries: [(text: String, isTerminalInspection: Bool)] = []
        for event in events.sorted(by: { $0.cursor < $1.cursor }) {
            guard event.eventType == "tool_batch_completed",
                  case let .object(payload)? = event.payload,
                  case let .array(invocations)? = payload["invocations"] else { continue }
            for invocation in invocations {
                guard case let .object(record) = invocation,
                      case let .string(toolName)? = record["tool_name"],
                      case let .string(status)? = record["status"],
                      status == "succeeded" else { continue }
                let timestamp = formatter.string(from: date(event.createdAtUnixMs))
                if toolName == "process_wait",
                   case let .string(reason)? = record["terminal_inspection"],
                   ["checkpoint", "inspection_requested"].contains(reason) {
                    let detail = reason == "checkpoint"
                        ? NSLocalizedString("后台进程仍在运行，已把当前状态交回 Agent 检查。", comment: "Automatic terminal inspection")
                        : NSLocalizedString("收到检查请求，已把后台进程状态交回 Agent。", comment: "Requested terminal inspection")
                    let heading = NSLocalizedString("终端状态已交回 Agent", comment: "Terminal inspection timeline heading")
                    entries.append(("[\(timestamp)] \(heading)\n\(detail)", true))
                    continue
                }
                guard toolName == taskProcessRecordTool,
                      case let .object(arguments)? = record["arguments"] else { continue }
                let argumentValue = LocalAgentJSONValue.object(arguments)
                let operation = string("operation", in: argumentValue) ?? "append"
                let heading = string("heading", in: argumentValue)
                let content = string("content", in: argumentValue)?
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                switch operation {
                case "clear":
                    entries.removeAll { !$0.isTerminalInspection }
                case "replace":
                    entries.removeAll { !$0.isTerminalInspection }
                    if let content = content?.nilIfEmpty { entries.append((content, false)) }
                case "append":
                    guard let content = content?.nilIfEmpty else { continue }
                    let title = heading?.trimmingCharacters(in: .whitespacesAndNewlines)
                        .nilIfEmpty
                    let entry = title.map { "[\(timestamp)] \($0)\n\(content)" }
                        ?? "[\(timestamp)]\n\(content)"
                    entries.append((entry, false))
                default:
                    continue
                }
            }
        }
        return entries.isEmpty ? nil : entries.map(\.text).joined(separator: "\n\n")
    }

    static func acceptanceProgress(
        from events: [LocalAgentEventRecord]
    ) -> [MessageTaskAcceptanceReport.Check] {
        var latestByIndex: [Int: MessageTaskAcceptanceReport.Check] = [:]
        for event in events.sorted(by: { $0.cursor < $1.cursor }) {
            guard event.eventType == "tool_batch_completed",
                  case let .object(payload)? = event.payload,
                  case let .array(invocations)? = payload["invocations"] else { continue }
            for invocation in invocations {
                guard case let .object(record) = invocation,
                      case let .string(toolName)? = record["tool_name"],
                      [taskProcessRecordTool, taskOutcomeReportTool].contains(toolName),
                      case let .string(invocationStatus)? = record["status"],
                      invocationStatus == "succeeded",
                      case let .object(arguments)? = record["arguments"],
                      case let .array(checks)? = arguments["acceptance_checks"] else { continue }
                for rawCheck in checks {
                    guard case let .object(check) = rawCheck,
                          case let .number(rawIndex)? = check["criterion_index"],
                          let index = Int(exactly: rawIndex),
                          case let .string(rawStatus)? = check["status"],
                          let status = AgentExecutionAcceptanceStatus(rawValue: rawStatus) else {
                        continue
                    }
                    let evidence: String
                    if case let .string(value)? = check["evidence"] {
                        evidence = value
                    } else {
                        evidence = ""
                    }
                    latestByIndex[index] = .init(
                        criterionIndex: index,
                        status: status,
                        evidence: evidence
                    )
                }
            }
        }
        return latestByIndex.values.sorted { $0.criterionIndex < $1.criterionIndex }
    }

    private func taskToolUsageJSON(
        ownerUserID: String,
        runID: String,
        taskInput: LocalAgentJSONValue,
        completedEvents: [LocalAgentEventRecord]
    ) async throws -> String? {
        async let requestedEvents = events(
            ownerUserID: ownerUserID,
            runID: runID,
            eventType: "tool_batch_requested"
        )
        async let disclosureRequest = try? toolClient.capabilityDisclosures(
            ownerUserID: ownerUserID,
            runID: runID
        )
        let (requested, disclosures) = try await (
            requestedEvents,
            disclosureRequest
        )

        let configuredPlugins = Self.configuredPlugins(in: taskInput)
        let pluginsByID = configuredPlugins.reduce(into: [String: TaskPluginDescriptor]()) {
            $0[$1.id] = $1
        }
        let pluginsByKey = configuredPlugins.reduce(into: [String: TaskPluginDescriptor]()) {
            $0[$1.key] = $1
        }
        let completionByCallID = Self.toolCompletionStatuses(from: completedEvents)
        var calls: [TaskToolCall] = []
        for event in requested.sorted(by: { $0.cursor < $1.cursor }) {
            guard case let .object(payload)? = event.payload,
                  case let .array(toolCalls)? = payload["tool_calls"] ?? payload["calls"] else {
                continue
            }
            for rawCall in toolCalls {
                guard case let .object(call) = rawCall,
                      case let .string(callID)? = call["call_id"],
                      case let .string(toolName)? = call["tool_name"] else { continue }
                let arguments: [String: LocalAgentJSONValue]
                if case let .object(value)? = call["arguments"] { arguments = value } else { arguments = [:] }
                var pluginID: String?
                var pluginName: String?
                var displayName = Self.humanizedToolName(toolName)
                if toolName == "capability_invoke",
                   case let .string(pluginOption)? = arguments["plugin_option"],
                   case let .string(toolOption)? = arguments["tool_option"],
                   let disclosure = disclosures?.first(where: {
                       $0.pluginOption == pluginOption && $0.toolOption == toolOption
                   }) {
                    let resolvedID = disclosure.providerID.hasPrefix("plugin:")
                        ? String(disclosure.providerID.dropFirst("plugin:".count))
                        : disclosure.providerID
                    pluginID = resolvedID
                    pluginName = pluginsByID[resolvedID]?.displayName
                        ?? pluginsByKey[resolvedID]?.displayName
                        ?? resolvedID
                    displayName = Self.humanizedToolName(disclosure.toolName ?? toolOption)
                }
                let completion = completionByCallID[callID]
                calls.append(TaskToolCall(
                    callID: callID,
                    name: toolName,
                    displayName: displayName,
                    route: completion?.route ?? "platform",
                    pluginID: pluginID,
                    pluginName: pluginName,
                    status: completion?.status ?? "running",
                    occurredAtUnixMs: event.createdAtUnixMs
                ))
            }
        }

        guard !configuredPlugins.isEmpty || !calls.isEmpty else { return nil }
        var pluginCallCounts: [String: Int] = [:]
        for call in calls {
            if let pluginID = call.pluginID { pluginCallCounts[pluginID, default: 0] += 1 }
        }
        let pluginValues = configuredPlugins.map { plugin in
            LocalAgentJSONValue.object([
                "id": .string(plugin.id),
                "key": .string(plugin.key),
                "component_key": plugin.componentKey.map(LocalAgentJSONValue.string) ?? .null,
                "display_name": .string(plugin.displayName),
                "call_count": .number(Double(pluginCallCounts[plugin.id, default: 0])),
                "status": .string(pluginCallCounts[plugin.id, default: 0] > 0 ? "used" : "available"),
            ])
        }
        let toolValues = Dictionary(grouping: calls, by: {
            "\($0.pluginID ?? "builtin"):\($0.displayName):\($0.status)"
        }).values.compactMap { grouped -> LocalAgentJSONValue? in
            guard let latest = grouped.max(by: { $0.occurredAtUnixMs < $1.occurredAtUnixMs }) else {
                return nil
            }
            return .object([
                "name": .string(latest.name),
                "display_name": .string(latest.displayName),
                "route": .string(latest.route),
                "plugin_id": latest.pluginID.map(LocalAgentJSONValue.string) ?? .null,
                "plugin_name": latest.pluginName.map(LocalAgentJSONValue.string) ?? .null,
                "status": .string(latest.status),
                "call_count": .number(Double(grouped.count)),
                "latest_at_unix_ms": .number(Double(latest.occurredAtUnixMs)),
            ])
        }.sorted { lhs, rhs in
            Self.number("latest_at_unix_ms", in: lhs) > Self.number("latest_at_unix_ms", in: rhs)
        }
        return Self.json(.object([
            "version": .number(1),
            "plugins": .array(pluginValues),
            "tools": .array(toolValues),
        ]))
    }

    private func events(
        ownerUserID: String,
        runID: String,
        eventType: String
    ) async throws -> [LocalAgentEventRecord] {
        var result: [LocalAgentEventRecord] = []
        var cursor: Int64 = 0
        for _ in 0..<Self.maximumProcessEventPages {
            let page = try await client.events(
                ownerUserID: ownerUserID,
                runID: runID,
                afterCursor: cursor,
                limit: Self.eventPageLimit,
                eventType: eventType
            )
            result.append(contentsOf: page.events)
            guard page.events.count == Int(Self.eventPageLimit), page.nextCursor > cursor else { break }
            cursor = page.nextCursor
        }
        return result
    }

    private static func configuredPlugins(in taskInput: LocalAgentJSONValue) -> [TaskPluginDescriptor] {
        guard case let .object(root) = taskInput else { return [] }
        let toolOptions: [String: LocalAgentJSONValue]
        if case let .object(value)? = root["tool_options"] { toolOptions = value } else { toolOptions = [:] }
        var releasesByKey: [String: (id: String, component: String?)] = [:]
        if case let .array(snapshots)? = toolOptions["release_snapshots"] ?? root["release_snapshots"] {
            for snapshot in snapshots {
                guard case let .object(value) = snapshot,
                      case let .string(key)? = value["plugin_key"] else { continue }
                let id = Self.stringValue(value["plugin_id"]) ?? key
                releasesByKey[key] = (id, Self.stringValue(value["component_key"]))
            }
        }
        guard case let .array(hints)? = toolOptions["plugin_hints"] else { return [] }
        var seen = Set<String>()
        return hints.compactMap { hint in
            guard case let .object(value) = hint,
                  let key = Self.stringValue(value["plugin_key"]),
                  seen.insert(key).inserted else { return nil }
            let release = releasesByKey[key]
            let component = Self.stringValue(value["component_key"]) ?? release?.component
            return TaskPluginDescriptor(
                id: release?.id ?? key,
                key: key,
                componentKey: component,
                displayName: Self.humanizedPluginName(key)
            )
        }
    }

    private static func toolCompletionStatuses(
        from events: [LocalAgentEventRecord]
    ) -> [String: (status: String, route: String)] {
        var result: [String: (status: String, route: String)] = [:]
        for event in events.sorted(by: { $0.cursor < $1.cursor }) {
            guard case let .object(payload)? = event.payload,
                  case let .array(invocations)? = payload["invocations"] else { continue }
            for invocation in invocations {
                guard case let .object(value) = invocation,
                      let callID = stringValue(value["call_id"]) else { continue }
                result[callID] = (
                    stringValue(value["status"]) ?? "completed",
                    stringValue(value["execution_route"]) ?? "platform"
                )
            }
        }
        return result
    }

    private static func humanizedToolName(_ value: String) -> String {
        value.replacingOccurrences(of: "_", with: " ")
            .replacingOccurrences(of: "-", with: " ")
            .split(separator: " ")
            .map { $0.prefix(1).uppercased() + $0.dropFirst() }
            .joined(separator: " ")
    }

    private static func humanizedPluginName(_ value: String) -> String {
        value.replacingOccurrences(of: "-", with: " ")
            .replacingOccurrences(of: "_", with: " ")
            .split(separator: " ")
            .map { $0.prefix(1).uppercased() + $0.dropFirst() }
            .joined(separator: " ")
    }

    private static func stringValue(_ value: LocalAgentJSONValue?) -> String? {
        guard case let .string(result)? = value else { return nil }
        return result
    }

    private static func number(_ key: String, in value: LocalAgentJSONValue) -> Double {
        guard case let .object(object) = value,
              case let .number(result)? = object[key] else { return 0 }
        return result
    }

    static func needsReviewError(from events: [LocalAgentEventRecord]) -> String? {
        let newest = events.sorted(by: { $0.cursor > $1.cursor })
        for event in newest {
            guard let payload = event.payload else { continue }
            if event.eventType == "run_needs_review" {
                if case let .object(object) = payload,
                   let detail = object["detail"],
                   let error = string("error", in: detail)?
                    .trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty {
                    return error
                }
                if let error = string("error", in: payload)?
                    .trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty {
                    return error
                }
            } else if event.eventType == "tool_invocation_completed",
                      string("status", in: payload) == "needs_review",
                      let error = string("error", in: payload)?
                        .trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty {
                return error
            }
        }
        return newest.lazy.filter { $0.eventType == "run_needs_review" }
            .compactMap { $0.payload.flatMap { string("reason", in: $0) }?
                .trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty }.first
    }

    private func needsReviewError(ownerUserID: String, runID: String) async throws -> String? {
        async let runEvents = client.events(
            ownerUserID: ownerUserID,
            runID: runID,
            limit: 20,
            eventType: "run_needs_review",
            newestFirst: true
        )
        async let toolEvents = client.events(
            ownerUserID: ownerUserID,
            runID: runID,
            limit: 20,
            eventType: "tool_invocation_completed",
            newestFirst: true
        )
        let pages = try await (runEvents, toolEvents)
        return Self.needsReviewError(from: pages.0.events + pages.1.events)
    }

    private func mapEvent(_ event: LocalAgentEventRecord) -> MessageTaskRunEvent {
        MessageTaskRunEvent(
            id: event.eventID,
            eventType: event.eventType,
            message: Self.needsReviewError(from: [event]) ?? event.payload.flatMap {
                Self.string("message", in: $0) ?? Self.string("reason", in: $0)
            },
            createdAt: Self.date(event.createdAtUnixMs)
        )
    }

    private func requireOwner() throws -> String {
        guard let ownerUserID else {
            throw NativeLocalAgentMessageTaskGraphServiceError.notConfigured
        }
        return ownerUserID
    }

    private static func depths(
        tasks: [LocalAgentTaskRecord],
        dependencies: [LocalAgentTaskDependency]
    ) -> [String: Int] {
        var result = Dictionary(uniqueKeysWithValues: tasks.map { ($0.taskID, 0) })
        for _ in tasks.indices {
            var changed = false
            for dependency in dependencies {
                let depth = (result[dependency.prerequisiteTaskID] ?? 0) + 1
                if depth > (result[dependency.taskID] ?? 0) {
                    result[dependency.taskID] = depth
                    changed = true
                }
            }
            if !changed { break }
        }
        return result
    }

    private static func string(_ key: String, in value: LocalAgentJSONValue) -> String? {
        guard case let .object(object) = value,
              case let .string(result)? = object[key] else { return nil }
        return result
    }

    private static func value(_ key: String, in value: LocalAgentJSONValue) -> LocalAgentJSONValue? {
        guard case let .object(object) = value else { return nil }
        return object[key]
    }

    private static func strings(_ key: String, in value: LocalAgentJSONValue) -> [String] {
        guard case let .object(object) = value,
              case let .array(values)? = object[key] else { return [] }
        return values.compactMap { value in
            guard case let .string(result) = value else { return nil }
            return result
        }
    }

    private static func bool(_ key: String, in value: LocalAgentJSONValue) -> Bool? {
        guard case let .object(object) = value,
              case let .bool(result)? = object[key] else { return nil }
        return result
    }

    private static func json(_ value: LocalAgentJSONValue) -> String? {
        guard let data = try? JSONEncoder().encode(value) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    private static func date(_ milliseconds: Int64) -> Date {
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

private extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}
