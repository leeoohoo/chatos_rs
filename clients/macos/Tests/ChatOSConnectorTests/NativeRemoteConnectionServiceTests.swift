@testable import ChatOSConnector
import ChatOSCore
import Darwin
import Dispatch
import Foundation
import XCTest

final class NativeRemoteConnectionServiceTests: XCTestCase {
    func testListingDoesNotMigrateLegacyCredentialsUntilConnectionIsUsed() async throws {
        let upstream = RemoteConnectionUpstreamStub()
        let saved = try await upstream.createConnection(Self.passwordDraft)
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("chatos-remote-lazy-migration-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let legacyURL = root.appendingPathComponent(
            "remote-connection-credentials-v1_\(saved.id)"
        )
        try JSONEncoder().encode(
            NativeRemoteConnectionCredentials(password: "legacy-secret")
        ).write(to: legacyURL)
        let service = NativeRemoteConnectionService(
            upstream: upstream,
            tester: RemoteConnectionTesterSpy(),
            credentialStore: NativeRemoteConnectionCredentialStore(
                secretStore: NativeConnectorSecretStore(rootURL: root)
            )
        )

        let listed = try await service.listConnections()

        XCTAssertEqual(listed.first?.hasPassword, false)
        XCTAssertTrue(FileManager.default.fileExists(atPath: legacyURL.path))
        let resolved = try await service.resolvedDraft(id: saved.id)
        XCTAssertEqual(resolved.password, "legacy-secret")
        XCTAssertFalse(FileManager.default.fileExists(atPath: legacyURL.path))
    }

    func testStoresCredentialsLocallyAndNeverSendsThemToCloud() async throws {
        let upstream = RemoteConnectionUpstreamStub()
        let tester = RemoteConnectionTesterSpy()
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("chatos-remote-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let credentialStore = NativeRemoteConnectionCredentialStore(
            secretStore: NativeConnectorSecretStore(rootURL: root)
        )
        let connectorStateStore = NativeConnectorStateStore(
            stateURL: root.appendingPathComponent("connector-state.json")
        )
        var connectorState = NativeConnectorPersistentState.empty
        connectorState.deviceID = "device-current"
        connectorState.workspaces = [
            LocalConnectorWorkspace(
                id: "workspace-current",
                alias: "Mac",
                absoluteRoot: "/Users/test",
                fingerprint: "workspace-current"
            ),
        ]
        try connectorStateStore.save(connectorState)
        let service = NativeRemoteConnectionService(
            upstream: upstream,
            tester: tester,
            credentialStore: credentialStore,
            connectorStateStore: connectorStateStore
        )

        let created = try await service.createConnection(Self.passwordDraft)
        XCTAssertTrue(created.hasPassword)

        let capturedCreatedDraft = await upstream.lastCreatedDraft()
        let sentDraft = try XCTUnwrap(capturedCreatedDraft)
        XCTAssertNil(sentDraft.password)
        XCTAssertNil(sentDraft.privateKeyPath)
        XCTAssertEqual(
            sentDraft.localConnectorDeviceID,
            "device-current"
        )
        XCTAssertEqual(
            sentDraft.localConnectorWorkspaceID,
            "workspace-current"
        )

        _ = try await service.testSaved(id: created.id, verificationCode: nil)
        let capturedTestDraft = await tester.lastDraft()
        let testedDraft = try XCTUnwrap(capturedTestDraft)
        XCTAssertEqual(testedDraft.password, "local-secret")
        XCTAssertEqual(testedDraft.host, "server.example.com")
        try await service.deleteConnection(id: created.id)
    }

    func testSSHConfigUsesNativeOpenSSHAndProxyJump() throws {
        var draft = Self.passwordDraft
        draft.jumpEnabled = true
        draft.jumpHost = "jump.example.com"
        draft.jumpPort = 2202
        draft.jumpUsername = "jump-user"
        draft.jumpPassword = "jump-secret"

        let config = try NativeSSHConnectionTester.sshConfig(
            for: draft,
            knownHostsPath: "/tmp/chatos-test-known-hosts"
        )

        XCTAssertTrue(config.contains("Host chatos-target"))
        XCTAssertTrue(config.contains("Host chatos-jump"))
        XCTAssertTrue(config.contains("ProxyJump chatos-jump"))
        XCTAssertTrue(config.contains("StrictHostKeyChecking accept-new"))
        XCTAssertTrue(config.contains("UserKnownHostsFile \"/tmp/chatos-test-known-hosts\""))
        XCTAssertTrue(config.contains("GlobalKnownHostsFile /dev/null"))
        XCTAssertFalse(config.contains("local_connector"))
        XCTAssertFalse(config.contains("local-secret"))
        XCTAssertFalse(config.contains("jump-secret"))
    }

    func testResolvedDraftCachesDirectConnectionLookupForConsecutiveTools() async throws {
        let upstream = RemoteConnectionUpstreamStub()
        let saved = try await upstream.createConnection(Self.passwordDraft)
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("chatos-remote-cache-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let service = NativeRemoteConnectionService(
            upstream: upstream,
            tester: RemoteConnectionTesterSpy(),
            credentialStore: NativeRemoteConnectionCredentialStore(
                secretStore: NativeConnectorSecretStore(rootURL: root)
            ),
            connectionCacheTTL: 15
        )

        _ = try await service.resolvedDraft(id: saved.id)
        _ = try await service.resolvedDraft(id: saved.id)

        let getRequests = await upstream.getRequestCount()
        let listRequests = await upstream.listRequestCount()
        XCTAssertEqual(getRequests, 1)
        XCTAssertEqual(listRequests, 0)
    }

    func testDisabledConnectionCacheDoesNotRetainExpiredEntries() async throws {
        let upstream = RemoteConnectionUpstreamStub()
        let saved = try await upstream.createConnection(Self.passwordDraft)
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("chatos-remote-no-cache-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let service = NativeRemoteConnectionService(
            upstream: upstream,
            tester: RemoteConnectionTesterSpy(),
            credentialStore: NativeRemoteConnectionCredentialStore(
                secretStore: NativeConnectorSecretStore(rootURL: root)
            ),
            connectionCacheTTL: 0
        )

        _ = try await service.getConnection(id: saved.id)
        _ = try await service.getConnection(id: saved.id)

        let retained = await service.cachedConnectionCount()
        let getRequests = await upstream.getRequestCount()
        XCTAssertEqual(retained, 0)
        XCTAssertEqual(getRequests, 2)
    }

    func testLegacyRouteMigratesToCurrentConnectorIdentifiers() async throws {
        let upstream = RemoteConnectionUpstreamStub()
        var legacyDraft = Self.passwordDraft
        legacyDraft.localConnectorDeviceID = NativeRemoteConnectionService.nativeDeviceID
        legacyDraft.localConnectorWorkspaceID = NativeRemoteConnectionService.nativeWorkspaceID
        let saved = try await upstream.createConnection(legacyDraft)
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("chatos-remote-route-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let stateStore = NativeConnectorStateStore(
            stateURL: root.appendingPathComponent("connector-state.json")
        )
        var state = NativeConnectorPersistentState.empty
        state.deviceID = "device-current"
        state.workspaces = [
            .init(
                id: "workspace-current",
                alias: "Mac",
                absoluteRoot: "/",
                fingerprint: "workspace-current"
            ),
        ]
        try stateStore.save(state)
        let service = NativeRemoteConnectionService(
            upstream: upstream,
            tester: RemoteConnectionTesterSpy(),
            credentialStore: NativeRemoteConnectionCredentialStore(
                secretStore: NativeConnectorSecretStore(rootURL: root)
            ),
            connectorStateStore: stateStore
        )

        let loaded = try await service.getConnection(id: saved.id)
        let migrated = try XCTUnwrap(loaded)
        let updateRequests = await upstream.updateRequestCount()

        XCTAssertEqual(migrated.localConnectorDeviceID, "device-current")
        XCTAssertEqual(migrated.localConnectorWorkspaceID, "workspace-current")
        XCTAssertEqual(updateRequests, 1)
    }

    func testSSHConfigCanReuseAConnectionWithoutExposingTheControlPath() throws {
        let config = try NativeSSHConnectionTester.sshConfig(
            for: Self.passwordDraft,
            knownHostsPath: "/tmp/chatos-test-known-hosts",
            controlPath: "/tmp/chatos-control-test"
        )

        XCTAssertTrue(config.contains("ControlMaster auto"))
        XCTAssertTrue(config.contains("ControlPersist 120"))
        XCTAssertTrue(config.contains("ControlPath \"/tmp/chatos-control-test\""))
    }

    func testSSHConfigAllowsHumanMFATimeOnTargetWithoutRelaxingJumpTimeout() throws {
        var draft = Self.passwordDraft
        draft.jumpEnabled = true
        draft.jumpHost = "jump.example.com"
        draft.jumpUsername = "jump-user"
        draft.jumpPassword = "jump-secret"

        let config = try NativeSSHConnectionTester.sshConfig(
            for: draft,
            knownHostsPath: "/tmp/chatos-test-known-hosts",
            targetConnectTimeoutSeconds: 300
        )
        let targetBlock = try XCTUnwrap(
            config.components(separatedBy: "Host chatos-target").last
        )
        let jumpBlock = try XCTUnwrap(
            config.components(separatedBy: "Host chatos-target").first
        )

        XCTAssertTrue(targetBlock.contains("ConnectTimeout 300"))
        XCTAssertTrue(jumpBlock.contains("ConnectTimeout 10"))
        XCTAssertFalse(jumpBlock.contains("ConnectTimeout 300"))
    }

    func testPrivateKnownHostsFileIsRegularOwnedAndPermissionRestricted() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(
            "chatos-known-hosts-\(UUID().uuidString)",
            isDirectory: true
        )
        defer { try? FileManager.default.removeItem(at: root) }

        let knownHosts = try NativeSSHConnectionTester.privateKnownHostsFile(
            rootDirectory: root
        )
        let directoryAttributes = try FileManager.default.attributesOfItem(atPath: root.path)
        let fileAttributes = try FileManager.default.attributesOfItem(atPath: knownHosts.path)

        XCTAssertEqual(knownHosts.lastPathComponent, "known_hosts")
        XCTAssertEqual(directoryAttributes[.type] as? FileAttributeType, .typeDirectory)
        XCTAssertEqual((directoryAttributes[.posixPermissions] as? NSNumber)?.intValue, 0o700)
        XCTAssertEqual(fileAttributes[.type] as? FileAttributeType, .typeRegular)
        XCTAssertEqual((fileAttributes[.posixPermissions] as? NSNumber)?.intValue, 0o600)
        XCTAssertEqual((fileAttributes[.referenceCount] as? NSNumber)?.intValue, 1)
    }

    func testMFAAskpassWaitsForCodeFromTheExistingSSHSession() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("chatos-askpass-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let scriptURL = root.appendingPathComponent("askpass.sh")
        let promptLogURL = root.appendingPathComponent("prompts.log")
        let responseURL = root.appendingPathComponent("verification-response")
        try NativeSSHConnectionTester.askpassScript.write(
            to: scriptURL,
            atomically: true,
            encoding: .utf8
        )
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o700],
            ofItemAtPath: scriptURL.path
        )

        let outputURL = root.appendingPathComponent("submitted-code")
        XCTAssertTrue(FileManager.default.createFile(atPath: outputURL.path, contents: nil))
        let output = try FileHandle(forWritingTo: outputURL)
        let process = Process()
        process.executableURL = scriptURL
        process.arguments = ["(user@bastion.example.com) Please Input Mfa Code (SMS):"]
        process.standardOutput = output
        var environment = ProcessInfo.processInfo.environment
        environment["CHATOS_SSH_PROMPT_LOG"] = promptLogURL.path
        environment["CHATOS_SSH_VERIFICATION_CODE"] = ""
        environment["CHATOS_SSH_VERIFICATION_FILE"] = responseURL.path
        process.environment = environment
        try process.run()
        output.closeFile()
        let processID = process.processIdentifier

        // Fresh executable scripts can take a few seconds to start while macOS
        // performs security inspection, especially during a concurrent build.
        let promptDeadline = Date().addingTimeInterval(5)
        while !FileManager.default.fileExists(atPath: promptLogURL.path),
              Date() < promptDeadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertTrue(process.isRunning)
        XCTAssertTrue(FileManager.default.fileExists(atPath: promptLogURL.path))

        try "614207".write(to: responseURL, atomically: true, encoding: .utf8)
        let completionDeadline = Date().addingTimeInterval(2)
        while Self.processIsAlive(processID), Date() < completionDeadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        if Self.processIsAlive(processID) {
            _ = Darwin.kill(processID, SIGTERM)
            let terminationDeadline = Date().addingTimeInterval(1)
            while Self.processIsAlive(processID), Date() < terminationDeadline {
                try await Task.sleep(for: .milliseconds(10))
            }
            if Self.processIsAlive(processID) {
                _ = Darwin.kill(processID, SIGKILL)
            }
        }

        let submittedCode = try String(contentsOf: outputURL, encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        XCTAssertFalse(Self.processIsAlive(processID))
        XCTAssertEqual(submittedCode, "614207")
    }

    func testCoreTerminalPortWrapsNativeSession() async throws {
        let upstream = RemoteConnectionUpstreamStub()
        let tester = RemoteConnectionTesterSpy()
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("chatos-remote-port-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let service = NativeRemoteConnectionService(
            upstream: upstream,
            tester: tester,
            credentialStore: NativeRemoteConnectionCredentialStore(
                secretStore: NativeConnectorSecretStore(rootURL: root)
            )
        )
        let connection = try await service.createConnection(Self.passwordDraft)
        let provider: any RemoteTerminalSessionProviding = service

        let session = try await provider.openRemoteTerminalSession(
            connectionID: connection.id,
            verificationCode: "123456"
        )

        XCTAssertFalse(session.isRunning)
        session.close()
        let requestCount = await tester.requestCount()
        XCTAssertEqual(requestCount, 0)
        try await service.deleteConnection(id: connection.id)
    }

    static let passwordDraft = RemoteConnectionDraft(
        name: "Server",
        host: "server.example.com",
        port: 22,
        username: "root",
        authenticationType: .password,
        password: "local-secret",
        privateKeyPath: nil,
        certificatePath: nil,
        defaultRemotePath: "/srv/app",
        hostKeyPolicy: .acceptNew,
        localConnectorDeviceID: "legacy-device",
        localConnectorWorkspaceID: "legacy-workspace",
        jumpEnabled: false,
        jumpConnectionID: nil,
        jumpHost: nil,
        jumpPort: nil,
        jumpUsername: nil,
        jumpPrivateKeyPath: nil,
        jumpCertificatePath: nil,
        jumpPassword: nil
    )

    static func explicitSSHFixtureDraft() throws -> RemoteConnectionDraft {
        let environment = ProcessInfo.processInfo.environment
        guard let host = environment["CHATOS_SSH_TEST_HOST"],
              let portText = environment["CHATOS_SSH_TEST_PORT"],
              let port = Int(portText),
              let username = environment["CHATOS_SSH_TEST_USER"] else {
            throw XCTSkip(
                "Set CHATOS_SSH_TEST_HOST/PORT/USER and a password or key for an isolated SSH fixture"
            )
        }
        var draft = passwordDraft
        draft.host = host
        draft.port = port
        draft.username = username
        if let privateKey = environment["CHATOS_SSH_TEST_PRIVATE_KEY"],
           !privateKey.isEmpty {
            draft.authenticationType = .privateKey
            draft.password = nil
            draft.privateKeyPath = privateKey
        } else if let password = environment["CHATOS_SSH_TEST_PASSWORD"] {
            draft.password = password
        } else {
            throw XCTSkip("Set CHATOS_SSH_TEST_PASSWORD or CHATOS_SSH_TEST_PRIVATE_KEY")
        }
        draft.defaultRemotePath = "/tmp"
        return draft
    }

    static func explicitSSHFixtureContainerName() throws -> String {
        guard let name = ProcessInfo.processInfo.environment[
            "CHATOS_SSH_TEST_DISCONNECT_CONTAINER"
        ], !name.isEmpty else {
            throw XCTSkip(
                "Set CHATOS_SSH_TEST_DISCONNECT_CONTAINER to an isolated Docker SSH fixture"
            )
        }
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "_.-"))
        guard name.unicodeScalars.allSatisfy(allowed.contains) else {
            throw XCTSkip("SSH fixture container name contains unsupported characters")
        }
        return name
    }

    private static func processIsAlive(_ processID: Int32) -> Bool {
        errno = 0
        return Darwin.kill(processID, 0) == 0 || errno == EPERM
    }

    @discardableResult
    static func runDockerFixtureCommand(_ arguments: [String]) throws -> Int32 {
        let process = Process()
        let diagnostics = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = ["docker"] + arguments
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = diagnostics
        process.standardError = diagnostics
        try process.run()
        process.waitUntilExit()
        let output = diagnostics.fileHandleForReading.readDataToEndOfFile()
        guard process.terminationStatus == 0 else {
            throw NSError(
                domain: "ChatOSSSHFixture",
                code: Int(process.terminationStatus),
                userInfo: [
                    NSLocalizedDescriptionKey: String(decoding: output, as: UTF8.self),
                ]
            )
        }
        return process.terminationStatus
    }
}

actor RemoteConnectionUpstreamStub: RemoteConnectionServicing {
    private var connections: [RemoteConnection] = []
    private var createdDraft: RemoteConnectionDraft?
    private var getRequests = 0
    private var listRequests = 0
    private var updateRequests = 0

    func listConnections() async throws -> [RemoteConnection] {
        listRequests += 1
        return connections
    }

    func getConnection(id: String) async throws -> RemoteConnection? {
        getRequests += 1
        return connections.first { $0.id == id }
    }

    func createConnection(_ draft: RemoteConnectionDraft) async throws -> RemoteConnection {
        createdDraft = draft
        let connection = RemoteConnection(
            id: "connection-1",
            name: draft.name ?? "Server",
            host: draft.host,
            port: draft.port,
            username: draft.username,
            authenticationType: draft.authenticationType,
            hasPassword: false,
            hasPrivateKeyPath: false,
            hasCertificatePath: false,
            defaultRemotePath: draft.defaultRemotePath,
            hostKeyPolicy: draft.hostKeyPolicy,
            localConnectorDeviceID: draft.localConnectorDeviceID,
            localConnectorWorkspaceID: draft.localConnectorWorkspaceID,
            jumpEnabled: draft.jumpEnabled,
            jumpConnectionID: draft.jumpConnectionID,
            jumpHost: draft.jumpHost,
            jumpPort: draft.jumpPort,
            jumpUsername: draft.jumpUsername,
            hasJumpPrivateKeyPath: false,
            hasJumpCertificatePath: false,
            hasJumpPassword: false,
            lastActiveAt: nil
        )
        connections = [connection]
        return connection
    }

    func updateConnection(
        id: String,
        draft: RemoteConnectionDraft
    ) async throws -> RemoteConnection {
        updateRequests += 1
        let updated = RemoteConnection(
            id: id,
            name: draft.name ?? "Server",
            host: draft.host,
            port: draft.port,
            username: draft.username,
            authenticationType: draft.authenticationType,
            hasPassword: false,
            hasPrivateKeyPath: false,
            hasCertificatePath: false,
            defaultRemotePath: draft.defaultRemotePath,
            hostKeyPolicy: draft.hostKeyPolicy,
            localConnectorDeviceID: draft.localConnectorDeviceID,
            localConnectorWorkspaceID: draft.localConnectorWorkspaceID,
            jumpEnabled: draft.jumpEnabled,
            jumpConnectionID: draft.jumpConnectionID,
            jumpHost: draft.jumpHost,
            jumpPort: draft.jumpPort,
            jumpUsername: draft.jumpUsername,
            hasJumpPrivateKeyPath: false,
            hasJumpCertificatePath: false,
            hasJumpPassword: false,
            lastActiveAt: nil
        )
        connections.removeAll { $0.id == id }
        connections.append(updated)
        return updated
    }

    func deleteConnection(id: String) async throws {
        connections.removeAll { $0.id == id }
    }

    func testDraft(
        _ draft: RemoteConnectionDraft,
        verificationCode: String?
    ) async throws -> RemoteConnectionTestResult {
        XCTFail("Native service must not use the cloud test endpoint")
        return .init(success: false, message: nil)
    }

    func testSaved(
        id: String,
        verificationCode: String?
    ) async throws -> RemoteConnectionTestResult {
        XCTFail("Native service must not use the cloud test endpoint")
        return .init(success: false, message: nil)
    }

    func lastCreatedDraft() -> RemoteConnectionDraft? {
        createdDraft
    }

    func getRequestCount() -> Int { getRequests }

    func listRequestCount() -> Int { listRequests }

    func updateRequestCount() -> Int { updateRequests }
}

actor RemoteConnectionTesterSpy: NativeRemoteConnectionTesting {
    var draft: RemoteConnectionDraft?
    private var requests = 0

    func test(
        draft: RemoteConnectionDraft,
        verificationCode: String?
    ) async throws -> RemoteConnectionTestResult {
        requests += 1
        self.draft = draft
        return .init(success: true, message: "ok")
    }

    func lastDraft() -> RemoteConnectionDraft? {
        draft
    }

    func requestCount() -> Int {
        requests
    }
}
