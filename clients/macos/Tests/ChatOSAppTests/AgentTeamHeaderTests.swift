import AppKit
import SwiftUI
import XCTest
@testable import ChatOSApp

@MainActor
final class AgentTeamHeaderTests: XCTestCase {
    func testRunControlsResistLongHighPriorityTitle() async throws {
        let normal = try await measureControls(containerWidth: 1_000)
        let narrow = try await measureControls(containerWidth: 260)
        XCTAssertGreaterThan(normal.width, 65)
        XCTAssertEqual(narrow.width, normal.width, accuracy: 1)
    }

    func testProgressKeepsStopWidthStable() async throws {
        let normal = try await measureControls(containerWidth: 260)
        let stopping = try await measureControls(containerWidth: 260, isStopping: true)
        XCTAssertEqual(stopping.width, normal.width, accuracy: 1)
    }

    func testEnlargedFontsDoNotCompressActionLabels() async throws {
        let regular = try await measureControls(containerWidth: 320)
        let wide = try await measureControls(containerWidth: 1_000, fontSize: 22)
        let narrow = try await measureControls(containerWidth: 320, fontSize: 22)
        XCTAssertEqual(narrow.width, wide.width, accuracy: 1)
        XCTAssertGreaterThan(narrow.width, regular.width)
    }

    func testHeaderKeepsStableHeight() async throws {
        let wide = try await measureHeader(width: 1_200)
        let narrow = try await measureHeader(width: 550)
        XCTAssertEqual(narrow.height, wide.height, accuracy: 1)
        XCTAssertLessThanOrEqual(narrow.width, 550)
    }

    func testHeaderLayoutStaysFiniteWhileRunControlsChange() {
        let width: CGFloat = 550
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: width, height: 180),
            styleMask: [.borderless], backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let hosting = NSHostingView(rootView: header(isRunning: false))
        window.contentView = hosting

        for index in 0..<40 {
            hosting.rootView = header(
                isRunning: index.isMultiple(of: 2),
                isStopping: index.isMultiple(of: 7)
            )
            hosting.layoutSubtreeIfNeeded()
            let size = hosting.fittingSize
            XCTAssertTrue(size.width.isFinite)
            XCTAssertTrue(size.height.isFinite)
            XCTAssertGreaterThan(size.height, 0)
        }
    }

    private func measureControls(
        containerWidth: CGFloat, isStopping: Bool = false,
        fontSize: CGFloat = 14
    ) async throws -> CGSize {
        let measurement = HeaderMeasurement()
        let root = HStack {
            Text(String(repeating: "很长的团队介绍", count: 60)).lineLimit(1).layoutPriority(1)
            AgentTeamRunControls(isStopping: isStopping, onStop: {})
            .onGeometryChange(for: CGSize.self, of: { $0.size }) { measurement.size = $0 }
        }
        .font(.system(size: fontSize))
        .environment(\.interfaceFontScale, fontSize / 14)
        .frame(width: containerWidth)
        try await render(root, width: containerWidth)
        return try XCTUnwrap(measurement.size)
    }

    private func measureHeader(width: CGFloat) async throws -> CGSize {
        let measurement = HeaderMeasurement()
        let root = header(isRunning: true)
            .frame(width: width)
            .fixedSize(horizontal: false, vertical: true)
            .onGeometryChange(for: CGSize.self, of: { $0.size }) { measurement.size = $0 }
        try await render(root, width: width)
        return try XCTUnwrap(measurement.size)
    }

    private func header(
        isRunning: Bool,
        isStopping: Bool = false
    ) -> some View {
        AgentTeamHeader(
            name: String(repeating: "很长的群聊名称", count: 30),
            isRunning: isRunning, isStopping: isStopping, onStop: {}
        )
    }

    private func render(_ root: some View, width: CGFloat) async throws {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: width, height: 180),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let hosting = NSHostingView(rootView: root.frame(maxHeight: .infinity, alignment: .top))
        window.contentView = hosting
        for _ in 0..<3 {
            hosting.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(20))
        }
    }
}

@MainActor
private final class HeaderMeasurement {
    var size: CGSize?
}
