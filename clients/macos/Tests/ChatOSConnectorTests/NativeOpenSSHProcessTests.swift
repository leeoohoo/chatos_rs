@testable import ChatOSConnector
import Foundation
import XCTest

final class NativeOpenSSHProcessTests: XCTestCase {
    private func run(
        _ command: String, input: Data? = nil, timeout: TimeInterval = 0.5,
        limit: Int = 64 * 1_024
    ) throws -> CapturedProcessResult {
        try NativeOpenSSHClient.run(
            executable: "/bin/sh", arguments: ["-c", command],
            environment: ["PATH": "/usr/bin:/bin"], input: input, timeout: timeout,
            maximumCapturedBytes: limit, controller: NativeOpenSSHProcessController()
        )
    }

    func testExitedClientDoesNotWaitForInheritedOutputDescriptors() throws {
        // A multiplexing master can outlive the foreground command while retaining stderr.
        for redirection in [">/dev/null", "2>/dev/null", ""] {
            let start = ContinuousClock.now
            let result = try run("sleep 3 \(redirection) & printf done; printf warning >&2; exit 17")
            XCTAssertLessThan(start.duration(to: .now), .seconds(1.5))
            XCTAssertEqual(result.exitCode, 17)
            XCTAssertFalse(result.timedOut)
            XCTAssertEqual(result.stdout, Data("done".utf8))
            XCTAssertEqual(result.stderr, Data("warning".utf8))
        }
    }

    func testTimeoutStillReturnsWhenDetachedWriterKeepsStderrOpen() throws {
        let start = ContinuousClock.now
        let result = try run("""
            /usr/bin/perl -MPOSIX -e 'POSIX::setsid(); close STDOUT; sleep 3' &
            printf partial >&2; exec sleep 5
            """)
        XCTAssertLessThan(start.duration(to: .now), .seconds(1.5))
        XCTAssertTrue(result.timedOut)
        XCTAssertEqual(result.stderr, Data("partial".utf8))
    }

    func testInputThatIsNeverConsumedSharesTheCommandTimeout() throws {
        let start = ContinuousClock.now
        let result = try run("exec sleep 3", input: Data(repeating: 65, count: 512 * 1_024))
        XCTAssertLessThan(start.duration(to: .now), .seconds(1.5))
        XCTAssertTrue(result.timedOut)
    }

    func testFullDuplexCapturePreservesTailAndTruncatesOnlyAtLimit() throws {
        let bytes = Data((0..<262_144).map { UInt8(truncatingIfNeeded: $0) })
        let full = try run("cat; printf tail >&2", input: bytes, timeout: 5, limit: bytes.count)
        XCTAssertEqual(full.stdout, bytes)
        XCTAssertEqual(full.stderr, Data("tail".utf8))
        XCTAssertFalse(full.outputDiscarded)
        XCTAssertFalse(full.timedOut)
        let bounded = try run("cat >&2; printf ok", input: bytes, timeout: 5, limit: 77)
        XCTAssertEqual(bounded.stdout, Data("ok".utf8))
        XCTAssertEqual(bounded.stderr, bytes.prefix(77))
        XCTAssertTrue(bounded.outputDiscarded)
        XCTAssertFalse(bounded.timedOut)
    }
}
