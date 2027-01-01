@testable import ChatOSConnector
import ChatOSCore
import Foundation
import XCTest

final class LocalAgentTurnProcessMapperTests: XCTestCase {
    func testLegacyGatewayPageIsSummarizedBeforePreviewingEvents() throws {
        let error = #"status 520 <unknown status code> [provider_request_id=abc]: {"error":{"message":"\u003chtml\u003eprivate-page"}}"#
        let retry = try JSONSerialization.data(withJSONObject: [
            "retry_kind": "上游服务暂不可用", "next_model_attempt": 2, "error": error,
        ])
        let log = "build reported status 520 [provider_request_id=abc]: missing fixture"
        let stages = [("run_failed", ["error": error]), ("retry_scheduled", ["reason": String(decoding: retry, as: UTF8.self)]),
                      ("run_failed", ["error": log])]
        let data = try JSONSerialization.data(withJSONObject: stages.enumerated().map { index, stage in
            [
                "cursor": index + 1, "event_id": "event-\(index)", "run_id": "run-1",
                "event_type": stage.0, "created_at_unix_ms": index, "payload": stage.1,
            ] as [String: Any]
        })
        let events = try JSONDecoder().decode([LocalAgentEventRecord].self, from: data)
        let details = LocalAgentTurnProcessMapper.map(events).compactMap(\.detail)
        XCTAssertTrue(details.first?.contains("HTTP 520") == true)
        XCTAssertFalse(details.contains { $0.contains("private-page") })
        XCTAssertTrue(details.contains("上游服务暂不可用，等待第 2 次模型请求"))
        XCTAssertEqual(details.last, log)
    }

    func testLeaseRecoveryAndModelOutputShowDistinctStages() throws {
        let stages = [
            ("run_claimed", ""),
            ("model_transport_phase", "request_started"),
            ("model_transport_phase", "first_model_output"),
            ("claim_expired_requeued", ""),
            ("run_claimed", ""),
        ]
        let rawEvents: [[String: Any]] = stages.enumerated().map { index, stage in
            [
                "cursor": index + 1, "event_id": "event-\(index)", "run_id": "run-1",
                "event_type": stage.0, "created_at_unix_ms": index,
                "payload": ["phase": stage.1],
            ]
        }
        let data = try JSONSerialization.data(withJSONObject: rawEvents)
        let events = try JSONDecoder().decode([LocalAgentEventRecord].self, from: data)
        let nodes = LocalAgentTurnProcessMapper.map(events)

        XCTAssertEqual(nodes.map(\.title), [
            "开始准备模型请求", "已请求模型，等待响应", "模型开始返回内容",
            "执行租约已过期，重新排队", "开始准备模型请求",
        ])
        XCTAssertEqual(nodes.filter { $0.kind == .reasoning }.count, 1)
    }

    func testDurableMilestonesReplaceOnlyMatchingTransportEvents() throws {
        let stages: [(String, [String: Any])] = [
            ("model_transport_phase", ["run_version": 2, "phase": "request_started"]),
            ("model_request_dispatched", ["run_version": 4]),
            ("model_transport_phase", ["run_version": 4, "phase": "request_started"]),
            ("model_response_saved", ["run_version": 4]),
            ("claim_expired_requeued", ["resume_saved_response": true]),
            ("run_claimed", ["run_version": 6, "resume_saved_response": true]),
        ]
        let data = try JSONSerialization.data(withJSONObject: stages.enumerated().map { index, stage in
            [
                "cursor": index + 1, "event_id": "event-\(index)", "run_id": "run-1",
                "event_type": stage.0, "created_at_unix_ms": index, "payload": stage.1,
            ] as [String: Any]
        })
        let events = try JSONDecoder().decode([LocalAgentEventRecord].self, from: data)
        XCTAssertEqual(LocalAgentTurnProcessMapper.map(events).map(\.title), [
            "已请求模型，等待响应", "已请求模型，等待响应", "模型响应已保存，正在处理",
            "已排队恢复模型响应", "正在恢复已保存的模型响应",
        ])
        XCTAssertEqual(
            NativeLocalAgentPetActivityService.modelPhase(events: Array(events.reversed()), version: 6)?.detail,
            "模型响应已保存，正在处理"
        )
    }

    func testNewUserTurnCompletesPendingTaskGraphRecoveryNode() throws {
        let data = try JSONSerialization.data(withJSONObject: [[
            "cursor": 1, "event_id": "event-1", "run_id": "run-1",
            "event_type": "task_graph_recovery_superseded", "created_at_unix_ms": 1,
            "payload": ["newer_turn_id": "turn-2"],
        ]])
        let events = try JSONDecoder().decode([LocalAgentEventRecord].self, from: data)
        let nodes = LocalAgentTurnProcessMapper.map(events)

        XCTAssertEqual(nodes.first?.status, .completed)
        XCTAssertEqual(nodes.first?.title, "已按你的新消息停止旧的自动协调")
    }

    func testReviewNodeShowsUnderlyingFailureAndKeepsSensitiveDetailsHidden() throws {
        for (error, expected) in [
            ("Memory runtime context assertion issuer returned 401 Unauthorized",
             "Memory runtime context assertion issuer returned 401 Unauthorized"),
            ("request failed: Authorization: Bearer private-value", "详细信息已隐藏"),
            ("  ", "Local Agent profile step failed"),
        ] {
            let data = try JSONSerialization.data(withJSONObject: [[
                "cursor": 1, "event_id": "event-1", "run_id": "run-1",
                "event_type": "run_needs_review", "created_at_unix_ms": 1,
                "payload": ["reason": "Local Agent profile step failed", "detail": ["error": error]],
            ]])
            let events = try JSONDecoder().decode([LocalAgentEventRecord].self, from: data)
            let nodes = LocalAgentTurnProcessMapper.map(events)
            XCTAssertEqual(nodes.count, 1)
            XCTAssertEqual(nodes.first?.status, .failed)
            XCTAssertEqual(nodes.first?.detail, expected)
        }
    }

    func testFailedToolCallShowsSafeUnderlyingError() throws {
        for (error, expected) in [
            ("upstream stream ended without a terminal event", "upstream stream ended without a terminal event"),
            ("Authorization: Bearer private-value", "详细信息已隐藏"),
        ] {
            let data = try JSONSerialization.data(withJSONObject: [
                [
                    "cursor": 1, "event_id": "event-1", "run_id": "run-1",
                    "event_type": "tool_batch_requested", "created_at_unix_ms": 1,
                    "payload": ["tool_calls": [[
                        "call_id": "call-1", "tool_name": "stage_edit_batch",
                    ]]],
                ],
                [
                    "cursor": 2, "event_id": "event-2", "run_id": "run-1",
                    "event_type": "tool_invocation_completed", "created_at_unix_ms": 2,
                    "payload": ["call_id": "call-1", "status": "failed", "error": error],
                ],
            ])
            let events = try JSONDecoder().decode([LocalAgentEventRecord].self, from: data)
            let nodes = LocalAgentTurnProcessMapper.map(events)

            XCTAssertEqual(nodes.count, 1)
            XCTAssertEqual(nodes.first?.status, .failed)
            XCTAssertEqual(nodes.first?.detail, expected)
        }
    }
}
