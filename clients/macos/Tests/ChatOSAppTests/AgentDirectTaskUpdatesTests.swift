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

    func testAdjacentUpdatesShowLatestAndPreserveAllOlderDetails() throws {
        let header = "**\(title) · 进度**\n\n"
        let items = AgentDirectTimelineItem.timeline([
            row(3, "progress-3", header + stamp + " 找到了窄屏溢出的原因\n有两处按钮超出屏幕。"),
            row(1, "running-v1", "**\(title) · 开始执行**"),
            row(2, "progress-2", header + stamp + "\n检查了布局\n\n" + stamp + " 对比了不同宽度\n第二条"),
        ])
        XCTAssertEqual(items.count, 1)
        guard case let .task(group) = items.first else { return XCTFail() }
        XCTAssertEqual(group.headline, "找到了窄屏溢出的原因")
        XCTAssertEqual(group.history.dropFirst().map(\.text), ["检查了布局\n\n对比了不同宽度\n第二条", "找到了窄屏溢出的原因\n有两处按钮超出屏幕。"])
        XCTAssertEqual(items.first?.id, AgentDirectTimelineItem.timeline([row(3, "progress-3", header + "新进度")]).first?.id)
        XCTAssertTrue(items.first?.containsMessage("2") == true)
        let host = NSHostingView(rootView: AgentDirectTaskUpdatesView(updates: group, sender: nil).frame(width: 520))
        XCTAssertLessThan(host.fittingSize.height, 110)
        XCTAssertGreaterThan(host.fittingSize.height, 35)
    }

    func testStandaloneTaskShowsSenderWithoutAddingAChatReply() throws {
        let sender = LocalAgentProfile(
            id: "agent", ownerUserID: "owner",
            draft: .init(name: String(repeating: "设计助手", count: 8), rolePrompt: "设计", modelConfigID: "model"),
            createdAtUnixMs: 1, updatedAtUnixMs: 1
        )
        let start = row(1, "running-v1", "**\(title) · 开始执行**")
        let blocked = row(2, "blocked-v2", "**\(title) · 需要处理阻塞**\n\n等待补充信息")
        for messages in [[start], [start, blocked]] {
            let items = AgentDirectTimelineItem.timeline(messages)
            XCTAssertEqual(items.count, 1)
            guard case let .task(group) = items.first else { return XCTFail() }
            XCTAssertEqual(group.latest.senderID, sender.id)
            XCTAssertEqual(group.earlier.count, messages.count - 1)
            for width: CGFloat in [380, 760] {
                let view = AgentDirectTaskUpdatesView(updates: group, sender: sender, inspect: {})
                let size = NSHostingView(rootView: view.frame(width: width)).fittingSize
                XCTAssertGreaterThanOrEqual(size.height, AgentAvatarMetrics.message)
                XCTAssertLessThan(size.height, group.latest.kind.isFinal ? 180 : 110)
            }
        }
    }

    func testStartFollowsTheMatchingDispatchReplyAndJoinsLaterProgress() throws {
        let start = row(1, "running-v3", "**\(title) · 开始执行**")
        let reply = row(2, nil, "已提交后台任务。")
        let progress = row(3, "progress-1", "**\(title) · 进度**\n\n正在核对")
        let initial = AgentDirectTimelineItem.timeline([reply, start])
        let cardID = try XCTUnwrap(AgentDirectTimelineItem.timeline([start]).first?.id)
        XCTAssertEqual(initial.map(\.id), ["message:2", cardID])
        let rows = AgentDirectTimelineItem.timeline([progress, reply, start])
        XCTAssertEqual(rows.map(\.id), ["message:2", cardID])
        XCTAssertEqual(rows.first, reply)
        guard case let .task(group) = rows.last else { return XCTFail() }
        XCTAssertEqual(group.earlier.map(\.id), ["1"])
        XCTAssertTrue(rows[1].containsMessage("1"))
        XCTAssertEqual(group.history.map(\.id), ["1", "3"])
        for other in [
            row(2, nil, "另一个请求", source: "another"),
            row(2, nil, "另一次运行", run: "another"),
            row(2, nil, "用户的补充", senderKind: .human)
        ] {
            let separated = AgentDirectTimelineItem.timeline([start, other, progress])
            XCTAssertEqual(separated.map(\.id), [cardID, "message:2"])
        }
    }

    func testLiveControlsMoveToNewestMatchingTaskOnly() throws {
        let body = "**\(title) · 进度**\n\n正在检查手机布局"
        let rows = AgentDirectTimelineItem.timeline([
            row(1, "progress-1", body), row(2, nil, "这里还有个问题"), row(3, "progress-3", body)
        ])
        let task = LocalAgentDirectTaskActivity(
            id: "agent-direct-graph-" + String(repeating: "a", count: 64), roomID: "room",
            sourceMessageID: "source", projectName: "示例项目", title: title, taskStatus: "running",
            runStatus: "waiting_tool_result", activity: nil
        )
        XCTAssertEqual(AgentDirectTaskPlacement(items: [], tasks: [task]).unattached, [task])
        let placement = AgentDirectTaskPlacement(items: rows, tasks: [task])
        XCTAssertTrue(placement.unattached.isEmpty)
        XCTAssertEqual(placement.byMessage, ["3": task])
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

    func testConcurrentTasksAnimateIndependentlyAndOnlyOnTheirLatestCard() {
        let progress = "**\(title) · 进度**\n\n正在检查布局"
        let items = AgentDirectTimelineItem.timeline([
            row(1, "progress-1", progress), row(2, "running-v3", "**\(title) · 开始执行**", graph: "b"),
            row(3, "progress-3", progress)
        ])
        func spinning(_ tasks: [LocalAgentDirectTaskActivity]) -> [String] {
            let placement = AgentDirectTaskPlacement(items: items, tasks: tasks)
            return items.compactMap {
                guard case let .task(group) = $0 else { return nil }
                let view = AgentDirectTaskUpdatesView(
                    updates: group, sender: nil, liveTask: placement.byMessage[group.latest.id]
                )
                return view.isExecuting ? group.latest.id : nil
            }
        }
        let command = activity("a", "waiting_tool_result")
        let model = activity("b", "model_running")
        XCTAssertEqual(items.count, 2)
        XCTAssertEqual(spinning([command, model]), ["3", "2"])
        XCTAssertEqual(spinning([command, activity("b", "waiting_user")]), ["3"])
        XCTAssertEqual(spinning([activity("a", "succeeded", task: "succeeded"), model]), ["2"])
        XCTAssertEqual(spinning([]), [])
    }

    func testRetryKeepsEarlierReportsAndDoesNotRewriteOrdinaryMessages() throws {
        let raw = "**\(title) · 进度**\n\n\(stamp) example"
        let final = "完整报告\n\n\(stamp) 原始记录\n" + String(repeating: "完整", count: 800)
        let items = AgentDirectTimelineItem.timeline([
            row(1, nil, raw), row(2, "progress-2", raw, senderKind: .human),
            row(3, "progress-3", raw), row(4, "progress-4", raw, graph: "b"),
            row(5, "progress-5", raw), row(6, "succeeded-v3", "**\(title) · 已完成**\n\n" + final),
            row(7, "running-v4", "**\(title) · 开始执行**"),
            row(8, "progress-8", "An unrecognized format"),
        ])
        XCTAssertEqual(items.count, 5)
        guard case let .message(chat) = items[0], case .message = items[1],
              case let .task(result) = items[2], case .task = items[3], case .message = items[4]
        else { return XCTFail() }
        XCTAssertEqual(chat.content, raw)
        XCTAssertEqual(result.latest.kind, .running)
        XCTAssertEqual(result.history.map(\.id), ["3", "5", "6"])
        XCTAssertEqual(result.history.last?.text, final)
        XCTAssertEqual(Set(items.map(\.id)).count, items.count)
    }

    func testResultUpdatesOriginalCardAcrossUserAndAgentReplies() throws {
        let progress = row(1, "progress-1", "**核查 · 进度**\n\n正在核查")
        let user = row(2, nil, "进展呢", senderKind: .human)
        let agent = row(3, nil, "还在核查", run: "another")
        let initial = AgentDirectTimelineItem.timeline([progress, user, agent])
        let final = row(4, "succeeded-v3", "**核查 · 已完成**\n\n结果可用")
        let items = AgentDirectTimelineItem.timeline([final, agent, user, progress])
        XCTAssertEqual(items.map(\.id), initial.map(\.id))
        XCTAssertEqual(Array(items.dropFirst()), [user, agent])
        guard case let .task(card) = items.first else { return XCTFail() }
        XCTAssertEqual(card.latest.text, "结果可用")
        XCTAssertEqual(card.history.map(\.id), ["1"])
        XCTAssertTrue(items[0].containsMessage("4"))
        XCTAssertEqual(items[0].id, AgentDirectTimelineItem.timeline([final]).first?.id)
        let stale = activity("a", "model_running")
        XCTAssertFalse(AgentDirectTaskUpdatesView(updates: card, sender: nil, liveTask: stale).isExecuting)
        XCTAssertTrue(AgentDirectTaskPlacement(items: items, tasks: [stale]).unattached.isEmpty)
        let ended = activity("a", "succeeded", task: "succeeded")
        XCTAssertTrue(AgentDirectTaskPlacement(items: initial, tasks: [ended]).unattached.isEmpty)
    }

    func testMismatchedDispatchesDoNotMerge() {
        let body = "**核查 · 进度**\n\n检查中"
        let items = AgentDirectTimelineItem.timeline([
            row(1, "progress-1", body), row(2, "progress-2", body, source: "other"),
            row(3, "progress-3", body, run: "other")
        ])
        XCTAssertEqual(Set(items.map(\.id)).count, 3)
    }
}
