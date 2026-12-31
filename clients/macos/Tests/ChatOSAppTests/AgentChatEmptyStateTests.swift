import AppKit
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
        request: Int = 0, measurement: EmptyStateMeasurement
    ) -> some View {
        AgentChatTimelineView(
            items: items, hasOlderItems: hasOlder,
            isLoadingOlderItems: false, scrollToLatestRequest: request, loadOlderItems: { nil },
            hasNewerItems: hasNewer,
            readingHistoryChanged: { measurement.readingHistory = $0 },
            rowContent: { item in
                Text(item.id)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .frame(height: item.height)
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
        if let scrollView = view as? NSScrollView { return scrollView }
        return view.subviews.lazy.compactMap { self.findScrollView(in: $0) }.first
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

private struct EmptyStateItem: Identifiable, Equatable {
    let id: String
    var height: CGFloat = 20
}

@MainActor
private final class EmptyStateMeasurement {
    var frame: CGRect?
    var readingHistory = false
    var rowFrames: [String: CGRect] = [:]
    var constructedIDs: Set<String> = []
}
