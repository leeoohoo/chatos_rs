import ChatOSAgentRuntime
@testable import ChatOSConnector
import ChatOSCore
import Foundation
import XCTest

actor VoiceTestMemory: AgentMemoryServicing {
    nonisolated let usesDeviceMemory = true
    private(set) var scope: AgentMemoryScope?
    private(set) var records: [AgentMemoryContextRecord] = []
    private var blocks: [AgentMemoryContextBlock] = []
    private var fail = false

    func bind(_ newScope: AgentMemoryScope) { scope = newScope }
    func failNextImport() { fail = true }
    func replaceMemory(_ text: String?) {
        records.removeAll()
        blocks = text.map { [.init(blockType: "agent_memory_fact", text: $0)] } ?? []
    }
    func ensureThread() async throws {}
    func sync(_ entries: [AgentMemoryEntry], reconciling: Bool) async throws {
        for entry in entries where !records.contains(where: { $0.id == entry.id }) {
            records.append(.init(id: entry.id, message: entry.message))
        }
        if fail { fail = false; throw AgentRuntimeError.timeout }
    }
    func compose(_ request: AgentMemoryComposeRequest) async throws -> AgentMemoryContext {
        .init(blocks: blocks, recentRecords: records)
    }
}

actor VoiceModel: AgentServiceProviding, AgentModelClient {
    private(set) var requests = [[AgentMessage]]()
    private var summary = "聊了天空的颜色。"
    func setSummary(_ text: String) { summary = text }
    private var failOnce = false
    private var paused = true

    func resume() { paused = false }
    func failSummaryOnce() { failOnce = true }

    func makeAgentModel(configID: String, policy: AgentRunPolicy, thinkingLevel: String?) async throws -> any AgentModelClient {
        XCTAssertEqual(configID, "model")
        XCTAssertEqual(thinkingLevel, "low")
        return self
    }

    func makeAgentModel(configID: String, policy: AgentRunPolicy) async throws -> any AgentModelClient {
        throw AgentRuntimeError.invalidPolicy
    }

    private var host: NativeLocalAgentHostLifecycle?
    func useHost(_ host: NativeLocalAgentHostLifecycle) { self.host = host }
    nonisolated let device = VoiceTestMemory()
    nonisolated var memoryCapabilitySnapshot: AgentModelCapabilitySnapshot? {
        try? .init(revision: "device-v2-voice", contextWindowTokens: 16_384, outputReserveTokens: 0,
                   protocolOverheadEstimatorID: "test", tokenizerID: nil)
    }
    func makeAgentMemory(scope: AgentMemoryScope) async throws -> any AgentMemoryServicing {
        if let host { return NativeDeviceAgentMemory(host: host, scope: scope) }
        await device.bind(scope)
        return device
    }

    func complete(messages: [AgentMessage], tools: [AgentToolDefinition], timeout: TimeInterval) async throws -> AgentMessage {
        throw AgentRuntimeError.invalidResponse
    }

    func stream(messages: [AgentMessage], tools: [AgentToolDefinition], timeout: TimeInterval,
                onEvent: @escaping @Sendable (AgentModelStreamEvent) async -> Void) async throws -> AgentMessage {
        XCTAssertTrue(tools.isEmpty)
        requests.append(messages)
        if messages.last?.content.contains(#""previous_summary":"#) == true {
            if failOnce { failOnce = false; throw AgentRuntimeError.timeout }
            return .init(role: .assistant, content: summary)
        }
        if messages.last?.content.contains(#""result":"#) == true && messages.last?.content.contains(#""question":"#) == true {
            return .init(role: .assistant, content: "上海有雨，记得带伞。")
        }
        if messages.last?.content == "现在怎么样" {
            await onEvent(.textDelta("<AGENT>"))
            return .init(role: .assistant, content: "<AGENT>")
        }
        if messages.last?.content == "你好" {
            await onEvent(.textDelta("你"))
            await onEvent(.textDelta("好。"))
            while paused && !Task.isCancelled { try? await Task.sleep(for: .milliseconds(5)) }
            await onEvent(.textDelta("很高兴见到你。"))
            return .init(role: .assistant, content: "你好。很高兴见到你。")
        }
        return .init(role: .assistant, content: "因为光的散射。")
    }
}
