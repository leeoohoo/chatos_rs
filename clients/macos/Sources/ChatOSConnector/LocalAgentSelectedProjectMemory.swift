import ChatOSAgentRuntime
import ChatOSCore
import Foundation

/// Keep the raw communication thread singular. Multi-project recalls contribute only
/// project-owned summaries/facts from independently scoped compose responses.
struct LocalAgentSelectedProjectMemory: AgentMemoryServicing {
    let primary: any AgentMemoryServicing
    var usesDeviceMemory: Bool { primary.usesDeviceMemory }
    let services: any AgentServiceProviding
    let scope: AgentMemoryScope
    let projects: [ProjectAgentMessageProject]

    func ensureThread() async throws { try await primary.ensureThread() }
    func sync(_ entries: [AgentMemoryEntry], reconciling: Bool) async throws {
        try await primary.sync(entries, reconciling: reconciling)
    }
    func compactSummary() async throws { try await primary.compactSummary() }
    func flushSummary() async throws { try await primary.flushSummary() }

    func compose(_ request: AgentMemoryComposeRequest) async throws -> AgentMemoryContext {
        let perProject = min(800, request.availableMemoryTokens / (projects.count * 4))
        guard perProject >= 96 else { return try await primary.compose(request) }
        func budget(_ tokens: Int) throws -> AgentMemoryComposeRequest {
            try .init(modelCapability: request.modelCapability, queryText: request.queryText,
                      currentTurnID: request.currentTurnID, availableMemoryTokens: tokens)
        }
        let projectRequest = try budget(perProject)
        async let main = primary.compose(try budget(request.availableMemoryTokens - perProject * projects.count))
        let summaries = try await NativeLocalAgentBoundedLoader.load(projects, maximumConcurrentTasks: 4) { project in
            do {
                let projectScope = try AgentMemoryScope(
                    tenantID: scope.tenantID, agentID: String(scope.subjectID.dropFirst("agent:".count)),
                    agentName: scope.agentName, projectID: project.id, runID: scope.runID, runtimeScope: scope.runtimeScope
                )
                let memory = try await services.makeAgentMemory(scope: projectScope)
                let context = try await memory.compose(projectRequest)
                let blocks = context.blocks.filter {
                    ["project_summary_recent", "project_summary_rollup", "project_memory_fact"].contains($0.blockType)
                }
                guard !blocks.isEmpty else { return [AgentMemoryContextBlock]() }
                let text = blocks.map(\.text).joined(separator: "\n\n")
                return [.init(blockType: "project_memory", text: "Project: \(project.name)\n\(text)")]
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                return []
            }
        }
        let context = try await main
        return .init(blocks: context.blocks + summaries.flatMap { $0 }, recentRecords: context.recentRecords,
                     needsCompaction: context.needsCompaction, budgetUsedTokens: nil,
                     pendingRecordCount: context.pendingRecordCount)
    }
}
