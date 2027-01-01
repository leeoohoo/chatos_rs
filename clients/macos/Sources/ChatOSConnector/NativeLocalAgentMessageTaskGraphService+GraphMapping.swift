import ChatOSCore
import Foundation

extension LocalAgentTaskRecord {
    var displayResultSummary: String? {
        status == "failed" || status == "blocked" ? resultSummary.map(ModelFailureSummary.detail) : resultSummary
    }
}

extension NativeLocalAgentMessageTaskGraphService {
    func messageGraph(
        lookup: MessageTaskLookup?
    ) async throws -> LocalAgentMessageTaskGraph? {
        guard let conversationID = lookup?.sessionID?.nonEmptyTaskGraphValue,
              let turnID = lookup?.turnID?.nonEmptyTaskGraphValue else { return nil }
        return try await client.messageGraph(
            ownerUserID: requireOwner(),
            sourceConversationID: conversationID,
            sourceTurnID: turnID,
            sourceUserMessageID: lookup?.sourceUserMessageID
        )
    }

    func mapMessageGraph(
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
            if let run = node.linkedRun {
                task = task.merging(run: mapRun(
                    run,
                    pendingApprovals: pendingApprovals,
                    livePluginActivity: livePluginActivities[run.runID]
                ))
            }
            task.hostPresentation = node.presentation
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
                ?? messageID,
            refreshPolicy: graph.refreshPolicy
        )
    }

    /// A detail request may select an older Run or reveal errors and acceptance
    /// evidence that the bounded graph response did not include.
    func matchingPresentation(
        for node: LocalAgentMessageTaskGraphNode,
        run: MessageTaskRun?
    ) -> MessageTaskHostPresentation? {
        guard let presentation = node.presentation else { return nil }
        guard let run else { return node.linkedRun == nil ? presentation : nil }
        guard let summary = node.linkedRun, summary.runID == run.id,
              summary.status == run.status else { return nil }
        let projected = mapRun(summary)
        guard projected.errorMessage == run.errorMessage,
              projected.acceptanceReport == run.acceptanceReport else { return nil }
        return presentation
    }

    func taskRecord(_ taskID: String, lookup: MessageTaskLookup?) async throws -> LocalAgentTaskRecord {
        if let graph = try await messageGraph(lookup: lookup) {
            guard let task = graph.nodes.lazy.map(\.task).first(where: { $0.taskID == taskID }) else {
                throw NativeLocalAgentMessageTaskGraphServiceError.taskNotFound
            }
            return task
        }
        return try await graphTask(taskID, lookup: lookup).task
    }

    func graphTask(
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

    func matchingGraphs(lookup: MessageTaskLookup?) async throws -> [LocalAgentTaskGraph] {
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

    func mapGraphs(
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

    func mapTask(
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
        let pendingApprovals = await loadPendingApprovals(
            ownerUserID: owner,
            required: ["waiting_tool_result", "needs_review"].contains(run.status)
        )
        var mappedRun = await mapRunWithLiveActivity(run, pendingApprovals: pendingApprovals)
        if mappedRun.activity?.terminal?.isRunning != true, await directTaskIsPaused(task, runID: run.runID) {
            mappedRun.activity = .init(kind: .paused)
        }
        let evidence = task.runEvidenceVersion == 1
            ? try await client.taskRunEvidence(ownerUserID: owner, taskID: task.taskID, runID: run.runID)
            : nil
        if let evidence {
            if mappedRun.errorMessage == nil, run.status == "needs_review" {
                mappedRun.errorMessage = evidence.reviewError
            }
        } else if mappedRun.errorMessage == nil, run.status == "needs_review" {
            mappedRun.errorMessage = try? await needsReviewError(
                ownerUserID: owner,
                runID: run.runID
            )
        }
        mapped = mapped.merging(run: mappedRun)
        if requestedRun != nil {
            mapped.resultSummary = mappedRun.resultSummary ?? mappedRun.reportContent
        }
        if let evidence {
            mapped.processLog = evidence.processLog
            mapped.hostAcceptance = evidence.acceptance
            mapped.acceptanceProgress = evidence.acceptance.checks
            mapped.taskToolStateJSON = evidence.capabilityUsage.flatMap(Self.json)
            return (mapped, mappedRun)
        }
        // Older v53 peers provide only event pages and capability disclosures.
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
            resultSummary: task.displayResultSummary,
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
        if let status = task.displayStatus { return status }
        return taskDisplayStatus(status: task.status, input: task.input, hasRun: task.activeRunID != nil)
    }

    static func taskDisplayStatus(status: String, input: LocalAgentJSONValue, hasRun: Bool) -> String {
        // Compatibility for v53 hosts predating the shared Task projection.
        if ["pending", "ready", "running"].contains(status) {
            switch Self.string("followup_review_state", in: input) {
            case "pending": return "reviewing_followup"
            case "held": return "waiting_confirmation"
            default: break
            }
        }
        return status == "ready" && hasRun ? "queued" : status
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
}
