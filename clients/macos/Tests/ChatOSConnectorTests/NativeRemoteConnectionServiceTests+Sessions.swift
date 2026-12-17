@testable import ChatOSConnector
import ChatOSCore
import Darwin
import Dispatch
import Foundation
import XCTest

extension NativeRemoteConnectionServiceTests {
    func testFailedDownloadedFileCommitPreservesExistingDestination() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("chatos-download-failure-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let destination = root.appendingPathComponent("result.bin")
        let missingTemporary = root.appendingPathComponent(".missing.tmp")
        try Data("keep-me".utf8).write(to: destination)

        XCTAssertThrowsError(
            try NativeOpenSSHClient.commitDownloadedFile(
                temporaryURL: missingTemporary,
                destinationURL: destination,
                overwrite: true
            )
        )
        XCTAssertEqual(try Data(contentsOf: destination), Data("keep-me".utf8))
    }

    func testDownloadedFileCommitRejectsStagingOutsideDestinationDirectory() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("chatos-download-cross-directory-\(UUID().uuidString)", isDirectory: true)
        let staging = root.appendingPathComponent("staging", isDirectory: true)
        let destinationDirectory = root.appendingPathComponent("destination", isDirectory: true)
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(
            at: destinationDirectory,
            withIntermediateDirectories: true
        )
        defer { try? FileManager.default.removeItem(at: root) }
        let temporary = staging.appendingPathComponent(".transfer.tmp")
        let destination = destinationDirectory.appendingPathComponent("result.bin")
        try Data("complete-new".utf8).write(to: temporary)
        try Data("keep-me".utf8).write(to: destination)

        XCTAssertThrowsError(
            try NativeOpenSSHClient.commitDownloadedFile(
                temporaryURL: temporary,
                destinationURL: destination,
                overwrite: true
            )
        )

        XCTAssertEqual(try Data(contentsOf: destination), Data("keep-me".utf8))
        XCTAssertEqual(try Data(contentsOf: temporary), Data("complete-new".utf8))
    }

    func testRemoteTerminalOutputKeepsVisibleTextAndUpdatesWorkingDirectory() {
        let marker = "__CHATOS_REMOTE_CWD_TEST__"
        let parsed = NativeRemoteConnectionService.parseTerminalOutput(
            "first line\nsecond line\n\(marker)/srv/project\n",
            marker: marker,
            fallbackDirectory: "/root"
        )

        XCTAssertEqual(parsed.output, "first line\nsecond line")
        XCTAssertEqual(parsed.workingDirectory, "/srv/project")
    }

    func testInteractiveRemoteTerminalUsesTTYAndCleansCredentialRuntime() throws {
        let session = try NativeRemoteTerminalSession(
            connectionID: "connection-1",
            draft: Self.passwordDraft
        )
        let runtimeDirectory = session.runtimeDirectoryURL

        XCTAssertTrue(FileManager.default.fileExists(atPath: runtimeDirectory.path))
        XCTAssertEqual(Array(session.launchArguments.prefix(2)), ["-tt", "-F"])
        XCTAssertTrue(session.launchArguments.contains("chatos-target"))
        XCTAssertFalse(session.launchArguments.joined().contains("local-secret"))
        XCTAssertTrue(
            session.launchArguments.last?.contains("cd -- '/srv/app'") == true
        )
        let configPath = try XCTUnwrap(
            session.launchArguments.dropFirst().first { $0.hasSuffix("/ssh_config") }
        )
        let config = try String(contentsOfFile: configPath, encoding: .utf8)
        XCTAssertTrue(config.contains("ControlMaster auto"))
        XCTAssertTrue(config.contains("ControlPersist 120"))
        XCTAssertTrue(config.contains("ControlPath \"/tmp/chatos-ssh-"))

        session.close()
        session.close()

        XCTAssertFalse(FileManager.default.fileExists(atPath: runtimeDirectory.path))
    }

    func testSubmittedOneTimeCodeIsNotConsumedByAProbeConnection() async throws {
        let upstream = RemoteConnectionUpstreamStub()
        let tester = RemoteConnectionTesterSpy()
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("chatos-remote-otp-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let service = NativeRemoteConnectionService(
            upstream: upstream,
            tester: tester,
            credentialStore: NativeRemoteConnectionCredentialStore(
                secretStore: NativeConnectorSecretStore(rootURL: root)
            )
        )
        let connection = try await service.createConnection(Self.passwordDraft)

        let session = try await service.makeRemoteTerminalSession(
            connectionID: connection.id,
            verificationCode: "123456"
        )
        session.close()

        let requestCount = await tester.requestCount()
        XCTAssertEqual(requestCount, 0)
        try await service.deleteConnection(id: connection.id)
    }

    func testExplicitSSHFixturePreservesPermissionsAndReclaimsStaleStaging() async throws {
        let draft = try Self.explicitSSHFixtureDraft()
        let client = NativeOpenSSHClient()
        let identifier = UUID().uuidString.lowercased()
        let remoteDirectory = "/tmp/chatos-ssh-integration-\(identifier)"
        let staleName = ".chatos-upload-\(UUID().uuidString.lowercased()).tmp"
        let localRoot = FileManager.default.temporaryDirectory.appendingPathComponent(
            "chatos-ssh-integration-\(identifier)",
            isDirectory: true
        )
        try FileManager.default.createDirectory(at: localRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: localRoot) }
        let upload = localRoot.appendingPathComponent("result.bin")
        let download = localRoot.appendingPathComponent("download.bin")
        let payload = Data("complete-new".utf8)
        try payload.write(to: upload)

        try await client.prepareAuthenticatedConnection(
            draft: draft,
            verificationCode: ""
        )
        do {
            let setup = try await client.runCommand(
                draft: draft,
                command: "umask 077; mkdir -- '\(remoteDirectory)'; "
                    + "printf old > '\(remoteDirectory)/result.bin'; "
                    + "chmod 640 '\(remoteDirectory)/result.bin'; "
                    + "printf stale > '\(remoteDirectory)/\(staleName)'; "
                    + "touch -t 202001010000 '\(remoteDirectory)/\(staleName)'",
                timeoutSeconds: 20,
                maximumOutputCharacters: 4_096
            )
            XCTAssertEqual(setup.exitCode, 0, setup.stderr)

            try await client.uploadFile(
                draft: draft,
                localURL: upload,
                remotePath: remoteDirectory + "/result.bin",
                overwrite: true
            )
            let verification = try await client.runCommand(
                draft: draft,
                command: "cat '\(remoteDirectory)/result.bin'; printf '\\n'; "
                    + "(stat -c '%a' '\(remoteDirectory)/result.bin' 2>/dev/null "
                    + "|| stat -f '%Lp' '\(remoteDirectory)/result.bin'); "
                    + "test ! -e '\(remoteDirectory)/\(staleName)'",
                timeoutSeconds: 20,
                maximumOutputCharacters: 4_096
            )
            XCTAssertEqual(verification.exitCode, 0, verification.stderr)
            XCTAssertEqual(
                verification.stdout.trimmingCharacters(in: .whitespacesAndNewlines),
                "complete-new\n640"
            )

            try await client.downloadFile(
                draft: draft,
                remotePath: remoteDirectory + "/result.bin",
                localURL: download,
                overwrite: false
            )
            XCTAssertEqual(try Data(contentsOf: download), payload)
        } catch {
            _ = try? await client.runCommand(
                draft: draft,
                command: "rm -rf -- '\(remoteDirectory)'",
                timeoutSeconds: 20,
                maximumOutputCharacters: 4_096
            )
            throw error
        }
        let cleanup = try await client.runCommand(
            draft: draft,
            command: "rm -rf -- '\(remoteDirectory)'",
            timeoutSeconds: 20,
            maximumOutputCharacters: 4_096
        )
        XCTAssertEqual(cleanup.exitCode, 0, cleanup.stderr)
    }

    func testExplicitSSHFixtureCancellationAfterCommitRequiresReconciliation() async throws {
        let draft = try Self.explicitSSHFixtureDraft()
        let client = NativeOpenSSHClient(remoteCommitAcknowledgementDelaySeconds: 5)
        let verifier = NativeOpenSSHClient()
        let identifier = UUID().uuidString.lowercased()
        let remoteDirectory = "/tmp/chatos-ssh-uncertain-\(identifier)"
        let remotePath = remoteDirectory + "/result.bin"
        let localRoot = FileManager.default.temporaryDirectory.appendingPathComponent(
            "chatos-ssh-uncertain-\(identifier)",
            isDirectory: true
        )
        try FileManager.default.createDirectory(at: localRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: localRoot) }
        let upload = localRoot.appendingPathComponent("result.bin")
        try Data("committed-before-ack".utf8).write(to: upload)

        try await client.prepareAuthenticatedConnection(draft: draft, verificationCode: "")
        let setup = try await verifier.runCommand(
            draft: draft,
            command: "mkdir -- '\(remoteDirectory)'",
            timeoutSeconds: 20,
            maximumOutputCharacters: 4_096
        )
        XCTAssertEqual(setup.exitCode, 0, setup.stderr)
        let uploadTask = Task {
            try await client.uploadFile(
                draft: draft,
                localURL: upload,
                remotePath: remotePath,
                overwrite: true
            )
        }
        var observedCommittedTarget = false
        for _ in 0..<100 {
            let observation = try await verifier.runCommand(
                draft: draft,
                command: "test -f '\(remotePath)'",
                timeoutSeconds: 5,
                maximumOutputCharacters: 4_096
            )
            if observation.exitCode == 0 {
                observedCommittedTarget = true
                break
            }
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertTrue(observedCommittedTarget)
        uploadTask.cancel()
        do {
            try await uploadTask.value
            XCTFail("丢失提交确认的上传不能报告普通成功")
        } catch let failure as RemoteFileMutationFailure {
            XCTAssertTrue(
                failure.requiresReconciliation,
                "expected reconciliation-required failure, received \(failure)"
            )
        } catch {
            XCTFail("应返回待对账结果，而不是 \(error)")
        }
        let verification = try await verifier.runCommand(
            draft: draft,
            command: "cat '\(remotePath)'",
            timeoutSeconds: 20,
            maximumOutputCharacters: 4_096
        )
        XCTAssertEqual(verification.exitCode, 0, verification.stderr)
        XCTAssertEqual(verification.stdout, "committed-before-ack")
        _ = try await verifier.runCommand(
            draft: draft,
            command: "rm -rf -- '\(remoteDirectory)'",
            timeoutSeconds: 20,
            maximumOutputCharacters: 4_096
        )
    }

    func testExplicitSSHFixtureDisconnectAfterCommitRequiresReconciliation() async throws {
        let draft = try Self.explicitSSHFixtureDraft()
        let container = try Self.explicitSSHFixtureContainerName()
        let client = NativeOpenSSHClient(remoteCommitAcknowledgementDelaySeconds: 30)
        let verifier = NativeOpenSSHClient()
        let identifier = UUID().uuidString.lowercased()
        let remoteDirectory = "/tmp/chatos-ssh-disconnect-\(identifier)"
        let remotePath = remoteDirectory + "/result.bin"
        let localRoot = FileManager.default.temporaryDirectory.appendingPathComponent(
            "chatos-ssh-disconnect-\(identifier)",
            isDirectory: true
        )
        try FileManager.default.createDirectory(at: localRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: localRoot) }
        let upload = localRoot.appendingPathComponent("result.bin")
        try Data("committed-before-disconnect".utf8).write(to: upload)

        try await client.prepareAuthenticatedConnection(draft: draft, verificationCode: "")
        let setup = try await verifier.runCommand(
            draft: draft,
            command: "mkdir -- '\(remoteDirectory)'",
            timeoutSeconds: 20,
            maximumOutputCharacters: 4_096
        )
        XCTAssertEqual(setup.exitCode, 0, setup.stderr)
        let uploadTask = Task {
            try await client.uploadFile(
                draft: draft,
                localURL: upload,
                remotePath: remotePath,
                overwrite: true
            )
        }
        var observedCommittedTarget = false
        for _ in 0..<100 {
            let observation = try await verifier.runCommand(
                draft: draft,
                command: "test -f '\(remotePath)'",
                timeoutSeconds: 5,
                maximumOutputCharacters: 4_096
            )
            if observation.exitCode == 0 {
                observedCommittedTarget = true
                break
            }
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertTrue(observedCommittedTarget)

        var fixtureWasStopped = false
        defer {
            if fixtureWasStopped {
                _ = try? Self.runDockerFixtureCommand(["start", container])
            }
        }
        try Self.runDockerFixtureCommand(["stop", "--time", "0", container])
        fixtureWasStopped = true
        do {
            try await uploadTask.value
            XCTFail("链路在提交确认前断开不能报告普通成功")
        } catch let failure as RemoteFileMutationFailure {
            XCTAssertTrue(
                failure.requiresReconciliation,
                "expected reconciliation-required failure, received \(failure)"
            )
        } catch {
            XCTFail("应返回待对账结果，而不是 \(error)")
        }

        try Self.runDockerFixtureCommand(["start", container])
        fixtureWasStopped = false
        var verification: NativeRemoteCommandResult?
        for _ in 0..<100 {
            if let result = try? await verifier.runCommand(
                draft: draft,
                command: "cat '\(remotePath)'",
                timeoutSeconds: 5,
                maximumOutputCharacters: 4_096
            ), result.exitCode == 0 {
                verification = result
                break
            }
            try await Task.sleep(for: .milliseconds(100))
        }
        let committed = try XCTUnwrap(verification)
        XCTAssertEqual(committed.stdout, "committed-before-disconnect")
        _ = try await verifier.runCommand(
            draft: draft,
            command: "rm -rf -- '\(remoteDirectory)'",
            timeoutSeconds: 20,
            maximumOutputCharacters: 4_096
        )
    }
}
