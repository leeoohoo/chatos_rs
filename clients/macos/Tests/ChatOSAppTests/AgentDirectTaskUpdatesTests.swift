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

    private func activity(
        _ graph: String, _ run: String?, task: String? = "running", live: PetActivity? = nil, name: String? = nil
    ) -> LocalAgentDirectTaskActivity {
        .init(id: "agent-direct-graph-" + String(repeating: graph, count: 64), roomID: "room",
              sourceMessageID: "source", projectName: "示例项目", title: name ?? title, taskStatus: task,
              runStatus: run, activity: live)
    }

    func testTurnCompletionDoesNotClaimAcceptanceOrChangeUserText() {
        let old = "业务完成条件已确认"
        XCTAssertEqual(AgentRunPresentation.detail(.init(kind: "completed", detail: old, modelCalls: 2),
                                                   language: .simplifiedChinese), "本轮运行已结束")
        XCTAssertEqual(AgentRunPresentation.detail(.init(kind: "tool_completed", detail: old, modelCalls: 2),
                                                   language: .simplifiedChinese), old)
        XCTAssertEqual(AgentRunPresentation.state(nil, language: .simplifiedChinese), "本轮未报告委托进度")
        let report = AgentRequestReport(state: .blocked, evidence: "Preflight only", constraintOrigin: .agentChoice,
                                        constraint: nil, alternative: nil, nextStep: nil)
        XCTAssertEqual(AgentRunPresentation.state(report, language: .english), "Blocked")
        XCTAssertEqual(AgentRunPresentation.origin(.agentChoice, language: .simplifiedChinese), "Agent 自选方案")
    }

    func testExecutionOverviewPrioritizesRunningTasksAcrossPages() throws {
        let active = activity("a", "model_running", name: "发布验证")
        let ready = activity("b", nil, task: "ready")
        let overview = try XCTUnwrap(AgentExecutionOverview(
            tasks: [ready, active], available: true, runningTodos: 0, language: .simplifiedChinese
        ))
        XCTAssertTrue(overview.running)
        XCTAssertEqual(overview.status, "执行中 1 项 · 等待执行 1 项")
        XCTAssertEqual(overview.detail, "发布验证")
        let page = (0..<10).map { activity(String($0), "queued") }
        let all = try XCTUnwrap(AgentExecutionOverview(
            tasks: page + [active], available: true, runningTodos: 1, language: .english
        ))
        XCTAssertEqual(all.status, "2 running · 10 queued")
        XCTAssertEqual(all.detail, "发布验证")
        let todo = try XCTUnwrap(AgentExecutionOverview(
            tasks: [ready], available: true, runningTodos: 1, language: .simplifiedChinese
        ))
        XCTAssertTrue(todo.running)
        XCTAssertEqual(todo.detail, "正在执行 Todo")
    }

    func testExecutionOverviewDistinguishesWaitingAndIgnoresStaleRuns() throws {
        for (task, label) in [
            (activity("a", nil, task: "ready"), "等待执行 1 项"),
            (activity("a", "paused", task: "ready"), "已暂停"),
            (activity("a", "waiting_user"), "等待你的回复"),
            (activity("a", "retry_scheduled"), "等待本地重试"),
            (activity("a", "needs_review"), "需要检查执行结果"),
            (activity("a", nil, task: nil), "正在提交任务"),
            (activity("a", nil), "状态暂不可用")
        ] {
            let overview = try XCTUnwrap(AgentExecutionOverview(
                tasks: [task], available: true, runningTodos: 0, language: .simplifiedChinese
            ))
            XCTAssertFalse(overview.running, label)
            XCTAssertEqual(overview.status, label)
        }
        let stale = try XCTUnwrap(AgentExecutionOverview(
            tasks: [activity("a", "model_running")], available: false, runningTodos: 0, language: .simplifiedChinese
        ))
        XCTAssertFalse(stale.running)
        XCTAssertNil(stale.detail)
        XCTAssertEqual(stale.status, "状态暂不可用")
        let ended = ["blocked", "succeeded", "failed", "cancelled"].map { activity($0, "model_running", task: $0) }
        XCTAssertNil(AgentExecutionOverview(tasks: ended, available: true, runningTodos: 0, language: .simplifiedChinese))
    }

    func testOnlyCurrentlyExecutingRunsAnimate() {
        for run in ["model_ready", "model_running", "waiting_tool_result", "continuation_ready", "pausing"] {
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

    func testProcessSheetSurvivesArchivalAndCanBeDismissedAfterLoadFailure() async throws {
        let page = TaskDetailFixture()
        let route = PetActivity(id: "local-task:t", source: .taskExecution, kind: .working,
                                title: title, route: .init(taskID: "t", runID: "r"))
        page.rows = [activity("a", "model_running", live: route)]
        let window = NSWindow(contentViewController: NSHostingController(rootView: TaskDetailHarness(page: page)))
        window.isReleasedWhenClosed = false
        window.alphaValue = 0
        window.ignoresMouseEvents = true
        window.animationBehavior = .none
        window.setFrameOrigin(NSPoint(x: -8_000, y: -8_000))
        // SwiftUI attaches a real sheet only while its parent is ordered in.
        window.orderFront(nil)
        defer {
            if let sheet = window.attachedSheet { window.endSheet(sheet) }
            window.close()
        }
        func settle() async throws {
            for _ in 0..<12 {
                window.contentView?.layoutSubtreeIfNeeded()
                try await Task.sleep(for: .milliseconds(30))
            }
        }
        try await settle()
        page.selection = .process(try XCTUnwrap(page.rows.first?.activity))
        try await settle()
        let sheet = try XCTUnwrap(window.attachedSheet)
        XCTAssertEqual(sheet.frame.size, NSSize(width: 680, height: 520))
        XCTAssertEqual(page.loaded.first, route)

        // Archive rows reuse the graph ID but have no live activity. A later
        // page refresh can remove the original row entirely.
        page.rows = [activity("a", nil, task: "succeeded")]
        try await settle()
        XCTAssertTrue(window.attachedSheet === sheet)
        XCTAssertEqual(sheet.frame.size, NSSize(width: 680, height: 520))
        page.rows = []
        try await settle()
        XCTAssertTrue(window.attachedSheet === sheet)
        XCTAssertEqual(sheet.frame.size, NSSize(width: 680, height: 520))
        let escape = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
            windowNumber: sheet.windowNumber, context: nil, characters: "\u{1b}",
            charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 53
        ))
        XCTAssertTrue(sheet.performKeyEquivalent(with: escape))
        try await settle()
        XCTAssertNil(window.attachedSheet)
        XCTAssertNil(page.selection)

        page.selection = .process(route)
        try await settle()
        XCTAssertNotNil(window.attachedSheet)
        page.agentID = "other"
        try await settle()
        XCTAssertNil(window.attachedSheet)
        XCTAssertNil(page.selection)
    }

    func testPauseTitleMatchesTheChatStripUntilClaimsFinish() {
        let pausing = activity("a", "pausing")
        XCTAssertEqual(pausing.pauseTitle(.simplifiedChinese), AgentComposerAction.pausing.title(.simplifiedChinese))
        XCTAssertEqual(pausing.pauseTitle(.simplifiedChinese), "正在暂停，等待当前操作结束")
        XCTAssertEqual(activity("a", "paused").pauseTitle(.simplifiedChinese), "已暂停")
        XCTAssertNil(activity("a", "model_running").pauseTitle(.simplifiedChinese))
        XCTAssertNil(activity("a", "paused", task: "succeeded").pauseTitle(.simplifiedChinese))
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

    func testRunEndPreservesOutcomeWithoutClaimingTheWholeRequestSucceeded() throws {
        let detail = "预检完成，生产未发布。"
        for caption in ["执行已结束", "已完成"] {
            let receipt = row(8, "succeeded-v5", "**\(title) · \(caption)**\n\n\(detail)")
            guard case let .message(message) = receipt else { return XCTFail("Missing receipt") }
            let notice = try XCTUnwrap(DirectTaskNotice(message))
            XCTAssertEqual(notice.kind, .succeeded)
            XCTAssertEqual(notice.text, detail)
            XCTAssertTrue(AgentDirectTimelineItem.timeline([receipt]).isEmpty)
        }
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

    func testRunningChatUsesOneButtonAndReturnNeverPauses() {
        let state = AgentChatComposerState()
        var pauses = 0
        var sends = 0
        let composer = AgentChatComposerView(
            state: state, isSending: false, onPause: { pauses += 1 }, placeholder: "",
            mentionCandidates: [], onMentionSelected: { _ in }, onSend: { sends += 1 },
            leadingControl: { EmptyView() }
        )
        XCTAssertTrue(composer.showsPause)
        state.draftMessage = " \n"
        composer.submit()
        XCTAssertEqual(pauses, 0)
        XCTAssertEqual(sends, 0)
        composer.pauseFromButton()
        XCTAssertEqual(pauses, 1)

        state.draftMessage = "补充一句"
        XCTAssertFalse(composer.showsPause)
        composer.pauseFromButton()
        XCTAssertEqual(pauses, 1, "A stale pause click must not interrupt a newly typed message")
        composer.submit()
        XCTAssertEqual(sends, 1)
        state.draftMessage = ""
        state.attachments = [.init(name: "note.txt", mimeType: "text/plain", kind: .file,
                                   origin: .file, data: Data([65]))]
        XCTAssertFalse(composer.showsPause)
        composer.submit()
        XCTAssertEqual(sends, 2)
        state.attachments.removeAll()
        XCTAssertTrue(composer.showsPause)
        var paused = composer
        paused.isRevising = true
        XCTAssertFalse(paused.showsPause)
        var idle = composer
        idle.onPause = nil
        XCTAssertFalse(idle.showsPause)
    }

    func testSubmitNeverResumesOriginalWorkAndRevisionsRequireValidText() {
        let state = AgentChatComposerState()
        var sent = 0
        var revised = 0
        func composer(revising: Bool, disabled: Bool = false) -> AgentChatComposerView<EmptyView> {
            AgentChatComposerView(
                state: state, isSending: false, sendDisabled: disabled, isRevising: revising,
                placeholder: "", mentionCandidates: [], onMentionSelected: { _ in },
                onSend: { if revising { revised += 1 } else { sent += 1 } },
                leadingControl: { EmptyView() }
            )
        }
        let message = composer(revising: false)
        let change = composer(revising: true)
        message.submit()
        state.draftMessage = " \n"
        change.submit()
        XCTAssertEqual(sent, 0)
        XCTAssertEqual(revised, 0)
        state.draftMessage = "只预览，先别写文件"
        composer(revising: true, disabled: true).submit()
        composer(revising: false, disabled: true).submit()
        XCTAssertEqual(sent, 0)
        XCTAssertEqual(revised, 0)
        change.submit()
        XCTAssertEqual(revised, 1)
        state.attachments = [.init(name: "note.txt", mimeType: "text/plain", kind: .file,
                                   origin: .file, data: Data([65]))]
        change.submit()
        state.draftMessage = ""
        change.submit()
        message.submit()
        XCTAssertEqual(sent, 1)
        XCTAssertEqual(revised, 1)
        state.attachments.removeAll()
        state.draftMessage = String(repeating: "a", count: 4000)
        XCTAssertTrue(change.canSend)
        state.draftMessage += "\u{0301}"
        change.submit()
        XCTAssertEqual(revised, 1)
        XCTAssertFalse(change.canSend)
        XCTAssertNotNil(state.revisionWarning(.simplifiedChinese))
    }

    func testOnlyConfirmedPausedTasksCanBeSelectedAndSelectionCannotMoveOnRefresh() {
        let work = DirectRoomWork(isPaused: true, hasDelivery: true, hasTask: true)
        let tasks = [activity("a", "paused"), activity("b", "paused"),
                     activity("c", "model_running"), activity("d", "paused", task: "unavailable"),
                     activity("e", "pausing")]
        let options = PausedWorkTarget.choices(work: work, tasks: tasks, available: true)
        XCTAssertEqual(options, [.task(tasks[0].id), .task(tasks[1].id)])
        XCTAssertTrue(PausedWorkTarget.choices(work: work, tasks: tasks, available: false).isEmpty)
        XCTAssertTrue(PausedWorkTarget.choices(work: work, tasks: [], available: true).isEmpty)
        var selection = PausedWorkSelection()
        selection.update(options, taskCount: tasks.count)
        XCTAssertNil(selection.target)
        selection.target = options[1]
        selection.update(options.reversed(), taskCount: 2)
        XCTAssertEqual(selection.target, options[1])
        selection.update([options[0]], taskCount: 1)
        XCTAssertNil(selection.target)
        selection.update([], taskCount: 0)
        selection.update([options[0]], taskCount: 1)
        XCTAssertNil(selection.target)
        let delivery = DirectRoomWork(isPaused: true, hasDelivery: true, hasTask: false)
        XCTAssertEqual(PausedWorkTarget.choices(work: delivery, tasks: [], available: true), [.instruction])
        let strip = AgentDirectActivityStrip(tasks: [], action: .pause, available: true, hasTask: false)
        XCTAssertTrue(strip.running)
        XCTAssertEqual(NSHostingView(rootView: strip.frame(width: 320)).fittingSize.height, 34, accuracy: 1)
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

@MainActor
private final class TaskDetailFixture: ObservableObject {
    @Published var rows: [LocalAgentDirectTaskActivity] = []
    @Published var selection: AgentTaskDetail?
    @Published var agentID = "agent"
    var loaded: [PetActivity] = []
}

private struct TaskDetailHarness: View {
    @ObservedObject var page: TaskDetailFixture

    var body: some View {
        VStack {
            ForEach(page.rows) { row in Text(row.activity?.title ?? "Archived") }
        }
        .frame(width: 920, height: 700)
        .modifier(AgentTaskDetailPresenter(selection: $page.selection, owner: "owner", agentID: page.agentID) {
            page.loaded.append($0)
            throw CocoaError(.fileNoSuchFile)
        })
    }
}
