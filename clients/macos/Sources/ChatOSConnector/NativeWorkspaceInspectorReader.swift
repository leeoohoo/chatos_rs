import ChatOSCore
import Foundation

/// Scoped to one accepted workspace read. A different Turn, a historical Run
/// or a later page always goes through the ordinary live lookup.
actor NativeWorkspaceInspectorReader: MessageTaskInspectorReading {
    private let service: NativeLocalAgentMessageTaskGraphService
    private let graph: LocalAgentMessageTaskGraph
    private let owner: String
    private let generation: UUID
    private let messageID: String
    private let lookup: MessageTaskLookup?
    private var selection: (task: MessageTask, run: MessageTaskRun?)?

    init(
        service: NativeLocalAgentMessageTaskGraphService,
        graph: LocalAgentMessageTaskGraph,
        owner: String,
        generation: UUID,
        messageID: String,
        lookup: MessageTaskLookup?
    ) {
        self.service = service
        self.graph = graph
        self.owner = owner
        self.generation = generation
        self.messageID = messageID
        self.lookup = lookup
    }

    func fetchTask(
        messageID: String, taskID: String, lookup: MessageTaskLookup?
    ) async throws -> MessageTask {
        try await checkSession()
        selection = nil
        guard messageID == self.messageID, lookup == self.lookup,
              graph.sourceUserMessageID == nil || graph.sourceUserMessageID == messageID,
              let node = graph.nodes.first(where: { $0.task.taskID == taskID }) else {
            return try await service.fetchTask(messageID: messageID, taskID: taskID, lookup: lookup)
        }
        let detail = try await service.mapInspectorTask(node, in: graph)
        try await checkSession()
        selection = detail
        return detail.task
    }

    func fetchRun(
        messageID: String, runID: String, lookup: MessageTaskLookup?,
        includeEvents: Bool, eventLimit: Int, eventOffset: Int
    ) async throws -> MessageTaskRunDetail {
        try await checkSession()
        guard messageID == self.messageID, lookup == self.lookup, eventOffset == 0,
              let selection, let run = selection.run, run.id == runID,
              run.taskID == selection.task.id else {
            return try await service.fetchRun(
                messageID: messageID, runID: runID, lookup: lookup,
                includeEvents: includeEvents, eventLimit: eventLimit, eventOffset: eventOffset
            )
        }
        var task = selection.task
        // An explicit Run lookup uses that Run's result in preference to the Task summary.
        task.resultSummary = run.resultSummary ?? run.reportContent
        let result = try await service.runPage(
            owner: owner, task: task, run: run,
            includeEvents: includeEvents, eventLimit: eventLimit, eventOffset: eventOffset
        )
        try await checkSession()
        return result
    }

    private func checkSession() async throws {
        try Task.checkCancellation()
        guard await service.ownerGeneration == generation else { throw CancellationError() }
    }
}
