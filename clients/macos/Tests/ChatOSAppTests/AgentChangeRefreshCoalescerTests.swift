@testable import ChatOSApp
import XCTest

@MainActor
final class AgentChangeRefreshCoalescerTests: XCTestCase {
    func testImmediateClaimRefreshCombinesTrailingSignalsAndResetsAfterIdle() async throws {
        var reads = 0
        let coalescer = AgentChangeRefreshCoalescer(delay: .milliseconds(100), immediate: true) { reads += 1 }
        defer { coalescer.cancel() }
        coalescer.signal()
        for _ in 0..<100 where reads == 0 { await Task.yield() }
        XCTAssertEqual(reads, 1)
        for _ in 0..<20 { coalescer.signal() }
        try await Task.sleep(for: .milliseconds(270))
        XCTAssertEqual(reads, 2)
        coalescer.signal()
        for _ in 0..<100 where reads == 2 { await Task.yield() }
        XCTAssertEqual(reads, 3)
    }

    func testCancelledLoopCannotClearReplacementDuringDebounce() async throws {
        var count = 0
        let coalescer = AgentChangeRefreshCoalescer(delay: .milliseconds(80)) { count += 1 }
        coalescer.signal()
        coalescer.cancel()
        coalescer.signal()
        try await Task.sleep(for: .milliseconds(20))
        coalescer.signal()
        try await Task.sleep(for: .milliseconds(180))
        XCTAssertEqual(count, 1)
        coalescer.cancel()
    }

    func testBurstSignalsProduceOneRefresh() async throws {
        var refreshCount = 0
        let coalescer = AgentChangeRefreshCoalescer(delay: .milliseconds(10)) {
            refreshCount += 1
        }

        for _ in 0..<500 {
            coalescer.signal()
        }
        try await Task.sleep(for: .milliseconds(80))

        XCTAssertEqual(refreshCount, 1)
        coalescer.cancel()
    }

    func testChangeDuringRefreshSchedulesOneFollowUp() async throws {
        let firstRefreshStarted = expectation(description: "first refresh started")
        let followUpRefreshFinished = expectation(description: "follow-up refresh finished")
        var refreshCount = 0
        let coalescer = AgentChangeRefreshCoalescer(delay: .milliseconds(10)) {
            refreshCount += 1
            if refreshCount == 1 {
                firstRefreshStarted.fulfill()
                try? await Task.sleep(for: .milliseconds(40))
            } else if refreshCount == 2 {
                followUpRefreshFinished.fulfill()
            }
        }

        coalescer.signal()
        await fulfillment(of: [firstRefreshStarted], timeout: 1)
        coalescer.signal()
        await fulfillment(of: [followUpRefreshFinished], timeout: 3)

        XCTAssertEqual(refreshCount, 2)
        coalescer.cancel()
    }
}
