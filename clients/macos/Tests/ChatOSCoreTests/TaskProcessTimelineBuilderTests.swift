import ChatOSCore
import XCTest

final class TaskProcessTimelineBuilderTests: XCTestCase {
    func testBuildsStructuredTimelineFromProcessLog() {
        let items = TaskProcessTimelineBuilder.build(
            processLog: """
            [2026-08-24T10:00:00Z] 开始访问
            检查窗口是否可读。
            [2026-08-24T10:01:00Z] 访问受阻
            没有辅助功能权限。
            """,
            taskStatus: "blocked"
        )

        XCTAssertEqual(items.count, 2)
        XCTAssertEqual(items[0].title, "开始访问")
        XCTAssertEqual(items[0].detail, "检查窗口是否可读。")
        XCTAssertEqual(items[0].status, "succeeded")
        XCTAssertEqual(
            items[0].occurredAtDate,
            ISO8601DateFormatter().date(from: "2026-08-24T10:00:00Z")
        )
        XCTAssertEqual(items[1].title, "访问受阻")
        XCTAssertEqual(items[1].status, "blocked")
    }

    func testParsesFractionalTimestampWithExplicitOffset() {
        let item = TaskProcessTimelineBuilder.build(
            processLog: "[2026-09-14T07:30:09.136260+00:00] 开始检查\n准备执行。",
            taskStatus: "running"
        ).first

        XCTAssertNotNil(item?.occurredAtDate)
    }

    func testKeepsScreenshotLinksInProcessDetail() {
        let links = """
        [编辑器截图](chatos-plugin-artifacts/agent-example/pa_editor/screenshot.png)
        [2026-09-14T07:30:00Z](chatos-plugin-artifacts/agent-example/pa_drafts/screenshot.png)
        """
        let items = TaskProcessTimelineBuilder.build(
            processLog: """
            [2026-09-14 07:30] 浏览器实测
            验收通过。
            \(links)
            [事件] 执行结束
            """,
            taskStatus: "blocked"
        )

        XCTAssertEqual(items.map(\.title), ["浏览器实测", "执行结束"])
        XCTAssertEqual(items.first?.detail, "验收通过。\n\(links)")
        XCTAssertEqual(items.last?.status, "blocked")
    }

    func testReturnsEmptyTimelineWithoutProcessLog() {
        XCTAssertTrue(
            TaskProcessTimelineBuilder.build(processLog: nil, taskStatus: "running").isEmpty
        )
    }
}
