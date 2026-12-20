import ChatOSAgentRuntime
import Darwin
import Dispatch
import Foundation
import XCTest
@testable import ChatOSConnector

actor AgentWorkerRecordedEvents {
    var values: [(AgentRunCheckpoint, AgentRunEvent)] = []

    func append(checkpoint: AgentRunCheckpoint, event: AgentRunEvent) {
        values.append((checkpoint, event))
    }

    func kinds() -> [String] { values.map { $0.1.kind } }
}

struct AgentWorkerTestModel: AgentModelClient {
    let memoryCapabilitySnapshot = try? AgentModelCapabilitySnapshot(
        revision: "worker-test-capability-v1", contextWindowTokens: 200_000, outputReserveTokens: 30_000,
        protocolOverheadEstimatorID: "responses-json-v1", tokenizerID: nil
    )

    func complete(
        messages: [AgentMessage],
        tools: [AgentToolDefinition],
        timeout: TimeInterval
    ) async throws -> AgentMessage {
        XCTAssertTrue(tools.contains { $0.name == "finish" })
        return .init(role: .assistant, toolCalls: [
            .init(id: "finish-call", name: "finish", arguments: "{}"),
        ])
    }
}

actor AgentWorkerSpecificReminderModel: AgentModelClient {
    private var callCount = 0
    private var sawSpecificReminder = false

    func complete(
        messages: [AgentMessage],
        tools: [AgentToolDefinition],
        timeout: TimeInterval
    ) async throws -> AgentMessage {
        callCount += 1
        if callCount == 1 {
            return .init(role: .assistant, content: "我已完成。")
        }
        sawSpecificReminder = messages.contains {
            $0.role == .user && $0.content.contains("#2 [failed] 编译并运行测试")
        }
        return .init(role: .assistant, toolCalls: [
            .init(id: "finish-after-reminder", name: "finish", arguments: "{}"),
        ])
    }

    func didReceiveSpecificReminder() -> Bool { sawSpecificReminder }
}

actor AgentWorkerTestMemory: AgentMemoryServicing {
    var messages: [AgentMemoryEntry] = []

    func ensureThread() async throws {}

    func sync(_ entries: [AgentMemoryEntry], reconciling: Bool) async throws {
        messages.append(contentsOf: entries)
    }

    func compose(_ request: AgentMemoryComposeRequest) async throws -> AgentMemoryContext {
        return .init(blocks: [], recentRecords: messages.filter { $0.conversationTurnID != request.currentTurnID }.map {
            .init(id: $0.id, message: $0.message)
        })
    }
}

actor AgentWorkerProcessGate {
    private var blocked = false
    var released = false
    private var blockedWaiters: [CheckedContinuation<Void, Never>] = []
    private var releaseWaiters: [CheckedContinuation<Void, Never>] = []

    func block() async {
        blocked = true
        let waiters = blockedWaiters
        blockedWaiters.removeAll()
        waiters.forEach { $0.resume() }
        guard !released else { return }
        await withCheckedContinuation { releaseWaiters.append($0) }
    }

    func waitUntilBlocked() async {
        guard !blocked else { return }
        await withCheckedContinuation { blockedWaiters.append($0) }
    }

    func release() {
        released = true
        let waiters = releaseWaiters
        releaseWaiters.removeAll()
        waiters.forEach { $0.resume() }
    }
}

actor AgentWorkerProcessIDs {
    var values: [Int32] = []

    func append(_ value: Int32) { values.append(value) }

    func waitForCount(_ count: Int) async -> [Int32] {
        for _ in 0..<100 {
            if values.count >= count { return Array(values.prefix(count)) }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return values
    }
}

struct AgentWorkerGatedModel: AgentModelClient {
    let gate: AgentWorkerProcessGate
    let shouldWait: Bool
    let callID: String

    func complete(
        messages: [AgentMessage],
        tools: [AgentToolDefinition],
        timeout: TimeInterval
    ) async throws -> AgentMessage {
        if shouldWait { await gate.block() }
        return .init(role: .assistant, toolCalls: [
            .init(id: callID, name: "finish", arguments: "{}"),
        ])
    }
}

actor AgentWorkerCancellationProbe {
    private var started = false
    var waiters: [CheckedContinuation<Void, Never>] = []

    func markStarted() {
        started = true
        let current = waiters
        waiters.removeAll()
        current.forEach { $0.resume() }
    }

    func waitUntilStarted() async {
        guard !started else { return }
        await withCheckedContinuation { waiters.append($0) }
    }
}

actor AgentWorkerAuthorizationGate {
    private var authorizationCount = 0
    private var workerAuthorizationStarted = false
    var released = false
    private var startWaiters: [CheckedContinuation<Void, Never>] = []
    private var releaseWaiters: [CheckedContinuation<Void, Never>] = []

    func authorize() async {
        authorizationCount += 1
        guard authorizationCount == 2 else { return }
        workerAuthorizationStarted = true
        let waiters = startWaiters
        startWaiters.removeAll()
        waiters.forEach { $0.resume() }
        guard !released else { return }
        await withCheckedContinuation { releaseWaiters.append($0) }
    }

    func waitUntilWorkerAuthorization() async {
        guard !workerAuthorizationStarted else { return }
        await withCheckedContinuation { startWaiters.append($0) }
    }

    func release() {
        released = true
        let waiters = releaseWaiters
        releaseWaiters.removeAll()
        waiters.forEach { $0.resume() }
    }
}

struct AgentWorkerBlockingAuthorizationModel: AgentModelClient {
    let configuration: AgentWorkerModelTransportConfiguration
    let gate: AgentWorkerAuthorizationGate

    var usesServerSideCompaction: Bool { configuration.usesServerSideCompaction }
    var workerTransportConfiguration: AgentWorkerModelTransportConfiguration? { configuration }

    func validateWorkerTransportAuthorization() async throws {
        await gate.authorize()
    }

    func complete(
        messages: [AgentMessage],
        tools: [AgentToolDefinition],
        timeout: TimeInterval
    ) async throws -> AgentMessage {
        throw AgentRuntimeError.invalidResponse
    }
}

struct AgentWorkerWriteModel: AgentModelClient {
    func complete(
        messages: [AgentMessage],
        tools: [AgentToolDefinition],
        timeout: TimeInterval
    ) async throws -> AgentMessage {
        .init(role: .assistant, toolCalls: [
            .init(id: "write-call", name: "write_state", arguments: "{}"),
        ])
    }
}

actor AgentWorkerCheckpointProbe {
    private var latest: AgentRunCheckpoint?

    func record(checkpoint: AgentRunCheckpoint, event: AgentRunEvent) {
        latest = checkpoint
    }

    func latestCheckpoint() -> AgentRunCheckpoint? { latest }
}

actor AgentWorkerExecutionCount {
    var count = 0
    func increment() { count += 1 }
    func value() -> Int { count }
}

struct AgentWorkerCancellationModel: AgentModelClient {
    let probe: AgentWorkerCancellationProbe

    func complete(
        messages: [AgentMessage],
        tools: [AgentToolDefinition],
        timeout: TimeInterval
    ) async throws -> AgentMessage {
        await probe.markStarted()
        try await Task.sleep(for: .seconds(60))
        return .init(role: .assistant)
    }
}

actor AgentWorkerDirectModelProbe {
    var authorizations = 0
    var parentModelCalls = 0

    func authorize() { authorizations += 1 }
    func recordParentModelCall() { parentModelCalls += 1 }
    func snapshot() -> (authorizations: Int, parentModelCalls: Int) {
        (authorizations, parentModelCalls)
    }
}

struct AgentWorkerDirectModel: AgentModelClient {
    let configuration: AgentWorkerModelTransportConfiguration
    let probe: AgentWorkerDirectModelProbe

    var usesServerSideCompaction: Bool { configuration.usesServerSideCompaction }
    var workerTransportConfiguration: AgentWorkerModelTransportConfiguration? { configuration }

    func validateWorkerTransportAuthorization() async throws {
        await probe.authorize()
    }

    func complete(
        messages: [AgentMessage],
        tools: [AgentToolDefinition],
        timeout: TimeInterval
    ) async throws -> AgentMessage {
        await probe.recordParentModelCall()
        throw AgentRuntimeError.invalidResponse
    }
}

private enum AgentWorkerAuthenticationError: LocalizedError {
    case sessionChanged
    var errorDescription: String? { "authentication session changed" }
}

actor AgentWorkerAuthenticationSession {
    private var valid = true
    private var validations = 0

    func validate() throws {
        validations += 1
        guard valid else { throw AgentWorkerAuthenticationError.sessionChanged }
    }

    func invalidate() { valid = false }
    func validationCount() -> Int { validations }
}

struct AgentWorkerSessionBoundModel: AgentModelClient {
    let configuration: AgentWorkerModelTransportConfiguration
    let session: AgentWorkerAuthenticationSession

    var usesServerSideCompaction: Bool { configuration.usesServerSideCompaction }
    var workerTransportConfiguration: AgentWorkerModelTransportConfiguration? { configuration }

    func validateWorkerTransportAuthorization() async throws {
        try await session.validate()
    }

    func complete(
        messages: [AgentMessage],
        tools: [AgentToolDefinition],
        timeout: TimeInterval
    ) async throws -> AgentMessage {
        throw AgentRuntimeError.invalidResponse
    }
}
