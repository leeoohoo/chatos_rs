import ChatOSAgentRuntime
@testable import ChatOSConnector
import ChatOSCore
import Foundation
import XCTest

enum SchedulerTestError: Error {
    case memoryOffline
}

protocol MemoryCapableTestModel: AgentModelClient {}

extension MemoryCapableTestModel {
    nonisolated var memoryCapabilitySnapshot: AgentModelCapabilitySnapshot? {
        try? AgentModelCapabilitySnapshot(
            revision: "scheduler-test-capability-v1",
            contextWindowTokens: 200_000,
            outputReserveTokens: 30_000,
            protocolOverheadEstimatorID: "responses-json-v1",
            tokenizerID: nil
        )
    }
}
struct MemoryOfflineSchedulerServices: AgentServiceProviding {
    func makeAgentModel(
        configID: String,
        policy: AgentRunPolicy
    ) async throws -> any AgentModelClient {
        XCTFail("Memory 未连接时不应调用模型")
        return SchedulerTestModel()
    }

    func makeAgentMemory(scope: AgentMemoryScope) async throws -> any AgentMemoryServicing {
        SchedulerOfflineMemory()
    }
}

struct SchedulerOfflineMemory: AgentMemoryServicing {
    func ensureThread() async throws { throw URLError(.timedOut) }
    func sync(_ entries: [AgentMemoryEntry], reconciling: Bool) async throws {
        throw SchedulerTestError.memoryOffline
    }
    func compose(_ request: AgentMemoryComposeRequest) async throws -> AgentMemoryContext {
        _ = request
        throw SchedulerTestError.memoryOffline
    }
}

struct SchedulerTestServices: AgentServiceProviding {
    var expectedThinkingLevel: String?
    private let memoryRegistry: SchedulerTestMemoryRegistry

    init(expectedThinkingLevel: String? = nil) {
        self.expectedThinkingLevel = expectedThinkingLevel
        self.memoryRegistry = SchedulerTestMemoryRegistry()
    }

    func makeAgentModel(
        configID: String,
        policy: AgentRunPolicy
    ) async throws -> any AgentModelClient {
        XCTAssertEqual(configID, "local-model")
        return SchedulerTestModel()
    }

    func makeAgentModel(
        configID: String,
        policy: AgentRunPolicy,
        thinkingLevel: String?
    ) async throws -> any AgentModelClient {
        XCTAssertEqual(configID, "local-model")
        XCTAssertEqual(thinkingLevel, expectedThinkingLevel)
        return SchedulerTestModel()
    }

    func makeAgentMemory(scope: AgentMemoryScope) async throws -> any AgentMemoryServicing {
        await memoryRegistry.memory(for: scope)
    }
}

/// The production Memory service reconnects to the same durable thread when a Run resumes.
/// Keep that contract in scheduler tests while isolating concurrently executing Runs.
actor SchedulerTestMemoryRegistry {
    private var memoriesByRunID: [UUID: SchedulerTestMemory] = [:]

    func memory(for scope: AgentMemoryScope) -> SchedulerTestMemory {
        if let memory = memoriesByRunID[scope.runID] {
            return memory
        }
        let memory = SchedulerTestMemory()
        memoriesByRunID[scope.runID] = memory
        return memory
    }
}

actor SchedulerTestMemory: AgentMemoryServicing {
    private var records: [Int: AgentMemoryEntry] = [:]

    func ensureThread() async throws {}

    func sync(_ entries: [AgentMemoryEntry], reconciling: Bool) async throws {
        for entry in entries {
            records[entry.index] = entry
        }
    }

    func compose(_ request: AgentMemoryComposeRequest) async throws -> AgentMemoryContext {
        return .init(
            blocks: [],
            recentRecords: records.keys.sorted().compactMap { records[$0] }
                .filter { $0.conversationTurnID != request.currentTurnID }
                .map { .init(id: $0.id, message: $0.message) }
        )
    }
}

struct TodoRetrySchedulerTestServices: AgentServiceProviding {
    let model: TodoRetrySchedulerTestModel
    private let memoryRegistry = SchedulerTestMemoryRegistry()

    func makeAgentModel(
        configID: String,
        policy: AgentRunPolicy
    ) async throws -> any AgentModelClient {
        XCTAssertEqual(configID, "todo-retry-model")
        return model
    }

    func makeAgentMemory(scope: AgentMemoryScope) async throws -> any AgentMemoryServicing {
        await memoryRegistry.memory(for: scope)
    }
}

actor TodoRetrySchedulerTestModel: MemoryCapableTestModel {
    private var requestCount = 0
    private var acceptanceRecorded = false

    func complete(
        messages: [AgentMessage],
        tools: [AgentToolDefinition],
        timeout: TimeInterval
    ) async throws -> AgentMessage {
        requestCount += 1
        if requestCount == 1 {
            throw AgentRuntimeError.invalidResponse
        }
        if !acceptanceRecorded {
            acceptanceRecorded = true
            return .init(role: .assistant, toolCalls: [.init(
                id: "accept-retried-todo",
                name: LocalAgentChatToolProvider.todoAcceptanceUpdateToolName,
                arguments: #"{"criterion_index":1,"status":"passed","evidence":"恢复后验证通过。","requires_human":false}"#
            )])
        }
        XCTAssertTrue(tools.contains {
            $0.name == LocalAgentChatToolProvider.todoCompleteToolName
        })
        return .init(
            role: .assistant,
            toolCalls: [.init(
                id: "complete-retried-todo",
                name: LocalAgentChatToolProvider.todoCompleteToolName,
                arguments: #"{"summary":"恢复原 Run 后完成。"}"#
            )]
        )
    }
}

actor SchedulerTestModel: MemoryCapableTestModel {
    private var requestCount = 0
    private var inboxRead = false

    func complete(
        messages: [AgentMessage],
        tools: [AgentToolDefinition],
        timeout: TimeInterval
    ) async throws -> AgentMessage {
        if messages.first?.content != "system" {
            XCTAssertTrue(messages.contains {
                $0.role == .system && $0.content.contains("chatos-capability-discovery")
            })
            XCTAssertTrue(messages.contains {
                $0.role == .user && $0.content.contains(LocalAgentPromptCatalog.render(.managerWakeUser, language: .english))
            })
        }
        XCTAssertFalse(messages.contains {
            $0.role == .user && $0.content.contains("current_trigger_json")
        })
        if !inboxRead {
            inboxRead = true
            return .init(role: .assistant, toolCalls: [.init(
                id: "read-all-unread",
                name: LocalAgentChatToolProvider.readAllUnreadToolName,
                arguments: "{}"
            )])
        }
        requestCount += 1
        switch requestCount {
        case 1:
            return .init(
                role: .assistant,
                toolCalls: [.init(
                    id: "send-reply",
                    name: LocalAgentChatToolProvider.sendMessageToolName,
                    arguments: #"{"content":"我已在客户端完成本地调度。"}"#
                )]
            )
        case 2:
            return .init(
                role: .assistant,
                toolCalls: [.init(
                    id: "read-schedule",
                    name: LocalAgentChatToolProvider.todoScheduleStateToolName,
                    arguments: "{}"
                )]
            )
        default:
            return .init(
                role: .assistant,
                toolCalls: [.init(
                    id: "complete-cycle",
                    name: LocalAgentChatToolProvider.completeManagerCycleToolName,
                    arguments: "{}"
                )]
            )
        }
    }
}

struct ParallelSchedulerTestServices: AgentServiceProviding {
    let probe: SchedulerConcurrencyProbe
    private let memoryRegistry = SchedulerTestMemoryRegistry()

    func makeAgentModel(
        configID: String,
        policy: AgentRunPolicy
    ) async throws -> any AgentModelClient {
        XCTAssertEqual(configID, "parallel-model")
        return ParallelSchedulerTestModel(probe: probe)
    }

    func makeAgentMemory(scope: AgentMemoryScope) async throws -> any AgentMemoryServicing {
        await memoryRegistry.memory(for: scope)
    }
}

struct SchedulerRollingWindowServices: AgentServiceProviding {
    let probe: RecoveryRollingWindowProbe
    let expectedConfigID: String
    private let memoryRegistry = SchedulerTestMemoryRegistry()

    func makeAgentModel(
        configID: String,
        policy: AgentRunPolicy
    ) async throws -> any AgentModelClient {
        XCTAssertEqual(configID, expectedConfigID)
        return RecoveryRollingWindowModel(probe: probe)
    }

    func makeAgentMemory(scope: AgentMemoryScope) async throws -> any AgentMemoryServicing {
        await memoryRegistry.memory(for: scope)
    }
}

actor RecoveryRollingWindowProbe {
    private var activeCalls = 0
    private var maximumCalls = 0
    private var executionCount = 0
    private var firstStarted = false
    private var firstReleased = false
    private var secondStarted = false
    private var thirdStarted = false
    private var firstStartWaiters: [CheckedContinuation<Void, Never>] = []
    private var firstReleaseWaiters: [CheckedContinuation<Void, Never>] = []

    func beginExecution() async {
        activeCalls += 1
        maximumCalls = max(maximumCalls, activeCalls)
        executionCount += 1
        if executionCount == 1 {
            firstStarted = true
            let startWaiters = firstStartWaiters
            firstStartWaiters.removeAll()
            for waiter in startWaiters { waiter.resume() }
            if !firstReleased {
                await withCheckedContinuation { firstReleaseWaiters.append($0) }
            }
        } else {
            if executionCount == 2 { secondStarted = true }
            if executionCount == 3 { thirdStarted = true }
        }
        activeCalls -= 1
    }

    func waitUntilFirstStarts() async {
        guard !firstStarted else { return }
        await withCheckedContinuation { firstStartWaiters.append($0) }
    }

    func hasThirdStarted() -> Bool {
        thirdStarted
    }

    func hasSecondStarted() -> Bool {
        secondStarted
    }

    func releaseFirst() {
        firstReleased = true
        let waiters = firstReleaseWaiters
        firstReleaseWaiters.removeAll()
        for waiter in waiters { waiter.resume() }
    }

    func maximumConcurrentCalls() -> Int {
        maximumCalls
    }
}

actor RecoveryRollingWindowModel: MemoryCapableTestModel {
    private let probe: RecoveryRollingWindowProbe
    private var inboxRead = false

    init(probe: RecoveryRollingWindowProbe) {
        self.probe = probe
    }

    func complete(
        messages: [AgentMessage],
        tools: [AgentToolDefinition],
        timeout: TimeInterval
    ) async throws -> AgentMessage {
        XCTAssertTrue(tools.contains {
            $0.name == LocalAgentChatToolProvider.completeManagerCycleToolName
        })
        if !inboxRead {
            await probe.beginExecution()
            inboxRead = true
            return .init(role: .assistant, toolCalls: [.init(
                id: "read-all-before-recovery-complete",
                name: LocalAgentChatToolProvider.readAllUnreadToolName,
                arguments: "{}"
            )])
        }
        return .init(role: .assistant, toolCalls: [.init(
            id: "complete-recovered-manager-cycle",
            name: LocalAgentChatToolProvider.completeManagerCycleToolName,
            arguments: "{}"
        )])
    }
}

actor SchedulerConcurrencyProbe {
    private var activeCalls = 0
    private var maximumCalls = 0

    func enter() {
        activeCalls += 1
        maximumCalls = max(maximumCalls, activeCalls)
    }

    func leave() {
        activeCalls -= 1
    }

    func maximumConcurrentCalls() -> Int {
        maximumCalls
    }
}

actor ParallelSchedulerTestModel: MemoryCapableTestModel {
    private let probe: SchedulerConcurrencyProbe
    private var requestCount = 0

    init(probe: SchedulerConcurrencyProbe) {
        self.probe = probe
    }

    func complete(
        messages: [AgentMessage],
        tools: [AgentToolDefinition],
        timeout: TimeInterval
    ) async throws -> AgentMessage {
        await probe.enter()
        try await Task.sleep(for: .milliseconds(50))
        await probe.leave()
        requestCount += 1
        if requestCount == 1 {
            return .init(
                role: .assistant,
                toolCalls: [.init(
                    id: "read-all-unread",
                    name: LocalAgentChatToolProvider.readAllUnreadToolName,
                    arguments: "{}"
                )]
            )
        }
        if requestCount == 2 {
            return .init(
                role: .assistant,
                toolCalls: [.init(
                    id: "send-reply",
                    name: LocalAgentChatToolProvider.sendMessageToolName,
                    arguments: #"{"content":"并行 Agent 已完成。"}"#
                )]
            )
        }
        return .init(
            role: .assistant,
            toolCalls: [.init(
                id: "complete-cycle",
                name: LocalAgentChatToolProvider.completeManagerCycleToolName,
                arguments: "{}"
            )]
        )
    }
}
