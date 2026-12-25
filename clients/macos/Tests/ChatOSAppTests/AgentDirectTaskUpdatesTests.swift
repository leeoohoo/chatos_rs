import AppKit
import ChatOSCore
import SwiftUI
import XCTest
@testable import ChatOSApp
@testable import ChatOSConnector

@MainActor
final class AgentDirectTaskUpdatesTests: XCTestCase {
    private let title = "移动端页面适配"
    private let stamp = "[2026-12-21T06:21:16Z]"
    private func row(
        _ number: Int64, _ status: String?, _ body: String, graph: String = "a",
        senderKind: ProjectAgentMessageSenderKind = .agent, run: String = "run", source: String = "source"
    ) -> AgentDirectTimelineItem {
        let key = status.map { "agent-direct-graph-" + String(repeating: graph, count: 64) + "-" + $0 }
        return .message(.init(
            id: "\(number)", ownerUserID: "owner", roomID: "room",
            draft: .init(senderKind: senderKind, senderID: "agent", content: body,
                         replyToMessageID: source, sourceRunID: run, causationID: key,
                         selectedProjects: [.init(id: "p", name: "示例项目")]),
            rootMessageID: "source", createdAtUnixMs: number
        ))
    }

    private func activity(_ graph: String, _ run: String?, task: String? = "running") -> LocalAgentDirectTaskActivity {
        .init(id: "agent-direct-graph-" + String(repeating: graph, count: 64), roomID: "room",
              sourceMessageID: "source", projectName: "示例项目", title: title, taskStatus: task,
              runStatus: run, activity: nil)
    }

    func testOnlyCurrentlyExecutingRunsAnimate() {
        for run in ["model_ready", "model_running", "waiting_tool_result", "continuation_ready"] {
            XCTAssertTrue(activity("a", run).isExecuting, run)
        }
        let idle: [String?] = [nil, "queued", "waiting_user", "needs_review", "paused", "retry_scheduled",
                               "failed", "succeeded", "cancelled", "unknown"]
        for run in idle {
            XCTAssertFalse(activity("a", run).isExecuting, run ?? "unavailable")
        }
        let inactiveTasks: [String?] = [nil, "pending", "ready", "blocked", "failed", "succeeded", "cancelled"]
        for status in inactiveTasks {
            XCTAssertFalse(activity("a", "model_running", task: status).isExecuting, status ?? "submitting")
        }
    }

    func testOnlyChatMessagesRemainInOrderAcrossParallelTasksAndRetries() throws {
        let raw = "**\(title) · 进度**\n\n\(stamp) example"
        let ordinary = row(2, nil, raw)
        let person = row(4, "progress-2", raw, senderKind: .human)
        let answer = row(9, nil, "改好了，手机上也能正常显示。")
        let items = AgentDirectTimelineItem.timeline([
            answer, row(1, "running-v1", "**\(title) · 开始执行**"), ordinary,
            row(3, "progress-3", raw), person, row(5, "progress-4", raw, graph: "b"),
            row(6, "blocked-v3", "**\(title) · 等待回复**\n\n请补充"),
            row(7, "running-v4", "**\(title) · 准备重试**"),
            row(8, "succeeded-v5", "**\(title) · 已完成**\n\n处理结束")
        ])
        XCTAssertEqual(items, [ordinary, person, answer])
        XCTAssertTrue(items[0].containsMessage("2"))
        XCTAssertFalse(items.contains { $0.containsMessage("8") })
    }

    func testStatusStripCombinesTasksAndStopsAnimatingWhenPausedOrOffline() {
        let tasks = [activity("a", "queued"), activity("b", "model_running")]
        for action: AgentComposerAction in [.pause, .pausing, .resume, .retry] {
            let strip = AgentDirectActivityStrip(tasks: tasks, action: action, available: true)
            XCTAssertEqual(strip.running, action == .pause)
            XCTAssertEqual(NSHostingView(rootView: strip.frame(width: 380)).fittingSize.height, 34, accuracy: 1)
        }
        XCTAssertFalse(AgentDirectActivityStrip(tasks: tasks, action: .pause, available: false).running)
        XCTAssertFalse(AgentDirectActivityStrip(tasks: [tasks[0]], action: .pause, available: true).running)
    }

    func testHistoricalReportKeepsFullTextAndEarlierAttempts() throws {
        let final = "完整报告\n\n\(stamp) 原始记录\n" + String(repeating: "完整", count: 800)
        let receipts = [row(1, "progress-1", "**\(title) · 进度**\n\n\(stamp) 对比了不同宽度"),
                        row(2, "succeeded-v3", "**\(title) · 已完成**\n\n" + final)]
        let notices = receipts.compactMap { item -> DirectTaskNotice? in
            guard case let .message(value) = item else { return nil }
            return DirectTaskNotice(value)
        }
        let report = AgentTaskUpdates(latest: try XCTUnwrap(notices.last), earlier: Array(notices.dropLast()))
        XCTAssertEqual(report.history.map(\.text), ["对比了不同宽度"])
        XCTAssertEqual(report.latest.text, final)
        XCTAssertTrue(AgentDirectTimelineItem.timeline(receipts).isEmpty)
    }
}
