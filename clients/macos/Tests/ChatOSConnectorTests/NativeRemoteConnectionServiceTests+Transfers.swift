@testable import ChatOSConnector
import ChatOSCore
import Darwin
import Dispatch
import Foundation
import XCTest

extension NativeRemoteConnectionServiceTests {
    func testSSHDiagnosticReadsOnlyBoundedTail() throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("chatos-ssh-log-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: url) }
        let prefix = Data(repeating: UInt8(ascii: "a"), count: 2 * 1_024 * 1_024)
        let marker = Data("AUTHENTICATED-TAIL".utf8)
        try (prefix + marker).write(to: url)

        let text = NativeSSHConnectionTester.readBoundedText(
            from: url,
            maxBytes: NativeSSHConnectionTester.diagnosticLogByteLimit
        )

        XCTAssertLessThanOrEqual(text.utf8.count, NativeSSHConnectionTester.diagnosticLogByteLimit)
        XCTAssertTrue(text.hasSuffix("AUTHENTICATED-TAIL"))
        XCTAssertFalse(text.hasPrefix(String(repeating: "a", count: 1_100_000)))
    }

    func testConnectionTestAcceptsOpenSSHAuthenticationBeforeBastionSessionExits() {
        var draft = Self.passwordDraft
        draft.host = "mwpxljyjsn-public.bastionhost.aliyuncs.com"
        draft.port = 60_022
        let diagnosticLog = """
        debug1: Authentication succeeded (keyboard-interactive).
        Authenticated to mwpxljyjsn-public.bastionhost.aliyuncs.com ([10.0.0.8]:60022) using "keyboard-interactive".
        debug1: Entering interactive session.
        """

        XCTAssertTrue(
            NativeSSHConnectionTester.diagnosticShowsAuthenticatedTarget(
                diagnosticLog,
                draft: draft
            )
        )
    }

    func testConnectionTestDoesNotMistakeJumpHostAuthenticationForTarget() {
        var draft = Self.passwordDraft
        draft.host = "target.example.com"
        draft.port = 22
        draft.jumpEnabled = true
        draft.jumpHost = "jump.example.com"
        let diagnosticLog = """
        Authenticated to jump.example.com ([10.0.0.7]:22) using "publickey".
        """

        XCTAssertFalse(
            NativeSSHConnectionTester.diagnosticShowsAuthenticatedTarget(
                diagnosticLog,
                draft: draft
            )
        )
    }

    func testPersistentSSHControlPathFitsMacOSUnixSocketLimit() throws {
        let path = try NativeOpenSSHClient.persistentControlPath(for: Self.passwordDraft).path

        XCTAssertTrue(path.hasPrefix("/tmp/chatos-ssh-"))
        XCTAssertLessThan(path.utf8.count + 16, 104)
    }

    func testRemoteParentKeepsRootedTransferInRootDirectory() {
        XCTAssertEqual(NativeOpenSSHClient.remoteParent("/result.bin"), "/")
        XCTAssertEqual(NativeOpenSSHClient.remoteParent("/srv/result.bin"), "/srv")
        XCTAssertEqual(NativeOpenSSHClient.remoteParent("result.bin"), ".")
        XCTAssertEqual(NativeOpenSSHClient.remoteParent("build/result.bin"), "build")
    }

    func testRemoteTransferCleanupScriptRemovesOnlyCanonicalStaleSingleLinkFiles() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(
            "chatos-remote-orphans-\(UUID().uuidString)",
            isDirectory: true
        )
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let prefix = ".chatos-upload-"
        let stale = root.appendingPathComponent(
            prefix + UUID().uuidString.lowercased() + ".tmp"
        )
        let fresh = root.appendingPathComponent(
            prefix + UUID().uuidString.lowercased() + ".tmp"
        )
        let malformed = root.appendingPathComponent(prefix + "not-a-uuid.tmp")
        let uppercase = root.appendingPathComponent(
            prefix + UUID().uuidString.uppercased() + ".tmp"
        )
        let hardLinkSource = root.appendingPathComponent("hard-link-source")
        let hardLink = root.appendingPathComponent(
            prefix + UUID().uuidString.lowercased() + ".tmp"
        )
        let symlinkSource = root.appendingPathComponent("symlink-source")
        let symlink = root.appendingPathComponent(
            prefix + UUID().uuidString.lowercased() + ".tmp"
        )
        for url in [stale, fresh, malformed, uppercase, hardLinkSource, symlinkSource] {
            try Data("temporary".utf8).write(to: url)
        }
        try FileManager.default.linkItem(at: hardLinkSource, to: hardLink)
        try FileManager.default.createSymbolicLink(at: symlink, withDestinationURL: symlinkSource)
        let old = Date(timeIntervalSinceNow: -(25 * 60 * 60))
        for url in [stale, malformed, uppercase, hardLink] {
            try FileManager.default.setAttributes(
                [.modificationDate: old],
                ofItemAtPath: url.path
            )
        }

        let result = try NativeOpenSSHClient.run(
            executable: "/bin/sh",
            arguments: [
                "-c",
                NativeOpenSSHClient.remoteTransferCleanupScript(for: root.path),
            ],
            environment: ProcessInfo.processInfo.environment,
            input: nil,
            timeout: 5,
            maximumCapturedBytes: 64 * 1_024,
            controller: NativeOpenSSHProcessController()
        )

        XCTAssertEqual(result.exitCode, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: stale.path))
        for preserved in [fresh, malformed, uppercase, hardLink, symlink] {
            XCTAssertTrue(
                FileManager.default.fileExists(atPath: preserved.path),
                "Unexpectedly removed \(preserved.lastPathComponent)"
            )
        }
    }

    func testRemoteTransferCleanupScriptAcceptsNoMatchesUnderZsh() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(
            "chatos-remote-empty-orphans-\(UUID().uuidString)",
            isDirectory: true
        )
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let result = try NativeOpenSSHClient.run(
            executable: "/bin/zsh",
            arguments: [
                "-c",
                NativeOpenSSHClient.remoteTransferCleanupScript(for: root.path),
            ],
            environment: ProcessInfo.processInfo.environment,
            input: nil,
            timeout: 5,
            maximumCapturedBytes: 64 * 1_024,
            controller: NativeOpenSSHProcessController()
        )

        XCTAssertEqual(result.exitCode, 0, String(decoding: result.stderr, as: UTF8.self))
    }

    func testOpenSSHBlockingWorkUsesConcurrentLanes() async throws {
        let firstStarted = expectation(description: "first blocking operation started")
        let secondStarted = expectation(description: "second blocking operation started")
        let releaseFirst = DispatchSemaphore(value: 0)
        let first = Task {
            try await NativeOpenSSHClient.performBlockingWork { _ in
                firstStarted.fulfill()
                return releaseFirst.wait(timeout: .now() + 5) == .success
            }
        }

        await fulfillment(of: [firstStarted], timeout: 2)
        let second = Task {
            try await NativeOpenSSHClient.performBlockingWork { _ in
                secondStarted.fulfill()
                return 2
            }
        }

        await fulfillment(of: [secondStarted], timeout: 2)
        releaseFirst.signal()
        let firstResult = try await first.value
        let secondResult = try await second.value
        XCTAssertTrue(firstResult, "独立 SSH 操作不应被另一个阻塞生命周期串行化")
        XCTAssertEqual(secondResult, 2)
    }

    func testCancellingOpenSSHBlockingWorkTerminatesOnlyItsRegisteredProcessGroup() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(
            "chatos-ssh-cancel-\(UUID().uuidString)",
            isDirectory: true
        )
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let childPIDURL = root.appendingPathComponent("child.pid")
        let unrelated = Process()
        unrelated.executableURL = URL(fileURLWithPath: "/bin/sleep")
        unrelated.arguments = ["30"]
        try unrelated.run()
        defer {
            if unrelated.isRunning { unrelated.terminate() }
            unrelated.waitUntilExit()
        }
        let task = Task {
            try await NativeOpenSSHClient.performBlockingWork { controller in
                try NativeOpenSSHClient.run(
                    executable: "/bin/sh",
                    arguments: [
                        "-c",
                        "sleep 30 & child=$!; printf '%s' \"$child\" > \(childPIDURL.path); wait",
                    ],
                    environment: ProcessInfo.processInfo.environment,
                    input: nil,
                    timeout: 30,
                    maximumCapturedBytes: 64 * 1_024,
                    controller: controller
                )
            }
        }

        for _ in 0..<200 where !FileManager.default.fileExists(atPath: childPIDURL.path) {
            try await Task.sleep(for: .milliseconds(10))
        }
        let childPID = try XCTUnwrap(pid_t(
            String(contentsOf: childPIDURL, encoding: .utf8)
        ))
        let cancellationStarted = ContinuousClock.now
        task.cancel()
        do {
            _ = try await task.value
            XCTFail("被取消的 SSH blocking work 不应正常返回")
        } catch is CancellationError {
            // Expected: cancellation is mapped after the owned child exits.
        }
        XCTAssertLessThan(
            cancellationStarted.duration(to: .now),
            .seconds(3),
            "取消应终止所属进程组，而不是等待远程操作原始超时"
        )
        for _ in 0..<100 where Darwin.kill(childPID, 0) == 0 {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(Darwin.kill(childPID, 0), -1, "SSH 孙进程不能在取消后残留")
        XCTAssertTrue(unrelated.isRunning, "取消不能影响不属于该操作的进程")
    }

    func testSuspendedOpenSSHProcessGroupResumesWithoutBlockingIndependentWork() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(
            "chatos-ssh-suspend-\(UUID().uuidString)",
            isDirectory: true
        )
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let processGroupURL = root.appendingPathComponent("process-group.pid")
        let suspendedTask = Task {
            try await NativeOpenSSHClient.performBlockingWork { controller in
                try NativeOpenSSHClient.run(
                    executable: "/bin/sh",
                    arguments: [
                        "-c",
                        "printf '%s' \"$$\" > \(processGroupURL.path); "
                            + "kill -STOP \"$$\"; printf resumed",
                    ],
                    environment: ProcessInfo.processInfo.environment,
                    input: nil,
                    timeout: 10,
                    maximumCapturedBytes: 64 * 1_024,
                    controller: controller
                )
            }
        }
        var processGroup: pid_t?
        for _ in 0..<200 {
            if let value = try? String(contentsOf: processGroupURL, encoding: .utf8),
               let parsed = pid_t(value) {
                processGroup = parsed
                break
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        let suspendedProcessGroup = try XCTUnwrap(processGroup)
        defer { _ = Darwin.kill(-suspendedProcessGroup, SIGCONT) }

        let independent = try await NativeOpenSSHClient.performBlockingWork { _ in 7 }
        XCTAssertEqual(independent, 7, "暂停的 SSH 生命周期不能占用其他操作的执行槽")
        XCTAssertEqual(Darwin.kill(-suspendedProcessGroup, SIGCONT), 0)
        let result = try await suspendedTask.value
        XCTAssertEqual(result.exitCode, 0)
        XCTAssertEqual(String(decoding: result.stdout, as: UTF8.self), "resumed")
    }

    func testDownloadedFileCommitAtomicallyReplacesExistingDestination() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("chatos-download-commit-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let destination = root.appendingPathComponent("result.bin")
        let temporary = root.appendingPathComponent(".transfer.tmp")
        try Data("old".utf8).write(to: destination)
        try Data("complete-new".utf8).write(to: temporary)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o640],
            ofItemAtPath: destination.path
        )

        try NativeOpenSSHClient.commitDownloadedFile(
            temporaryURL: temporary,
            destinationURL: destination,
            overwrite: true
        )

        XCTAssertEqual(try Data(contentsOf: destination), Data("complete-new".utf8))
        XCTAssertFalse(FileManager.default.fileExists(atPath: temporary.path))
        let attributes = try FileManager.default.attributesOfItem(atPath: destination.path)
        XCTAssertEqual((attributes[.posixPermissions] as? NSNumber)?.intValue, 0o640)
    }

    func testDownloadedFileCommitWithoutOverwriteRejectsDestinationRace() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("chatos-download-race-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let destination = root.appendingPathComponent("result.bin")
        let temporary = root.appendingPathComponent(".transfer.tmp")
        try Data("racing-writer".utf8).write(to: destination)
        try Data("download".utf8).write(to: temporary)

        XCTAssertThrowsError(
            try NativeOpenSSHClient.commitDownloadedFile(
                temporaryURL: temporary,
                destinationURL: destination,
                overwrite: false
            )
        )
        XCTAssertEqual(try Data(contentsOf: destination), Data("racing-writer".utf8))
        XCTAssertEqual(try Data(contentsOf: temporary), Data("download".utf8))
    }
}
