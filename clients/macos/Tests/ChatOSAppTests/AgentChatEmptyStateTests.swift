import AppKit
import ChatOSConnector
import ChatOSCore
import SwiftUI
import XCTest
@testable import ChatOSApp

@MainActor
final class AgentChatEmptyStateTests: XCTestCase {
    func testEmptyStateIsCenteredInViewportAndTracksResize() async throws {
        let measurement = EmptyStateMeasurement()
        let hosting = NSHostingView(rootView: timeline(measurement: measurement))
        let window = mount(hosting, width: 900, height: 600)
        defer { window.close() }
        try await settle(hosting)
        let initial = try XCTUnwrap(measurement.frame)
        XCTAssertEqual(initial.midX, 450, accuracy: 1)
        XCTAssertEqual(initial.midY, 300, accuracy: 1)
        XCTAssertNil(findScrollView(in: hosting))

        window.setContentSize(NSSize(width: 500, height: 350))
        try await settle(hosting)
        let resized = try XCTUnwrap(measurement.frame)
        XCTAssertEqual(resized.midX, 250, accuracy: 1)
        XCTAssertEqual(resized.midY, 175, accuracy: 1)
        XCTAssertEqual(resized.size, initial.size)
    }

    func testFirstMessageReplacesEmptyStateWithScrollableTimeline() async throws {
        let measurement = EmptyStateMeasurement()
        let hosting = NSHostingView(rootView: timeline(measurement: measurement))
        let window = mount(hosting, width: 900, height: 600)
        defer { window.close() }
        try await settle(hosting)
        hosting.rootView = timeline(items: [.init(id: "first")], measurement: measurement)
        try await settle(hosting)
        XCTAssertNotNil(findScrollView(in: hosting))

        hosting.rootView = timeline(measurement: measurement)
        try await settle(hosting)
        XCTAssertNil(findScrollView(in: hosting))
    }

    func testOlderHistoryActionIsNotCoveredByEmptyPlaceholder() async throws {
        let hosting = NSHostingView(rootView: timeline(hasOlder: true, measurement: .init()))
        let window = mount(hosting, width: 900, height: 600)
        defer { window.close() }
        try await settle(hosting)
        XCTAssertNotNil(findScrollView(in: hosting))
    }

    func testRowsUseNaturalHeightsAndKeepExplicitSpacing() async throws {
        let measurement = EmptyStateMeasurement()
        let hosting = NSHostingView(rootView: timeline(
            items: [
                .init(id: "short", height: 80),
                .init(id: "long", height: 220),
            ],
            measurement: measurement
        ))
        let window = mount(hosting, width: 900, height: 600)
        defer { window.close() }
        try await settle(hosting)

        let short = try XCTUnwrap(measurement.rowFrames["short"])
        let long = try XCTUnwrap(measurement.rowFrames["long"])
        XCTAssertEqual(short.height, 80, accuracy: 1)
        XCTAssertEqual(long.height, 220, accuracy: 1)
        XCTAssertLessThan(short.minY, 40, "a short conversation should stay top-aligned")
        XCTAssertGreaterThanOrEqual(long.minY - short.maxY, 15)
    }

    func testLongTimelinePositionsLatestMessageAtBottom() async throws {
        let measurement = EmptyStateMeasurement()
        let items = (0..<6).map { EmptyStateItem(id: "row-\($0)", height: 180) }
        let hosting = NSHostingView(rootView: timeline(items: items, measurement: measurement))
        let window = mount(hosting, width: 900, height: 600)
        defer { window.close() }
        try await settle(hosting)

        let last = try XCTUnwrap(measurement.rowFrames["row-5"])
        XCTAssertGreaterThan(last.maxY, 500)
        XCTAssertLessThanOrEqual(last.maxY, 600)
    }

    func testSwitchingAgentTracksLatestWhileRowsFinishLayout() async throws {
        let measurement = EmptyStateMeasurement()
        let short = [EmptyStateItem(id: "short", height: 90)]
        var items = (0..<20).map { EmptyStateItem(id: "row-\($0)", height: 90) }
        let hosting = NSHostingView(rootView: timeline(items: short, measurement: measurement).id("first"))
        let window = mount(hosting, width: 900, height: 600)
        defer { window.close() }
        try await settle(hosting)

        hosting.rootView = timeline(items: items, hasOlder: true, measurement: measurement).id("second")
        try await settle(hosting)
        assertAtBottom(hosting)

        // Markdown and attachments can finish layout after the initial data snapshot.
        for height: CGFloat in [106, 720] {
            items[19].height = height
            hosting.rootView = timeline(items: items, hasOlder: true, measurement: measurement).id("second")
            try await settle(hosting)
            assertAtBottom(hosting)
        }
        window.setContentSize(NSSize(width: 750, height: 440))
        try await settle(hosting)
        assertAtBottom(hosting)

        hosting.rootView = timeline(items: short, measurement: measurement).id("first")
        try await settle(hosting)
        XCTAssertLessThan(try XCTUnwrap(measurement.rowFrames["short"]).minY, 40)
        hosting.rootView = timeline(items: items, hasOlder: true, measurement: measurement).id("second")
        try await settle(hosting)
        assertAtBottom(hosting)
    }

    func testReadingHistoryDoesNotFollowIncomingMessagesUntilExplicitSend() async throws {
        let measurement = EmptyStateMeasurement()
        var items = (0..<20).map { EmptyStateItem(id: "row-\($0)", height: 120) }
        let hosting = NSHostingView(rootView: timeline(items: items, measurement: measurement))
        let window = mount(hosting, width: 900, height: 600)
        defer { window.close() }
        try await settle(hosting)
        let scroll = try XCTUnwrap(findScrollView(in: hosting))
        scroll.contentView.scroll(to: NSPoint(x: 0, y: 450))
        scroll.reflectScrolledClipView(scroll.contentView)
        try await settle(hosting)
        let readingPosition = scroll.documentVisibleRect.minY
        XCTAssertEqual(readingPosition, 450, accuracy: 2)

        items.append(.init(id: "incoming", height: 300))
        hosting.rootView = timeline(items: items, measurement: measurement)
        try await settle(hosting)
        XCTAssertEqual(scroll.documentVisibleRect.minY, readingPosition, accuracy: 2)
        hosting.rootView = timeline(items: items, request: 1, measurement: measurement)
        try await settle(hosting)
        assertAtBottom(hosting)
    }

    func testScrollIntoHistoryWinsWhenLastRowReflowsInSameLayoutPass() async throws {
        let measurement = EmptyStateMeasurement()
        var items = (0..<20).map { EmptyStateItem(id: "row-\($0)", height: 150) }
        let hosting = NSHostingView(rootView: timeline(items: items, measurement: measurement))
        let window = mount(hosting, width: 900, height: 600)
        defer { window.close() }
        try await settle(hosting)

        items.append(.init(id: "sent", height: 100))
        hosting.rootView = timeline(items: items, request: 1, measurement: measurement)
        try await settle(hosting)
        assertAtBottom(hosting)
        let scroll = try XCTUnwrap(findScrollView(in: hosting))
        let target = scroll.documentVisibleRect.minY - 520
        // The attachment finishes loading in the same display cycle as a scroll up.
        items[20].height = 780
        hosting.rootView = timeline(items: items, request: 1, measurement: measurement)
        scroll.contentView.scroll(to: NSPoint(x: 0, y: target))
        scroll.reflectScrolledClipView(scroll.contentView)
        try await settle(hosting)
        XCTAssertEqual(scroll.documentVisibleRect.minY, target, accuracy: 2)

        items.append(.init(id: "reply", height: 250))
        hosting.rootView = timeline(items: items, request: 1, measurement: measurement)
        try await settle(hosting)
        XCTAssertEqual(scroll.documentVisibleRect.minY, target, accuracy: 2)
        hosting.rootView = timeline(items: items, request: 2, measurement: measurement)
        try await settle(hosting)
        assertAtBottom(hosting)
    }

    func testRepeatedSendsAndScrollingInMixedHeightHistory() async throws {
        let measurement = EmptyStateMeasurement()
        let heights: [CGFloat] = [82, 1600, 90, 520, 165, 1830, 310, 420, 480, 230]
        var items = (0..<20).map { EmptyStateItem(id: "row-\($0)", height: heights[$0 % heights.count]) }
        let hosting = NSHostingView(rootView: timeline(items: items, hasOlder: true, measurement: measurement))
        let window = mount(hosting, width: 1200, height: 1140)
        defer { window.close() }
        try await settle(hosting)
        let scroll = try XCTUnwrap(findScrollView(in: hosting))
        for request in 1...3 {
            items.append(.init(id: "sent-\(request)", height: 100))
            hosting.rootView = timeline(items: items, hasOlder: true, request: request, measurement: measurement)
            try await settle(hosting)
            assertAtBottom(hosting)
            XCTAssertFalse(measurement.readingHistory)

            let original = scroll.documentVisibleRect.minY
            items[items.count - 1].height = 780
            hosting.rootView = timeline(items: items, hasOlder: true, request: request, measurement: measurement)
            scroll.contentView.scroll(to: NSPoint(x: 0, y: original - 1680))
            scroll.reflectScrolledClipView(scroll.contentView)
            try await settle(hosting)
            XCTAssertLessThan(scroll.documentVisibleRect.minY, original - 500)
            XCTAssertTrue(measurement.readingHistory)
        }
    }

    func testDetachedWindowKeepsScrollPositionUntilReturnToLatest() async throws {
        let measurement = EmptyStateMeasurement()
        let items = (0..<300).map { EmptyStateItem(id: "row-\($0)", height: 100) }
        let hosting = NSHostingView(rootView: timeline(items: items, hasOlder: true, measurement: measurement))
        let window = mount(hosting, width: 900, height: 600)
        defer { window.close() }
        try await settle(hosting)
        let scroll = try XCTUnwrap(findScrollView(in: hosting))
        scroll.contentView.scroll(to: NSPoint(x: 0, y: 520))
        scroll.reflectScrolledClipView(scroll.contentView)
        try await settle(hosting)
        let position = scroll.documentVisibleRect.minY
        hosting.rootView = timeline(items: items, hasOlder: true, hasNewer: true, measurement: measurement)
        try await settle(hosting)
        XCTAssertEqual(scroll.documentVisibleRect.minY, position, accuracy: 2)
        hosting.rootView = timeline(items: Array(items.suffix(20)), hasOlder: true, request: 1, measurement: measurement)
        try await settle(hosting)
        assertAtBottom(hosting)
    }

    private func assertAtBottom(_ view: NSView, file: StaticString = #filePath, line: UInt = #line) {
        guard let scroll = findScrollView(in: view), let document = scroll.documentView else {
            return XCTFail("Expected a scrollable transcript", file: file, line: line)
        }
        XCTAssertGreaterThan(document.bounds.height, scroll.documentVisibleRect.height, file: file, line: line)
        XCTAssertEqual(scroll.documentVisibleRect.maxY, document.bounds.maxY, accuracy: 2, file: file, line: line)
    }

    func testLargeTimelineConstructsOnlyVisibleRowsWhileScrolling() async throws {
        let measurement = EmptyStateMeasurement()
        let items = (0..<1_000).map { EmptyStateItem(id: "row-\($0)", height: 100) }
        let hosting = NSHostingView(rootView: timeline(items: items, measurement: measurement))
        let window = mount(hosting, width: 900, height: 600)
        defer { window.close() }
        try await settle(hosting)

        let initialCount = measurement.constructedIDs.count
        XCTAssertGreaterThan(initialCount, 0)
        XCTAssertLessThan(initialCount, 40)

        let scrollView = try XCTUnwrap(findScrollView(in: hosting))
        scrollView.contentView.scroll(to: NSPoint(x: 0, y: 8_000))
        scrollView.reflectScrolledClipView(scrollView.contentView)
        try await settle(hosting)
        XCTAssertGreaterThan(measurement.constructedIDs.count, initialCount)
        XCTAssertLessThan(measurement.constructedIDs.count, 80)
    }

    func testLongReplyExpandsAndCollapsesInsideOneScrollView() async throws {
        let text = "**开头** " + String(repeating: "中文 abc ", count: 730) + "最后一行"
        let measurement = EmptyStateMeasurement()
        func conversation(_ items: [EmptyStateItem]) -> some View {
            AgentChatTimelineView(
                items: items, hasOlderItems: false,
                isLoadingOlderItems: false, scrollToLatestRequest: 0, loadOlderItems: { nil },
                readingHistoryChanged: { measurement.readingHistory = $0 },
                rowContent: { item in
                    if item.id == "long" { AgentChatMessageText(markdown: text) }
                    else { Text(item.id).frame(height: item.height) }
                },
                emptyContent: { EmptyView() }
            )
        }
        let first = EmptyStateItem(id: "long")
        let hosting = NSHostingView(rootView: conversation([first]))
        let window = mount(hosting, width: 900, height: 600)
        defer { window.close() }
        try await settle(hosting)
        let scroll = try XCTUnwrap(findScrollView(in: hosting))
        func renderedText() throws -> String {
            let view = try XCTUnwrap(descendant(MarkdownLayoutTextView.self, in: hosting))
            XCTAssertTrue(view.enclosingScrollView === scroll)
            return view.string
        }
        let preview = try renderedText()
        XCTAssertFalse(preview.contains("最后一行"))
        try XCTUnwrap(descendant(NSButton.self, in: hosting)).performClick(nil)
        try await settle(hosting)
        XCTAssertTrue(try renderedText().hasSuffix("最后一行"))
        XCTAssertTrue(measurement.readingHistory)
        XCTAssertEqual(scroll.documentVisibleRect.minY, 0, accuracy: 2)
        XCTAssertGreaterThan(try XCTUnwrap(scroll.documentView).frame.height, 600)
        try XCTUnwrap(descendant(NSButton.self, in: hosting)).performClick(nil)
        try await settle(hosting)
        XCTAssertEqual(try renderedText(), preview)
        XCTAssertFalse(measurement.readingHistory, "Collapsing back to a fully visible timeline should follow replies")
        hosting.rootView = conversation([first, .init(id: "reply", height: 720)])
        try await settle(hosting)
        assertAtBottom(hosting)
    }

    func testArrivalsCountOnlyAppendedMessagesAcrossRefreshes() {
        var arrivals = AgentChatArrivals()
        func record(_ ids: [String], after previous: String?) {
            arrivals.record(ids.map { EmptyStateItem(id: $0) }, after: previous) { $0.id != "proposal" }
        }
        record(["old", "a"], after: nil)
        XCTAssertEqual(arrivals.count, 0)
        record(["older", "old", "a", "b", "proposal", "c"], after: "a")
        XCTAssertEqual(arrivals.count, 2)
        record(["older", "old", "a", "b", "c", "proposal"], after: "c")
        XCTAssertEqual(arrivals.count, 2)
        record(["a", "b", "c", "d"], after: "c")
        XCTAssertEqual(arrivals.count, 3)
        record(["other", "window"], after: "d")
        XCTAssertEqual(arrivals.count, 0)
        record(["other", "window", "e"], after: "window")
        record(["loaded", "page"], after: nil)
        XCTAssertEqual(arrivals.count, 0)
    }

    func testLatestButtonJumpsLocallyAndOnlyReloadsDetachedHistory() async throws {
        let measurement = EmptyStateMeasurement()
        var reloads = 0
        func conversation(_ count: Int, detached: Bool = false) -> some View {
            AgentChatTimelineView(
                items: (0..<count).map { EmptyStateItem(id: "row-\($0)") }, hasOlderItems: false,
                isLoadingOlderItems: false, scrollToLatestRequest: 0, loadOlderItems: { nil },
                hasNewerItems: detached, returnToLatest: { reloads += 1 },
                readingHistoryChanged: { measurement.readingHistory = $0 },
                rowContent: { Text($0.id).frame(height: 100) }, emptyContent: { EmptyView() }
            ).buttonStyle(.link)
        }
        let host = NSHostingView(rootView: conversation(40))
        let window = mount(host, width: 950, height: 680)
        defer { window.close() }
        try await settle(host)
        let scroll = try XCTUnwrap(findScrollView(in: host))
        XCTAssertNil(descendant(NSButton.self, in: host))
        scroll.contentView.scroll(to: .init(x: 0, y: 1200))
        scroll.reflectScrolledClipView(scroll.contentView)
        try await settle(host)
        XCTAssertTrue(measurement.readingHistory)
        XCTAssertNotNil(descendant(NSButton.self, in: host))
        host.rootView = conversation(43)
        try await settle(host)
        XCTAssertEqual(scroll.documentVisibleRect.minY, 1200, accuracy: 2)
        try XCTUnwrap(descendant(NSButton.self, in: host)).performClick(nil)
        try await settle(host)
        assertAtBottom(host)
        XCTAssertFalse(measurement.readingHistory)
        XCTAssertNil(descendant(NSButton.self, in: host))
        XCTAssertEqual(reloads, 0)

        scroll.contentView.scroll(to: .init(x: 0, y: 1200))
        scroll.reflectScrolledClipView(scroll.contentView)
        try await settle(host)
        host.rootView = conversation(43, detached: true)
        try await settle(host)
        let button = try XCTUnwrap(descendant(NSButton.self, in: host))
        XCTAssertNil(button.enclosingScrollView)
        button.performClick(nil)
        try await settle(host)
        XCTAssertEqual(reloads, 1)
    }

    func testCollapseInHistoryKeepsFollowingMessageAtReadingPosition() async throws {
        try await checkCollapse(count: 40, bottom: 380)
        // A newly shortened page near the end can evict the entire preview.
        try await checkCollapse(count: 28, bottom: 490)
    }

    private func checkCollapse(count: Int, bottom: CGFloat) async throws {
        let measurement = EmptyStateMeasurement()
        let text = "**开头** " + String(repeating: "中文 abc ", count: 1_600) + "最后一行"
        let items = (0..<count).map { EmptyStateItem(id: "row-\($0)", height: CGFloat(80 + ($0 % 3) * 20)) }
        let host = NSHostingView(rootView: AgentChatTimelineView(
            items: items, hasOlderItems: false, isLoadingOlderItems: false,
            scrollToLatestRequest: 0, loadOlderItems: { nil },
            readingHistoryChanged: { measurement.readingHistory = $0 },
            rowContent: { item in
                Group {
                    if item.id == "row-20" {
                        VStack(alignment: .leading, spacing: 6) {
                            Text("Agent").font(.caption)
                            AgentChatMessageText(markdown: text).padding(12)
                        }
                    } else {
                        Text(item.id).frame(height: item.height)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .onGeometryChange(for: CGRect.self, of: { $0.frame(in: .named("page")) }) {
                    measurement.rowFrames[item.id] = $0
                }
            }, emptyContent: { EmptyView() }
        ).coordinateSpace(name: "page"))
        host.sizingOptions = []
        let window = mount(host, width: 950, height: 680)
        defer { window.close() }
        try await settle(host)
        let scroll = try XCTUnwrap(findScrollView(in: host))
        func move(_ y: CGFloat) async throws {
            scroll.contentView.scroll(to: .init(x: 0, y: y))
            scroll.reflectScrolledClipView(scroll.contentView)
            try await settle(host)
        }
        try await move(2180)
        let initial = try XCTUnwrap(measurement.rowFrames["row-20"])
        try XCTUnwrap(descendant(NSButton.self, in: scroll)).performClick(nil)
        try await settle(host)
        let expanded = try XCTUnwrap(measurement.rowFrames["row-20"])
        XCTAssertGreaterThan(expanded.height, 1200)
        try await move(scroll.documentVisibleRect.minY + expanded.maxY - bottom)
        let following = try XCTUnwrap(measurement.rowFrames["row-21"])
        XCTAssertEqual(following.minY, bottom + 16, accuracy: 2)
        try XCTUnwrap(descendant(NSButton.self, in: scroll)).performClick(nil)
        try await settle(host)
        let collapsed = try XCTUnwrap(measurement.rowFrames["row-20"])
        XCTAssertEqual(collapsed.height, initial.height, accuracy: 2)
        XCTAssertEqual(collapsed.maxY, bottom, accuracy: 2)
        XCTAssertEqual(try XCTUnwrap(measurement.rowFrames["row-21"]).minY, following.minY, accuracy: 2)
        XCTAssertTrue(measurement.readingHistory)
        XCTAssertNotNil(descendant(NSButton.self, in: scroll))
    }

    func testThumbnailArrivalDoesNotMoveTextBelowImage() async throws {
        let measurement = EmptyStateMeasurement()
        let attachment = ProjectAgentMessageAttachment(
            id: "image", name: "image.png", mimeType: "image/png", size: 300, kind: .image, origin: .file
        )
        let context = try XCTUnwrap(CGContext(data: nil, width: 96, height: 30, bitsPerComponent: 8,
            bytesPerRow: 384, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        let thumbnail = AgentMessageAttachmentThumbnail(
            attachment: attachment, decoded: .init(image: try XCTUnwrap(context.makeImage()))
        )
        let service = NativeAgentGroupChatService(
            databaseURL: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        )
        func conversation(loaded: Bool, agent: Bool) -> some View {
            AgentChatTimelineView(
                items: (0..<20).map { EmptyStateItem(id: "row-\($0)") }, hasOlderItems: false,
                isLoadingOlderItems: false, scrollToLatestRequest: 0,
                rowState: { .init(thumbnails: $0.id == "row-1" && loaded ? [thumbnail] : []) },
                loadOlderItems: { nil },
                rowContent: { item in
                    Group {
                        if item.id == "row-1" {
                            AgentMessageAttachmentChips(
                                ownerUserID: "test", roomID: "test", messageID: item.id, creatorName: "test",
                                isAgent: agent, attachments: [attachment],
                                thumbnailsByID: loaded ? [attachment.id: thumbnail] : [:], service: service
                            )
                        } else {
                            Text(item.id).frame(height: 80)
                        }
                    }
                    .onGeometryChange(for: CGRect.self, of: { $0.frame(in: .named("page")) }) {
                        measurement.rowFrames[item.id] = $0
                    }
                }, emptyContent: { EmptyView() }
            ).coordinateSpace(name: "page")
        }
        for agent in [true, false] {
            let host = NSHostingView(rootView: conversation(loaded: false, agent: agent))
            let window = mount(host, width: agent ? 950 : 320, height: 680)
            defer { window.close() }
            try await settle(host)
            let scroll = try XCTUnwrap(findScrollView(in: host))
            scroll.contentView.scroll(to: .init(x: 0, y: 145))
            scroll.reflectScrolledClipView(scroll.contentView)
            try await settle(host)
            let placeholder = try XCTUnwrap(measurement.rowFrames["row-1"])
            let next = try XCTUnwrap(measurement.rowFrames["row-2"])
            XCTAssertLessThan(placeholder.minY, 0)
            XCTAssertGreaterThan(placeholder.maxY, 0)
            host.rootView = conversation(loaded: true, agent: agent)
            try await settle(host)
            XCTAssertEqual(try XCTUnwrap(measurement.rowFrames["row-1"]).height, placeholder.height, accuracy: 1)
            XCTAssertEqual(try XCTUnwrap(measurement.rowFrames["row-2"]).minY, next.minY, accuracy: 1)
        }
    }

    func testManualScrollWinsOverDelayedPageAnchor() async throws {
        try await checkPageAnchor(scrollDuringLoad: true)
    }

    func testPageAnchorKeepsOldBoundaryVisibleWithoutManualScroll() async throws {
        try await checkPageAnchor(scrollDuringLoad: false)
    }

    private func checkPageAnchor(scrollDuringLoad: Bool) async throws {
        var pending: CheckedContinuation<String?, Never>?
        let measurement = EmptyStateMeasurement()
        defer { pending?.resume(returning: nil) }
        func conversation(_ count: Int) -> some View {
            AgentChatTimelineView(
                items: (0..<count).map { EmptyStateItem(id: "row-\($0)") }, hasOlderItems: false,
                isLoadingOlderItems: count > 30, scrollToLatestRequest: 0, loadOlderItems: { nil },
                hasNewerItems: true, loadNewerItems: { await withCheckedContinuation { pending = $0 } },
                rowContent: { item in
                    Text(item.id).frame(height: 100)
                        .onGeometryChange(for: CGRect.self, of: { $0.frame(in: .named("page")) }) {
                            measurement.rowFrames[item.id] = $0
                        }
                }, emptyContent: { EmptyView() }
            ).buttonStyle(.link).coordinateSpace(name: "page")
        }
        let hosting = NSHostingView(rootView: conversation(30))
        let window = mount(hosting, width: 950, height: 805)
        defer { window.close() }
        try await settle(hosting)
        let scroll = try XCTUnwrap(findScrollView(in: hosting))
        let bottom = try XCTUnwrap(scroll.documentView).bounds.maxY - scroll.documentVisibleRect.height
        scroll.contentView.scroll(to: .init(x: 0, y: bottom))
        scroll.reflectScrolledClipView(scroll.contentView)
        try await settle(hosting)
        try XCTUnwrap(descendant(NSButton.self, in: scroll)).performClick(nil)
        try await settle(hosting)
        let response = try XCTUnwrap(pending)
        hosting.rootView = conversation(40)
        try await settle(hosting)

        let position = scroll.documentVisibleRect.minY - 620
        if scrollDuringLoad {
            let wheel = try XCTUnwrap(CGEvent(scrollWheelEvent2Source: nil, units: .pixel,
                                              wheelCount: 1, wheel1: 620, wheel2: 0, wheel3: 0))
            scroll.scrollWheel(with: try XCTUnwrap(NSEvent(cgEvent: wheel)))
            try await settle(hosting)
            XCTAssertEqual(scroll.documentVisibleRect.minY, position, accuracy: 2)
        }
        pending = nil
        response.resume(returning: "row-29")
        try await settle(hosting)
        if scrollDuringLoad {
            XCTAssertEqual(scroll.documentVisibleRect.minY, position, accuracy: 2)
        } else {
            let boundary = try XCTUnwrap(measurement.rowFrames["row-29"])
            XCTAssertEqual(boundary.maxY, scroll.documentVisibleRect.height, accuracy: 20)
        }
    }

    func testLeavingTimelineCancelsPendingHistoryNavigation() async throws {
        var started = false
        var cancelled = false
        func read() async {
            started = true
            try? await Task.sleep(for: .seconds(2))
            cancelled = Task.isCancelled
        }
        let hosting = NSHostingView(rootView: AnyView(AgentChatTimelineView(
            items: [EmptyStateItem(id: "old")], hasOlderItems: false,
            isLoadingOlderItems: false, scrollToLatestRequest: 0, loadOlderItems: { nil },
            hasNewerItems: true, loadNewerItems: { await read(); return "old" },
            returnToLatest: { await read() },
            rowContent: { Text($0.id) }, emptyContent: { EmptyView() }
        ).buttonStyle(.link))) // Expose a native button to performClick in the test host.
        let window = mount(hosting, width: 900, height: 600)
        defer { window.close() }
        try await settle(hosting)
        try XCTUnwrap(descendant(NSButton.self, in: hosting)).performClick(nil)
        try await settle(hosting)
        XCTAssertTrue(started)
        hosting.rootView = AnyView(EmptyView())
        try await settle(hosting)
        XCTAssertTrue(cancelled)
    }

    func testMessagePreviewBoundsCodeAndLeavesOrdinaryMessagesIntact() throws {
        XCTAssertNil(AgentChatMessageText.preview(for: String(repeating: "中", count: 600)))
        let code = String(repeating: "abc\n", count: 50)
        let preview = try XCTUnwrap(AgentChatMessageText.preview(for: code))
        XCTAssertEqual(preview.split(separator: "\n").count, 12)
        let emoji = String(repeating: "👨‍👩‍👧‍👦", count: 500)
        XCTAssertEqual(AgentChatMessageText.preview(for: emoji), String(emoji.prefix(360)) + "…")
        XCTAssertNil(AgentChatMessageText.preview(for: String(emoji.prefix(200))))
    }

    func testRunningIndicatorDoesNotContinuouslyRelayoutChat() async throws {
        let items = (0..<20).map { EmptyStateItem(id: "row-\($0)", height: 120) }
        let hosting = CountingChatHost(rootView: VStack {
            timeline(items: items, measurement: .init())
            AgentDirectTaskSpinner()
        })
        hosting.sizingOptions = []
        let window = mount(hosting, width: 900, height: 600)
        defer { window.close() }
        try await settle(hosting)
        hosting.layoutCount = 0
        try await Task.sleep(for: .milliseconds(250))
        // Allow incidental system layout passes, but catch an unbounded layout loop.
        XCTAssertLessThan(hosting.layoutCount, 30)
    }

    func testTimelineRebuildsOnlyChangedRowsIncludingActions() async throws {
        let measurement = EmptyStateMeasurement()
        var items = [EmptyStateItem(id: "first"), EmptyStateItem(id: "second")]
        let hosting = NSHostingView(rootView: timeline(items: items, measurement: measurement))
        let window = mount(hosting, width: 900, height: 600)
        defer { window.close() }
        try await settle(hosting)
        let initial = measurement.rowBuilds
        XCTAssertEqual(initial.count, 2)

        hosting.rootView = timeline(items: items, request: 1, measurement: measurement)
        try await settle(hosting)
        XCTAssertEqual(measurement.rowBuilds, initial)

        items[1].height = 120
        hosting.rootView = timeline(items: items, request: 1, measurement: measurement)
        try await settle(hosting)
        XCTAssertEqual(measurement.rowBuilds["first"], initial["first"])
        XCTAssertEqual(measurement.rowFrames["second"]?.height, 120)

        let beforeAction = measurement.rowBuilds
        hosting.rootView = timeline(items: items, request: 1, actionIDs: ["first"], measurement: measurement)
        try await settle(hosting)
        XCTAssertEqual(measurement.rowFrames["first"]?.height, 40)
        XCTAssertEqual(measurement.rowBuilds["second"], beforeAction["second"])
    }

    func testThumbnailOnlyInvalidatesItsMessage() throws {
        let attachment = ProjectAgentMessageAttachment(
            id: "image", name: "image.png", mimeType: "image/png", size: 300, kind: .image, origin: .file
        )
        let context = try XCTUnwrap(CGContext(data: nil, width: 4, height: 4, bitsPerComponent: 8,
            bytesPerRow: 16, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        let thumbnail = AgentMessageAttachmentThumbnail(
            attachment: attachment, decoded: .init(image: try XCTUnwrap(context.makeImage()))
        )
        for hasImage in [false, true] {
            let message = ProjectAgentMessage(id: "id", ownerUserID: "owner", roomID: "room",
                draft: .init(senderKind: .agent, senderID: "agent", content: "hi"),
                rootMessageID: "root", attachments: hasImage ? [attachment] : [], createdAtUnixMs: 1)
            let state = AgentChatTimelineRowState.message(message, profiles: [:], thumbnails: ["image": thumbnail])
            XCTAssertEqual(state.thumbnails, hasImage ? [thumbnail] : [])
        }
    }

    func testRepeatedMarkdownTimelinePresentationDoesNotReenterWindowConstraints() async throws {
        let state = TimelinePresentationState()
        let hosting = NSHostingView(rootView: TimelinePresentationHarness(state: state))
        let window = mount(hosting, width: 900, height: 600)
        defer { window.close() }

        for _ in 0..<6 {
            state.showsTimeline = true
            try await settle(hosting)
            assertAtBottom(hosting)

            state.showsTimeline = false
            try await settle(hosting)
            XCTAssertNil(findScrollView(in: hosting))
        }
    }

    private func timeline(
        items: [EmptyStateItem] = [], hasOlder: Bool = false, hasNewer: Bool = false,
        request: Int = 0, actionIDs: Set<String> = [], measurement: EmptyStateMeasurement
    ) -> some View {
        AgentChatTimelineView(
            items: items, hasOlderItems: hasOlder,
            isLoadingOlderItems: false, scrollToLatestRequest: request,
            rowState: { .init(isActing: actionIDs.contains($0.id)) }, loadOlderItems: { nil },
            hasNewerItems: hasNewer,
            readingHistoryChanged: { measurement.readingHistory = $0 },
            rowContent: { item in
                let _ = measurement.rowBuilds[item.id, default: 0] += 1
                Text(item.id)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .frame(height: actionIDs.contains(item.id) ? 40 : item.height)
                    .onAppear { measurement.constructedIDs.insert(item.id) }
                    .onGeometryChange(
                        for: CGRect.self,
                        of: { $0.frame(in: .named("viewport")) }
                    ) { measurement.rowFrames[item.id] = $0 }
            },
            emptyContent: {
                Text("开始对话")
                    .frame(width: 160, height: 90)
                    .onGeometryChange(for: CGRect.self, of: { $0.frame(in: .named("viewport")) }) {
                        measurement.frame = $0
                    }
            }
        )
        .coordinateSpace(name: "viewport")
    }

    private func mount(_ view: NSView, width: CGFloat, height: CGFloat) -> NSWindow {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: width, height: height),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = view
        return window
    }

    private func settle(_ view: NSView) async throws {
        for _ in 0..<5 {
            view.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    private func findScrollView(in view: NSView) -> NSScrollView? {
        descendant(NSScrollView.self, in: view)
    }

    private func descendant<T: NSView>(_ type: T.Type, in view: NSView) -> T? {
        if let match = view as? T { return match }
        return view.subviews.lazy.compactMap { self.descendant(type, in: $0) }.first
    }
}

@MainActor
private final class TimelinePresentationState: ObservableObject {
    @Published var showsTimeline = false
}

private struct TimelinePresentationHarness: View {
    @ObservedObject var state: TimelinePresentationState

    private let items = (0..<50).map {
        EmptyStateItem(id: "markdown-row-\($0)", height: 0)
    }

    var body: some View {
        if state.showsTimeline {
            AgentChatTimelineView(
                items: items,
                hasOlderItems: false,
                isLoadingOlderItems: false,
                scrollToLatestRequest: 0,
                loadOlderItems: { nil },
                rowContent: { item in
                    MarkdownDocumentView(
                        markdown: "**\(item.id)** " + String(repeating: "自然高度消息内容 ", count: 40),
                        widthBehavior: .fitContent
                    )
                    .padding(12)
                },
                emptyContent: { EmptyView() }
            )
        } else {
            Text("总览")
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}

private final class CountingChatHost<Content: View>: NSHostingView<Content> {
    var layoutCount = 0

    override func layout() {
        layoutCount += 1
        super.layout()
    }
}

private struct EmptyStateItem: Identifiable, Equatable {
    let id: String
    var height: CGFloat = 20
}

@MainActor
private final class EmptyStateMeasurement {
    var frame: CGRect?
    var readingHistory = false
    var rowFrames: [String: CGRect] = [:]
    var rowBuilds: [String: Int] = [:]
    var constructedIDs: Set<String> = []
}
