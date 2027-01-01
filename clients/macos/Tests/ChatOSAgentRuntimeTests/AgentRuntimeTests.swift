import Foundation
import XCTest
@testable import ChatOSAgentRuntime

final class AgentRuntimeTests: XCTestCase {
    func testRepeatedEmptySendWithInterveningReadDoesNotHitProviderOrDisableCorrection() async throws {
        var send = AgentToolDefinition(name: "send", description: "message", schema: Data(
            #"{"type":"object","properties":{"content":{"type":"string","minLength":1},"document_refs":{"type":"array","items":{"type":"string"}}}}"#.utf8
        ), effect: .write)
        send.payloadRule = .init(text: "content", references: "document_refs", feedback: "provide text or attachments")
        let schema = Data(#"{"type":"object","properties":{},"additionalProperties":false}"#.utf8)
        let tools = [send, AgentToolDefinition(name: "read", description: "read", schema: schema),
                     AgentToolDefinition(name: "finish", description: "finish", schema: schema, effect: .terminal)]
        var state = AgentRunCheckpoint(scope: "feedback", messages: [.init(role: .user, content: "work")])
        state.toolVisibility = .init(names: tools.map(\.name))
        state.toolVisibility?.hasAttachmentDraft = false
        let result = try await AgentRuntime().run(checkpoint: state, scope: state.scope, policy: .init(),
            model: InvalidMessageModel(), tools: tools, execute: { call in
                XCTAssertFalse(call.id.hasPrefix("invalid"), "invalid payload reached provider")
                var outcome = AgentToolOutcome(call.name == "read" ? String(repeating: "x", count: 1000) : call.id)
                if call.id == "other" {
                    var next = AgentToolVisibility(names: ["read", "finish", "send"])
                    next.hasAttachmentDraft = true
                    outcome.toolVisibility = next
                }
                return outcome
            })
        XCTAssertEqual(result.status, .completed)
        XCTAssertEqual(result.receipts["invalid1"]?.content, "provide text or attachments")
        XCTAssertTrue(result.receipts["invalid2"]?.content.contains("× 2") == true)
        XCTAssertTrue(result.receipts["invalid3"]?.isError == true)
        XCTAssertEqual(result.receipts["other"]?.content.count, 1000)
        XCTAssertTrue(result.messages.contains { $0.role == .tool && $0.toolCallID == "other" && $0.content.contains("tool_result_reference") })
        XCTAssertNil(result.invalidToolInputs?["send"])
        XCTAssertEqual(result.receipts["attachment"]?.isError, false)
        XCTAssertEqual(result.receipts["reply"]?.isError, false)
    }

    func testDefaultBudgetIs600() throws {
        let settings = AgentRuntimePreferences()
        XCTAssertEqual(settings.effective(.story).maximumModelCalls, 600)
        XCTAssertEqual(settings.effective(.approval).maximumModelCalls, 600)
        XCTAssertEqual(settings.global.maximumRequestRetries, 2)
        let payload = try JSONSerialization.jsonObject(with: JSONEncoder().encode(settings.global)) as? [String: Any]
        XCTAssertNil(payload?["context"])
        try settings.validate()
    }

    func testManagedSettingsOverrideLegacyLocalPreferences() throws {
        let name = "AgentManagedSettingsTests.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        var legacy = AgentRuntimePreferences()
        legacy.global.maximumModelCalls = 111
        defaults.set(try JSONEncoder().encode(legacy), forKey: "chatos.agent-runtime.settings.v1")

        var managed = AgentRuntimePreferences()
        managed.global.maximumModelCalls = 725
        let store = AgentSettingsStore(suiteName: name)
        try store.saveManaged(managed)

        XCTAssertEqual(try store.load(), managed)
    }

    func testManagedSettingsSkipIdenticalWritesAndStillRemoveLegacyValue() throws {
        let name = "AgentManagedSettingsIdempotencyTests.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        var managed = AgentRuntimePreferences()
        managed.global.maximumModelCalls = 725
        let store = AgentSettingsStore(suiteName: name)

        XCTAssertTrue(try store.saveManagedIfChanged(managed))
        for _ in 0..<20 {
            XCTAssertFalse(try store.saveManagedIfChanged(managed))
        }

        defaults.set(Data("legacy".utf8), forKey: "chatos.agent-runtime.settings.v1")
        XCTAssertTrue(try store.saveManagedIfChanged(managed))
        XCTAssertNil(defaults.object(forKey: "chatos.agent-runtime.settings.v1"))
        for _ in 0..<20 {
            XCTAssertFalse(try store.saveManagedIfChanged(managed))
        }
    }

    func testLegacyRetryDefaultMigratesOnce() throws {
        let name = "AgentRetryMigrationTests.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        var old = AgentRuntimePreferences()
        old.global.maximumRequestRetries = 5
        defaults.set(try JSONEncoder().encode(old), forKey: "chatos.agent-runtime.settings.v1")

        let migrated = try AgentSettingsStore(suiteName: name).load()
        XCTAssertEqual(migrated.global.maximumRequestRetries, 2)

        var explicitlyChanged = migrated
        explicitlyChanged.global.maximumRequestRetries = 5
        try AgentSettingsStore(suiteName: name).save(explicitlyChanged)
        XCTAssertEqual(try AgentSettingsStore(suiteName: name).load().global.maximumRequestRetries, 5)
    }

    func testContextEstimateReturnsApproximateTokensRatherThanRawBytes() throws {
        let messages = [AgentMessage(role: .user, content: String(repeating: "x", count: 4_000))]
        let estimate = try AgentContextBudget.estimate(messages: messages, tools: [])
        XCTAssertGreaterThan(estimate, 900)
        XCTAssertLessThan(estimate, 1_200)
    }

    func testLegacyCheckpointWithoutInstructionBundlesStillDecodes() throws {
        var checkpoint = AgentRunCheckpoint(
            scope: "legacy",
            messages: [.init(role: .system, content: "persisted instructions")]
        )
        checkpoint.instructionBundles = [
            .init(
                name: "future-skill",
                version: 2,
                contentSHA256: String(repeating: "a", count: 64),
                language: "en-US",
                audience: "manager"
            ),
        ]
        let encoded = try JSONEncoder().encode(checkpoint)
        var object = try XCTUnwrap(
            JSONSerialization.jsonObject(with: encoded) as? [String: Any]
        )
        object.removeValue(forKey: "instructionBundles")

        let legacyData = try JSONSerialization.data(withJSONObject: object)
        let decoded = try JSONDecoder().decode(AgentRunCheckpoint.self, from: legacyData)

        XCTAssertEqual(decoded.scope, "legacy")
        XCTAssertEqual(decoded.messages.first?.content, "persisted instructions")
        XCTAssertTrue(decoded.instructionBundleItems.isEmpty)
    }

    func testDeterministicCompletionCheckFinishesWithoutAnotherModelCall() async throws {
        let checkpoint = AgentRunCheckpoint(scope: "test", messages: [.init(role: .user, content: "work")])
        let model = CompletionCheckModel()
        let result = try await AgentRuntime().run(
            checkpoint: checkpoint, scope: "test", policy: .init(), model: model, tools: [],
            execute: { _ in .failure("unexpected") }, completionCheck: { "validated result" }
        )
        XCTAssertEqual(result.status, .completed)
        XCTAssertEqual(result.result, "validated result")
        XCTAssertEqual(result.modelCalls, 0)
        let callCount = await model.callCount
        XCTAssertEqual(callCount, 0)
    }

    func testEstimatedContextNeverStopsTheCurrentTurnOrToolSchema() async throws {
        for serverCompaction in [false, true] {
            for (textSize, toolSize) in [(120_000, 6), (240_000, 6), (7, 240_000)] {
                let model = ContextBoundaryModel(
                    usesServerSideCompaction: serverCompaction,
                    contextWindowTokens: 50_000,
                    outputReserveTokens: 30_000
                )
                let result = try await AgentRuntime().run(
                    checkpoint: .init(scope: "budget", messages: [
                        .init(role: .user, content: String(repeating: "x", count: textSize))
                    ]),
                    scope: "budget", policy: .init(), model: model,
                    tools: [.init(
                        name: "finish", description: String(repeating: "t", count: toolSize),
                        schema: Data(#"{"type":"object","properties":{},"additionalProperties":false}"#.utf8),
                        effect: .terminal
                    )],
                    execute: { _ in .init("done") }
                )
                XCTAssertEqual(result.status, .completed)
                let callCount = await model.callCount
                XCTAssertEqual(callCount, 1)
            }
        }
    }

    func testToollessSummaryReceivesSpecificIncompletionReminder() async throws {
        let checkpoint = AgentRunCheckpoint(
            scope: "specific-reminder",
            messages: [.init(role: .user, content: "完成任务")]
        )
        let model = SpecificReminderModel()
        let result = try await AgentRuntime().run(
            checkpoint: checkpoint,
            scope: "specific-reminder",
            policy: .init(),
            model: model,
            tools: [.init(
                name: "finish",
                description: "结束",
                schema: Data(#"{"type":"object","properties":{},"additionalProperties":false}"#.utf8),
                effect: .terminal
            )],
            execute: { call in
                XCTAssertEqual(call.name, "finish")
                return .init("done")
            },
            incompletionReminder: {
                "仍未通过：#2 [failed] 编译并运行测试。请继续调用工具。"
            }
        )
        XCTAssertEqual(result.status, .completed)
        XCTAssertEqual(result.result, "done")
        let sawSpecificReminder = await model.sawSpecificReminder
        XCTAssertTrue(sawSpecificReminder)
    }
}

private actor CompletionCheckModel: AgentModelClient {
    nonisolated let memoryCapabilitySnapshot: AgentModelCapabilitySnapshot?
    init(capability: AgentModelCapabilitySnapshot? = nil) { memoryCapabilitySnapshot = capability }
    var callCount = 0
    func complete(messages: [AgentMessage], tools: [AgentToolDefinition], timeout: TimeInterval) async throws -> AgentMessage {
        callCount += 1
        return .init(role: .assistant)
    }
}

private actor ContextBoundaryModel: AgentModelClient {
    nonisolated let usesServerSideCompaction: Bool
    nonisolated let memoryCapabilitySnapshot: AgentModelCapabilitySnapshot?
    private(set) var callCount = 0

    init(usesServerSideCompaction: Bool, contextWindowTokens: Int, outputReserveTokens: Int) {
        self.usesServerSideCompaction = usesServerSideCompaction
        memoryCapabilitySnapshot = try? .init(
            revision: "context-boundary-test",
            contextWindowTokens: contextWindowTokens,
            outputReserveTokens: outputReserveTokens,
            protocolOverheadEstimatorID: "responses-json-v1",
            tokenizerID: nil
        )
    }

    func complete(
        messages: [AgentMessage],
        tools: [AgentToolDefinition],
        timeout: TimeInterval
    ) async throws -> AgentMessage {
        callCount += 1
        return .init(role: .assistant, toolCalls: [
            .init(id: "finish", name: "finish", arguments: "{}"),
        ])
    }
}

private actor SpecificReminderModel: AgentModelClient {
    private(set) var sawSpecificReminder = false
    private var callCount = 0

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
        return .init(role: .assistant, toolCalls: [.init(
            id: "finish-after-reminder",
            name: "finish",
            arguments: "{}"
        )])
    }
}

private actor InvalidMessageModel: AgentModelClient {
    var step = 0
    func complete(messages: [AgentMessage], tools: [AgentToolDefinition], timeout: TimeInterval) async throws -> AgentMessage {
        step += 1
        XCTAssertEqual(tools.contains { $0.name == "send" }, step != 4)
        if let send = tools.first(where: { $0.name == "send" }) {
            let schema = try XCTUnwrap(JSONSerialization.jsonObject(with: send.schema) as? [String: Any])
            XCTAssertEqual((schema["required"] as? [String])?.contains("content") == true, step < 5)
        }
        let calls: [AgentToolCall]
        switch step {
        case 1: calls = [.init(id: "invalid1", name: "send", arguments: "{}")]
        case 2: calls = [.init(id: "work", name: "read", arguments: "{}")]
        case 3: calls = [.init(id: "invalid2", name: "send", arguments: #"{"content":""}"#),
                         .init(id: "invalid3", name: "send", arguments: #"{"content":"    "}"#)]
        case 4: calls = [.init(id: "other", name: "read", arguments: "{}")]
        case 5: calls = [.init(id: "attachment", name: "send", arguments: #"{"document_refs":["report"]}"#)]
        case 6: calls = [.init(id: "reply", name: "send", arguments: #"{"content":"done"}"#)]
        default: calls = [.init(id: "done", name: "finish", arguments: "{}")]
        }
        return .init(role: .assistant, toolCalls: calls)
    }
}
