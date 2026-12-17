import AppKit
import AVFoundation
import ChatOSCore
import ChatOSMediaWorkerClient
import CoreVideo
import Darwin
import Foundation
import XCTest
@testable import ChatOSApp

extension MediaWorkerProcessClientTests {
    func testFailedWorkerDoesNotDelayIndependentWorker() async throws {
        guard let path = ProcessInfo.processInfo.environment["CHATOS_TEST_MEDIA_WORKER_PATH"],
              !path.isEmpty else {
            throw XCTSkip("Set CHATOS_TEST_MEDIA_WORKER_PATH to run worker isolation integration.")
        }
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("source.png")
        let failedDestination = root.appendingPathComponent("failed.png")
        let healthyDestination = root.appendingPathComponent("healthy.png")
        let failingWorker = root.appendingPathComponent("failing-worker.sh")
        let bitmap = try XCTUnwrap(NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: 8,
            pixelsHigh: 8,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ))
        try XCTUnwrap(bitmap.representation(using: .png, properties: [:])).write(to: source)
        XCTAssertTrue(FileManager.default.createFile(atPath: failedDestination.path, contents: nil))
        XCTAssertTrue(FileManager.default.createFile(atPath: healthyDestination.path, contents: nil))
        try Data("#!/bin/sh\nexit 1\n".utf8).write(to: failingWorker)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o700],
            ofItemAtPath: failingWorker.path
        )

        do {
            _ = try await MediaWorkerProcessClient(
                executableURL: failingWorker,
                timeout: 1
            ).normalizePNG(
                sourceURL: source,
                destinationURL: failedDestination,
                ownerUserID: "failed-worker-test",
                maximumSourceBytes: 1_024 * 1_024,
                maximumSourcePixelCount: 1_024,
                maximumOutputPixelSize: 32,
                maximumOutputBytes: 1_024 * 1_024
            )
            XCTFail("Failing worker unexpectedly returned an image")
        } catch {
            // The independent follow-up must not inherit this failure.
        }

        let started = ContinuousClock.now
        _ = try await MediaWorkerProcessClient(
            executableURL: URL(fileURLWithPath: path),
            timeout: 10
        ).normalizePNG(
            sourceURL: source,
            destinationURL: healthyDestination,
            ownerUserID: "healthy-worker-test",
            maximumSourceBytes: 1_024 * 1_024,
            maximumSourcePixelCount: 1_024,
            maximumOutputPixelSize: 32,
            maximumOutputBytes: 1_024 * 1_024
        )
        XCTAssertLessThan(started.duration(to: .now), .milliseconds(900))
    }

    func testCancellationTerminatesUnresponsiveWorker() async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("source.png")
        let destination = root.appendingPathComponent("destination.png")
        let script = root.appendingPathComponent("hanging-worker.sh")
        let marker = root.appendingPathComponent("worker.pid")
        try Data("image".utf8).write(to: source)
        XCTAssertTrue(FileManager.default.createFile(atPath: destination.path, contents: nil))
        let scriptBody = "#!/bin/sh\nprintf '%s' \"$$\" > '\(marker.path)'\nexec /bin/sleep 60\n"
        try Data(scriptBody.utf8).write(to: script)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o700],
            ofItemAtPath: script.path
        )

        let task = Task {
            try await MediaWorkerProcessClient(executableURL: script, timeout: 30).normalizePNG(
                sourceURL: source,
                destinationURL: destination,
                ownerUserID: "process-client-test",
                maximumSourceBytes: 1_024,
                maximumSourcePixelCount: 1_024,
                maximumOutputPixelSize: 32,
                maximumOutputBytes: 1_024
            )
        }
        for _ in 0..<1_000 where !FileManager.default.fileExists(atPath: marker.path) {
            try await Task.sleep(for: .milliseconds(5))
        }
        guard FileManager.default.fileExists(atPath: marker.path) else {
            task.cancel()
            _ = try? await task.value
            return XCTFail("Media worker did not launch before the test deadline")
        }
        let processID = try XCTUnwrap(Int32(
            XCTUnwrap(String(contentsOf: marker, encoding: .utf8))
        ))
        task.cancel()
        do {
            _ = try await task.value
            XCTFail("Cancelled media worker unexpectedly succeeded")
        } catch is CancellationError {
            // Expected.
        } catch {
            XCTFail("Unexpected cancellation error: \(error)")
        }
        for _ in 0..<200 {
            if kill(processID, 0) == -1, errno == ESRCH { return }
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTFail("Cancelled media worker process remained alive")
    }

    func testTimeoutTerminatesUnresponsiveWorker() async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("source.png")
        let destination = root.appendingPathComponent("destination.png")
        let script = root.appendingPathComponent("timeout-worker.sh")
        try Data("image".utf8).write(to: source)
        XCTAssertTrue(FileManager.default.createFile(atPath: destination.path, contents: nil))
        try Data("#!/bin/sh\nexec /bin/sleep 60\n".utf8).write(to: script)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o700],
            ofItemAtPath: script.path
        )

        do {
            _ = try await MediaWorkerProcessClient(
                executableURL: script,
                timeout: 0.2
            ).normalizePNG(
                sourceURL: source,
                destinationURL: destination,
                ownerUserID: "process-client-test",
                maximumSourceBytes: 1_024,
                maximumSourcePixelCount: 1_024,
                maximumOutputPixelSize: 32,
                maximumOutputBytes: 1_024
            )
            XCTFail("Timed-out media worker unexpectedly succeeded")
        } catch MediaWorkerProcessClientError.timedOut {
            // The timeout branch owns process termination and waits for pipe EOF.
        }
    }

    func testWorkerExitsWhenDirectParentIsKilledEvenIfInputRemainsOpen() async throws {
        guard let workerPath = ProcessInfo.processInfo.environment["CHATOS_TEST_MEDIA_WORKER_PATH"],
              !workerPath.isEmpty else {
            throw XCTSkip("Set CHATOS_TEST_MEDIA_WORKER_PATH to run parent-death integration.")
        }
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let script = root.appendingPathComponent("parent-probe.sh")
        let fifo = root.appendingPathComponent("worker.stdin")
        let workerMarker = root.appendingPathComponent("worker.pid")
        let keeperMarker = root.appendingPathComponent("keeper.pid")
        let scriptBody = """
        #!/bin/sh
        /usr/bin/mkfifo '\(fifo.path)'
        ( /bin/sleep 60 ) > '\(fifo.path)' &
        keeper=$!
        '\(workerPath.replacingOccurrences(of: "'", with: "'\\''"))' --parent-pid "$$" < '\(fifo.path)' > /dev/null 2> /dev/null &
        worker=$!
        printf '%s' "$worker" > '\(workerMarker.path)'
        printf '%s' "$keeper" > '\(keeperMarker.path)'
        wait "$worker"
        """
        try Data(scriptBody.utf8).write(to: script)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o700],
            ofItemAtPath: script.path
        )
        let parent = Process()
        parent.executableURL = script
        parent.standardInput = FileHandle.nullDevice
        parent.standardOutput = FileHandle.nullDevice
        parent.standardError = FileHandle.nullDevice
        try parent.run()
        var workerProcessID: Int32?
        var keeperProcessID: Int32?
        for _ in 0..<200 {
            if let worker = try? String(contentsOf: workerMarker, encoding: .utf8),
               let keeper = try? String(contentsOf: keeperMarker, encoding: .utf8),
               let parsedWorker = Int32(worker),
               let parsedKeeper = Int32(keeper) {
                workerProcessID = parsedWorker
                keeperProcessID = parsedKeeper
                break
            }
            try await Task.sleep(for: .milliseconds(5))
        }
        let worker = try XCTUnwrap(workerProcessID)
        let keeper = try XCTUnwrap(keeperProcessID)
        defer {
            _ = kill(worker, SIGKILL)
            _ = kill(keeper, SIGKILL)
            if parent.isRunning { _ = kill(parent.processIdentifier, SIGKILL) }
        }

        _ = kill(parent.processIdentifier, SIGKILL)
        for _ in 0..<200 {
            if kill(worker, 0) == -1, errno == ESRCH { return }
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTFail("Media worker survived its direct parent's death")
    }
}
