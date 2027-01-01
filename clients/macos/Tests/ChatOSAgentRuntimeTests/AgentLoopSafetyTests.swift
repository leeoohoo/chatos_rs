import Foundation
import XCTest
@testable import ChatOSAgentRuntime

final class AgentLoopSafetyTests: XCTestCase {
    func testErrorResultsAreReturnedWithOriginalIDsThenModelCanRepair() async throws {
        let model = ScriptModel([
            .init(role: .assistant, toolCalls: [.init(id: "bad", name: "work", arguments: #"{"step":true}"#), .init(id: "unknown", name: "pay", arguments: "{}")]),
            .init(role: .assistant, toolCalls: [.init(id: "finish", name: "finish", arguments: "{}")]),
        ])
        let result = try await run(model) { call in
            XCTAssertEqual(call.name, "finish", "Invalid/unknown tools cannot execute")
            return .init("done")
        }
        XCTAssertEqual(result.status, .completed)
        let second = await model.requests[1]
        XCTAssertEqual(second.filter { $0.role == .tool }.map(\.toolCallID), ["bad", "unknown"])
        XCTAssertEqual(result.receipts["bad"]?.isError, true)
    }

    func testToolImagesStayOutOfHistoryAndFollowTheCompleteResultBatch() async throws {
        let model = ScriptModel([
            .init(role: .assistant, toolCalls: [
                .init(id: "image", name: "work", arguments: #"{"step":1}"#),
                .init(id: "other", name: "work", arguments: #"{"step":2}"#),
            ]),
            .init(role: .assistant, toolCalls: [.init(id: "again", name: "work", arguments: #"{"step":3}"#)]),
            .init(role: .assistant, toolCalls: [.init(id: "finish", name: "finish", arguments: "{}")]),
        ])
        let result = try await run(model) { call in
            var outcome = AgentToolOutcome("metadata")
            if call.id == "image" {
                outcome.modelImage = .init(name: "test.png", mimeType: "image/png", kind: .image,
                                           localFileURL: URL(fileURLWithPath: "/private/test.png"))
            }
            return outcome
        }
        let requests = await model.requests
        XCTAssertEqual(result.status, .completed)
        XCTAssertEqual(requests[1].suffix(3).map(\.role), [.tool, .tool, .user])
        XCTAssertEqual(requests[1].last?.attachmentItems.map(\.name), ["test.png"])
        XCTAssertFalse(requests[1].last!.content.contains("/private/"))
        XCTAssertTrue(requests[2].allSatisfy { $0.attachmentItems.isEmpty })
        XCTAssertEqual(result.messages.filter { $0.role == .user }.count, 1)
        XCTAssertEqual(result.receipts["image"]?.content, "metadata")
    }

    func testMixedTerminalBatchExecutesNeitherTool() async throws {
        let model = ScriptModel([
            .init(role: .assistant, toolCalls: [.init(id: "a", name: "finish", arguments: "{}"), .init(id: "b", name: "work", arguments: #"{"step":1}"#)]),
            .init(role: .assistant, toolCalls: [.init(id: "c", name: "finish", arguments: "{}")]),
        ])
        let result = try await run(model) { call in XCTAssertEqual(call.id, "c"); return .init("done") }
        XCTAssertEqual(result.status, .completed)
        XCTAssertEqual(result.receipts["a"]?.isError, true)
        XCTAssertEqual(result.receipts["b"]?.isError, true)
    }

    func testInFlightBillableOperationIsNeverReplayed() async throws {
        var checkpoint = base
        checkpoint.pendingCalls = [.init(id: "paid", name: "generate", arguments: "{}")]
        checkpoint.inFlightCallID = "paid"
        let model = ScriptModel([])
        let result = try await AgentRuntime().run(checkpoint: checkpoint, scope: base.scope, policy: .init(), model: model,
            tools: [.init(name: "generate", description: "paid", schema: Data(#"{"type":"object"}"#.utf8), effect: .billable)],
            execute: { _ in XCTFail("Cannot replay"); return .init("bad") })
        XCTAssertEqual(result.status, .needsReview)
        XCTAssertEqual(result.modelCalls, 0)
    }

    func testWriteFailurePersistsVisibleInterruptionReason() async throws {
        let model = ScriptModel([
            .init(role: .assistant, toolCalls: [
                .init(id: "write-failure", name: "write", arguments: "{}"),
            ]),
        ])
        let result = try await AgentRuntime().run(
            checkpoint: base,
            scope: base.scope,
            policy: .init(),
            model: model,
            tools: [
                .init(
                    name: "write",
                    description: "write",
                    schema: Data(#"{"type":"object","additionalProperties":false}"#.utf8),
                    effect: .write
                ),
            ],
            execute: { _ in
                throw NSError(domain: "test", code: 1, userInfo: [
                    NSLocalizedDescriptionKey: "database schema is unavailable",
                ])
            }
        )

        XCTAssertEqual(result.status, .needsReview)
        XCTAssertEqual(result.inFlightCallID, "write-failure")
        XCTAssertEqual(result.stopReason, "write 执行中断：database schema is unavailable")
    }

    func testWriteToolRunDeadlineReportsToolSpecificTimeout() async throws {
        let model = ScriptModel([
            .init(role: .assistant, toolCalls: [
                .init(id: "slow-write", name: "write", arguments: "{}"),
            ]),
        ])
        var checkpoint = base
        checkpoint.elapsedSeconds = 9.9
        var policy = AgentRunPolicy()
        policy.runTimeoutSeconds = 10

        let result = try await AgentRuntime().run(
            checkpoint: checkpoint,
            scope: checkpoint.scope,
            policy: policy,
            model: model,
            tools: [
                .init(
                    name: "write",
                    description: "write",
                    schema: Data(#"{"type":"object","additionalProperties":false}"#.utf8),
                    effect: .write
                ),
            ],
            execute: { _ in
                try await Task.sleep(for: .seconds(10))
                return .init("late")
            }
        )

        XCTAssertEqual(result.status, .needsReview)
        XCTAssertTrue(result.stopReason?.contains("工具在 Agent 剩余运行时限内没有返回") == true)
        XCTAssertTrue(result.stopReason?.contains("总时限为 10 秒") == true)
    }

    func testExplicitCancellationOfWriteToolPausesWithoutNeedsReview() async throws {
        let model = ScriptModel([
            .init(role: .assistant, toolCalls: [
                .init(id: "cancelled-write", name: "write", arguments: "{}"),
            ]),
        ])
        let result = try await AgentRuntime().run(
            checkpoint: base,
            scope: base.scope,
            policy: .init(),
            model: model,
            tools: [
                .init(
                    name: "write",
                    description: "write",
                    schema: Data(#"{"type":"object","additionalProperties":false}"#.utf8),
                    effect: .write
                ),
            ],
            execute: { _ in throw CancellationError() }
        )

        XCTAssertEqual(result.status, .paused)
        XCTAssertNotEqual(result.status, .needsReview)
        XCTAssertNil(result.receipts["cancelled-write"])
    }

    func testRetriesConsumeBudget() async throws {
        let model = FailingModel()
        var policy = AgentRunPolicy(); policy.maximumModelCalls = 2
        let delays = DelayRecorder()
        let result = try await AgentRuntime(retrySleeper: { await delays.append($0) }).run(
            checkpoint: base, scope: base.scope, policy: policy,
            model: model, tools: runtimeTestTools, execute: { _ in .init("unused") }
        )
        let recorded = await delays.values
        XCTAssertEqual(recorded, [.seconds(4)], "No wait once the last allowed request fails")
        XCTAssertEqual(result.modelCalls, 2)
        XCTAssertEqual(result.status, .limitReached)
    }

    func testUnavailableServiceUsesLongerVisibleRetriesWithinBudget() async throws {
        let delays = DelayRecorder()
        let eventRecorder = EventRecorder()
        let model = FailingModel()
        var policy = AgentRunPolicy(); policy.maximumModelCalls = 10
        let runtime = AgentRuntime(retrySleeper: { duration in await delays.append(duration) })
        let result = try await runtime.run(
            checkpoint: base, scope: base.scope, policy: policy,
            model: model, tools: runtimeTestTools, execute: { _ in .init("unused") },
            record: { _, event in await eventRecorder.append(event) }
        )
        XCTAssertEqual(result.modelCalls, 3, "Initial request plus two retries")
        XCTAssertEqual(result.status, .failed)
        let recordedDelays = await delays.values
        XCTAssertEqual(recordedDelays, [.seconds(4), .seconds(8)])
        let events = await eventRecorder.values
        let retryEvents = events.filter { $0.kind == "model_retry" }
        XCTAssertEqual(retryEvents.count, 2)
        XCTAssertTrue(retryEvents.last?.detail.contains("2 / 2") == true)
        XCTAssertTrue(retryEvents.last?.detail.contains("8 秒") == true)
        XCTAssertEqual(events.suffix(2).map(\.kind), ["model_service_unavailable", "stopped"])
    }

    func testProviderCooldownSetsAFloorWithoutExtendingTheRunOrReplayingTools() async throws {
        for (hint, budget, expected) in [(45, 120, [45, 45]), (1, 120, [4, 8]), (45, 10, [])] {
            let model = try AgentChatModelClient(baseURL: XCTUnwrap(URL(string: "https://example.invalid")),
                model: "demo", apiKey: "fixture", streamTransport: { _ in
                    .init(statusCode: 503, headers: ["reTRY-aFter": String(hint)],
                          body: AsyncThrowingStream { $0.finish(throwing: URLError(.networkConnectionLost)) })
                })
            let delays = DelayRecorder()
            var policy = AgentRunPolicy()
            policy.runTimeoutSeconds = budget
            let result = try await AgentRuntime(retrySleeper: { await delays.append($0) }).run(
                checkpoint: base, scope: base.scope, policy: policy, model: model,
                tools: runtimeTestTools, execute: { _ in XCTFail("No tool call"); return .init("unused") }
            )
            let recorded = await delays.values
            XCTAssertEqual(recorded, expected.map { Duration.seconds($0) })
            XCTAssertEqual(result.modelCalls, 1 + expected.count)
            XCTAssertEqual(result.status, .failed)
            if hint > budget { XCTAssertTrue(result.stopReason?.contains("45 秒") == true) }
        }
    }

    func testCancellingCooldownPreservesPriorReceiptAndDiscardsPartialCall() async throws {
        let model = InterruptedResponseModel(failsAgain: false, failure: .delayedModelRequest(
            detail: "模型请求暂时失败", minimumSeconds: 45
        ))
        let result = try await AgentRuntime(retrySleeper: { duration in
            XCTAssertEqual(duration, .seconds(45))
            throw CancellationError()
        }).run(
            checkpoint: base, scope: base.scope, policy: .init(), model: model, tools: runtimeTestTools,
            execute: { call in
                XCTAssertEqual(call.id, "prior-tool")
                return .init("confirmed")
            }
        )
        XCTAssertEqual(result.status, .paused)
        XCTAssertEqual(result.modelCalls, 2)
        XCTAssertEqual(result.receipts["prior-tool"]?.content, "confirmed")
        XCTAssertNil(result.receipts["uncommitted-tool"])
        XCTAssertTrue(result.pendingCalls.isEmpty)
    }

    func testExplicitRejectionOverridesBrokenBodyAndRetryHints() async throws {
        for status in [401, 402, 403, 501, 503] {
            let model = try AgentChatModelClient(baseURL: XCTUnwrap(URL(string: "https://example.invalid")),
                model: "demo", apiKey: "fixture", streamTransport: { _ in
                    let pair = AsyncThrowingStream<Data, Error>.makeStream()
                    if status < 500 {
                        pair.continuation.finish(throwing: URLError(.timedOut))
                    } else {
                        if status == 503 {
                            pair.continuation.yield(Data(#"{"error":{"code":"insufficient_quota"}}"#.utf8))
                        }
                        pair.continuation.finish()
                    }
                    return .init(statusCode: status, headers: ["Retry-After": "45"], body: pair.stream)
                })
            let result = try await AgentRuntime(retrySleeper: { _ in XCTFail("Unexpected retry") }).run(
                checkpoint: base, scope: base.scope, policy: .init(), model: model,
                tools: runtimeTestTools, execute: { _ in XCTFail("No tool call"); return .init("unused") }
            )
            XCTAssertEqual(result.modelCalls, 1)
            XCTAssertEqual(result.status, .failed)
            XCTAssertTrue(result.stopReason?.contains("HTTP \(status)") == true)
        }
    }

    func testGateway520UsesBoundedModelRecovery() async throws {
        let recorder = EventRecorder()
        let runtime = AgentRuntime(retrySleeper: { _ in })
        let result = try await runtime.run(
            checkpoint: base, scope: base.scope, policy: .init(),
            model: FailingModel(status: 520), tools: runtimeTestTools, execute: { _ in XCTFail(); return .init("unused") },
            record: { _, event in await recorder.append(event) }
        )
        let events = await recorder.values
        XCTAssertEqual(result.status, .failed)
        XCTAssertEqual(result.modelCalls, 3)
        XCTAssertEqual(events.suffix(2).map(\.kind), ["model_service_unavailable", "stopped"])
        XCTAssertEqual(AgentRuntimeError.unavailableHTTPStatus(in: result.stopReason ?? ""), 520)
        XCTAssertNil(AgentRuntimeError.unavailableHTTPStatus(in: AgentRuntimeError.provider(401).localizedDescription))
    }

    func testRequestTimeoutIsRetriedWithinTheSameRun() async throws {
        let model = TimeoutThenSuccessModel()
        let delays = DelayRecorder()
        var policy = AgentRunPolicy()
        policy.maximumRequestRetries = 1
        let result = try await AgentRuntime(
            retrySleeper: { duration in await delays.append(duration) }
        ).run(
            checkpoint: base,
            scope: base.scope,
            policy: policy,
            model: model,
            tools: runtimeTestTools,
            execute: { call in
                XCTAssertEqual(call.name, "finish")
                return .init("done")
            }
        )

        XCTAssertEqual(result.status, .completed)
        XCTAssertEqual(result.modelCalls, 2)
        let callCount = await model.callCount
        let recordedDelays = await delays.values
        XCTAssertEqual(callCount, 2)
        XCTAssertEqual(recordedDelays, [.seconds(1)])
    }

    func testUnknownResponsesErrorRetriesOnlyThatRequestOnce() async throws {
        for failsAgain in [false, true] {
            let model = InterruptedResponseModel(failsAgain: failsAgain)
            let delays = DelayRecorder()
            let result = try await AgentRuntime(retrySleeper: { await delays.append($0) }).run(
                checkpoint: base, scope: base.scope, policy: .init(), model: model, tools: runtimeTestTools,
                execute: { call in
                    XCTAssertNotEqual(call.id, "uncommitted-tool")
                    return .init(call.id)
                }
            )
            XCTAssertEqual(result.status, failsAgain ? .failed : .completed)
            XCTAssertEqual(result.modelCalls, 3)
            XCTAssertEqual(result.receipts["prior-tool"]?.content, "prior-tool")
            XCTAssertNil(result.receipts["uncommitted-tool"])
            XCTAssertEqual(result.receipts["finish"]?.content, failsAgain ? nil : "finish")
            let recordedDelays = await delays.values
            XCTAssertEqual(recordedDelays, [.seconds(1)])
        }
    }

    func testSettingsPersistAndValidateOverrides() throws {
        let name = "AgentSettingsTests.\(UUID())"
        defer { UserDefaults(suiteName: name)?.removePersistentDomain(forName: name) }
        let store = AgentSettingsStore(suiteName: name)
        var preferences = AgentRuntimePreferences()
        preferences.approvalMaximumCalls = 77; preferences.storyMaximumCalls = 800
        try store.save(preferences)
        let restored = try store.load()
        XCTAssertEqual(restored.effective(.approval).maximumModelCalls, 77)
        XCTAssertEqual(restored.effective(.story).maximumModelCalls, 800)
        preferences.global.maximumModelCalls = 0
        XCTAssertThrowsError(try store.save(preferences))
        XCTAssertEqual(try store.load(), restored, "Invalid changes do not overwrite saved settings")
    }

    func testMalformedStoredPreferencesDoNotSilentlyFallback() throws {
        let name = "AgentSettingsTests.\(UUID())"
        defer { UserDefaults(suiteName: name)?.removePersistentDomain(forName: name) }
        UserDefaults(suiteName: name)?.set(Data("invalid".utf8), forKey: "chatos.agent-runtime.settings.v1")
        XCTAssertThrowsError(try AgentSettingsStore(suiteName: name).load())
    }

    func testRepeatedIdenticalToolWorkPausesInsteadOfUsing600Calls() async throws {
        let model = ScriptModel((1...10).map { .init(role: .assistant, toolCalls: [.init(id: "same-\($0)", name: "work", arguments: #"{"step":1}"#)]) })
        var policy = AgentRunPolicy(); policy.maximumNoProgressRounds = 2
        let result = try await AgentRuntime().run(checkpoint: base, scope: base.scope, policy: policy, model: model,
            tools: runtimeTestTools, execute: { _ in .init("unchanged") })
        XCTAssertEqual(result.status, .paused)
        XCTAssertEqual(result.modelCalls, 3)
    }

    func testResumingPausedRunGetsFreshNoProgressWindowWithoutResettingElapsedTime() async throws {
        var checkpoint = base
        checkpoint.status = .paused
        checkpoint.stopReason = "连续无进展，已暂停。请检查工具错误或调整设置后继续。"
        checkpoint.noProgressRounds = 2
        checkpoint.elapsedSeconds = 37
        var policy = AgentRunPolicy()
        policy.maximumNoProgressRounds = 2
        let model = ScriptModel([
            .init(
                role: .assistant,
                toolCalls: [.init(id: "finish-after-resume", name: "finish", arguments: "{}")]
            ),
        ])

        let result = try await AgentRuntime().run(
            checkpoint: checkpoint,
            scope: checkpoint.scope,
            policy: policy,
            model: model,
            tools: runtimeTestTools,
            execute: { _ in .init("resumed") }
        )

        XCTAssertEqual(result.status, .completed)
        XCTAssertEqual(result.noProgressRounds, 0)
        XCTAssertGreaterThanOrEqual(result.elapsedSeconds, 37)
        XCTAssertLessThan(result.elapsedSeconds, 38)
    }

    func testPauseDoesNotCallModel() async throws {
        let model = ScriptModel([])
        let result = try await AgentRuntime().run(checkpoint: base, scope: base.scope, policy: .init(), model: model,
            tools: runtimeTestTools, execute: { _ in .init("unused") }, shouldPause: { true })
        XCTAssertEqual(result.status, .paused)
        XCTAssertEqual(result.modelCalls, 0)
    }

    func testRunDeadlineCancelsCooperativeModelRequest() async throws {
        var policy = AgentRunPolicy(); policy.runTimeoutSeconds = 10
        var checkpoint = base; checkpoint.elapsedSeconds = 9.95
        let result = try await AgentRuntime().run(checkpoint: checkpoint, scope: base.scope, policy: policy,
            model: SlowModel(), tools: runtimeTestTools, execute: { _ in .init("unused") })
        XCTAssertEqual(result.status, .failed)
        XCTAssertLessThanOrEqual(result.modelCalls, 1)
        XCTAssertLessThan(result.elapsedSeconds, 11)
    }

    func testTimeoutDoesNotWaitForProviderThatIgnoresCancellation() async throws {
        let started = Date()
        do {
            _ = try await withAgentTimeout(seconds: 0.05) {
                await withCheckedContinuation { continuation in
                    DispatchQueue.global().asyncAfter(deadline: .now() + 0.8) {
                        continuation.resume(returning: "late")
                    }
                }
            }
            XCTFail("Expected timeout")
        } catch AgentRuntimeError.timeout {
            // Expected.
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
        XCTAssertLessThan(Date().timeIntervalSince(started), 0.4)
    }

    func testActiveStreamCanOutliveInactivityTimeout() async throws {
        let started = Date()
        // Keep a generous scheduling margin for loaded CI runners while making the total stream
        // duration exceed the inactivity window. The behavior under test is renewal, not a
        // sub-100 ms scheduler deadline.
        let value = try await withAgentInactivityTimeout(seconds: 0.25) { markActivity in
            for _ in 0..<8 {
                try await Task.sleep(for: .milliseconds(50))
                markActivity()
            }
            return "complete"
        }
        XCTAssertEqual(value, "complete")
        XCTAssertGreaterThan(Date().timeIntervalSince(started), 0.35)
    }

    func testSilentStreamHitsInactivityTimeout() async throws {
        let started = Date()
        do {
            _ = try await withAgentInactivityTimeout(seconds: 0.05) { _ in
                try await Task.sleep(for: .seconds(1))
                return "late"
            }
            XCTFail("Expected inactivity timeout")
        } catch AgentRuntimeError.timeout {
            // Expected.
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
        XCTAssertLessThan(Date().timeIntervalSince(started), 0.4)
    }

    func testNineteenThousandCharacterToolResultIsPassedToTheNextModelStepIntact() async throws {
        let content = String(repeating: "方案", count: 9_980) + "终"
        XCTAssertEqual(content.unicodeScalars.count, 19_961)
        let model = ScriptModel([
            .init(
                role: .assistant,
                toolCalls: [.init(id: "solution", name: "work", arguments: #"{"step":1}"#)]
            ),
            .init(
                role: .assistant,
                toolCalls: [.init(id: "finish-solution", name: "finish", arguments: "{}")]
            ),
        ])

        let result = try await run(model) { call in
            call.name == "work" ? .init(content) : .init("done")
        }

        XCTAssertEqual(result.status, .completed)
        XCTAssertEqual(result.receipts["solution"]?.content, content)
        let secondRequest = await model.requests[1]
        let visible = try XCTUnwrap(
            secondRequest.first(where: { $0.toolCallID == "solution" })?.content
        )
        XCTAssertEqual(visible, content)
        XCTAssertFalse(visible.contains("truncated"))
        XCTAssertFalse(visible.contains("tool_result_reference"))
    }

    func testOversizedUnicodeToolResultIsDurableAndReconstructableByScalarOffset() async throws {
        // Swift Character.count is only 80,001 here, while Rust char/count and this protocol
        // intentionally use 160,002 Unicode scalar values. This locks the cross-runtime unit.
        let content = String(repeating: "e\u{301}", count: 80_001)
        let totalCharacters = content.unicodeScalars.count
        XCTAssertEqual(totalCharacters, 160_002)
        XCTAssertEqual(content.count, 80_001)
        var responses: [AgentMessage] = [
            .init(
                role: .assistant,
                toolCalls: [.init(id: "large", name: "work", arguments: #"{"step":1}"#)]
            ),
        ]
        for offset in stride(from: 0, to: totalCharacters, by: 8_000) {
            responses.append(.init(
                role: .assistant,
                toolCalls: [.init(
                    id: "page-\(offset)",
                    name: "tool_result_read",
                    arguments: "{\"source_call_id\":\"large\",\"offset\":\(offset),\"limit\":8000}"
                )]
            ))
        }
        responses.append(.init(
            role: .assistant,
            toolCalls: [.init(id: "finish-large", name: "finish", arguments: "{}")]
        ))
        let model = ScriptModel(responses)

        let result = try await run(model) { call in
            call.name == "work" ? .init(content) : .init("done")
        }

        XCTAssertEqual(result.status, .completed)
        XCTAssertEqual(result.receipts["large"]?.content, content)
        let firstFollowUp = await model.requests[1]
        let referenceText = try XCTUnwrap(
            firstFollowUp.first(where: { $0.toolCallID == "large" })?.content
        )
        let reference = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(referenceText.utf8)) as? [String: Any]
        )
        XCTAssertEqual(reference["type"] as? String, "tool_result_reference")
        XCTAssertEqual(reference["total_chars"] as? Int, totalCharacters)
        XCTAssertEqual(reference["read_tool"] as? String, "tool_result_read")
        XCTAssertFalse(referenceText.contains("truncated"))

        var rebuilt = ""
        var expectedOffset = 0
        var expectedSHA: String?
        while expectedOffset < totalCharacters {
            let receipt = try XCTUnwrap(result.receipts["page-\(expectedOffset)"])
            let page = try XCTUnwrap(
                JSONSerialization.jsonObject(with: Data(receipt.content.utf8)) as? [String: Any]
            )
            XCTAssertEqual(page["offset"] as? Int, expectedOffset)
            XCTAssertEqual(page["total_chars"] as? Int, totalCharacters)
            let pageContent = try XCTUnwrap(page["content"] as? String)
            rebuilt += pageContent
            expectedOffset += pageContent.unicodeScalars.count
            let pageSHA = try XCTUnwrap(page["sha256"] as? String)
            expectedSHA = expectedSHA ?? pageSHA
            XCTAssertEqual(pageSHA, expectedSHA)
        }
        XCTAssertEqual(rebuilt, content)
        XCTAssertEqual(expectedSHA, reference["sha256"] as? String)
    }

    func testCumulativeToolBatchUsesReferenceBeforeEightHundredThousandCharacters() async throws {
        let content = String(repeating: "x", count: 140_000)
        let calls = (0..<6).map {
            AgentToolCall(id: "batch-\($0)", name: "work", arguments: "{\"step\":\($0)}")
        }
        let model = ScriptModel([
            .init(role: .assistant, toolCalls: calls),
            .init(
                role: .assistant,
                toolCalls: [.init(id: "finish-batch", name: "finish", arguments: "{}")]
            ),
        ])

        let result = try await run(model) { call in
            call.name == "work" ? .init(content) : .init("done")
        }

        let secondRequest = await model.requests[1]
        let visible = secondRequest.filter { $0.role == .tool && $0.toolCallID?.hasPrefix("batch-") == true }
        XCTAssertEqual(visible.count, 6)
        XCTAssertTrue(visible.prefix(5).allSatisfy { $0.content == content })
        XCTAssertTrue(visible[5].content.contains("tool_result_reference"))
        XCTAssertFalse(visible[5].content.contains("truncated"))
        for index in 0..<6 {
            XCTAssertEqual(result.receipts["batch-\(index)"]?.content, content)
        }
    }

    private var base: AgentRunCheckpoint { .init(scope: "test", messages: [.init(role: .user, content: "test")]) }
    private func run(_ model: ScriptModel, execute: @escaping AgentRuntime.Executor) async throws -> AgentRunCheckpoint {
        try await AgentRuntime().run(checkpoint: base, scope: base.scope, policy: .init(), model: model, tools: runtimeTestTools, execute: execute)
    }
}

private actor ScriptModel: AgentModelClient {
    var responses: [AgentMessage]
    var requests: [[AgentMessage]] = []
    init(_ responses: [AgentMessage]) { self.responses = responses }
    func complete(messages: [AgentMessage], tools: [AgentToolDefinition], timeout: TimeInterval) throws -> AgentMessage {
        requests.append(messages)
        guard !responses.isEmpty else { throw AgentRuntimeError.invalidResponse }
        return responses.removeFirst()
    }
}
private struct FailingModel: AgentModelClient {
    var status = 503
    func complete(messages: [AgentMessage], tools: [AgentToolDefinition], timeout: TimeInterval) throws -> AgentMessage { throw AgentRuntimeError.provider(status) }
}
private struct SlowModel: AgentModelClient {
    func complete(messages: [AgentMessage], tools: [AgentToolDefinition], timeout: TimeInterval) async throws -> AgentMessage {
        try await Task.sleep(for: .seconds(2))
        return .init(role: .assistant, content: "late")
    }
}
private actor TimeoutThenSuccessModel: AgentModelClient {
    var callCount = 0
    func complete(
        messages: [AgentMessage],
        tools: [AgentToolDefinition],
        timeout: TimeInterval
    ) async throws -> AgentMessage {
        callCount += 1
        if callCount == 1 { throw AgentRuntimeError.timeout }
        return .init(
            role: .assistant,
            toolCalls: [.init(id: "finish-after-timeout", name: "finish", arguments: "{}")]
        )
    }
}

private actor InterruptedResponseModel: AgentModelClient {
    let failsAgain: Bool
    private var requestCount = 0

    private let failure: AgentRuntimeError

    init(failsAgain: Bool, failure: AgentRuntimeError = .responsesStreamError("unknown")) {
        self.failsAgain = failsAgain
        self.failure = failure
    }

    func complete(messages: [AgentMessage], tools: [AgentToolDefinition], timeout: TimeInterval) async throws -> AgentMessage {
        try await stream(messages: messages, tools: tools, timeout: timeout, onEvent: { _ in })
    }

    func stream(
        messages: [AgentMessage], tools: [AgentToolDefinition], timeout: TimeInterval,
        onEvent: @escaping @Sendable (AgentModelStreamEvent) async -> Void
    ) async throws -> AgentMessage {
        requestCount += 1
        await onEvent(.responseCreated)
        if requestCount == 1 {
            return .init(role: .assistant, toolCalls: [
                .init(id: "prior-tool", name: "work", arguments: #"{"step":1}"#),
            ])
        }
        if requestCount == 2 || failsAgain {
            await onEvent(.toolCallDelta(index: 0, id: "uncommitted-tool", name: "work", argumentsDelta: #"{"step":2}"#))
            throw failure
        }
        return .init(role: .assistant, toolCalls: [.init(id: "finish", name: "finish", arguments: "{}")])
    }
}

private actor DelayRecorder {
    var values: [Duration] = []
    func append(_ value: Duration) { values.append(value) }
}
private actor EventRecorder {
    var values: [AgentRunEvent] = []
    func append(_ value: AgentRunEvent) { values.append(value) }
}
