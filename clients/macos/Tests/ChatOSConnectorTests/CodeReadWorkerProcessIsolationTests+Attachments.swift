import ChatOSCodeReadWorkerClient
import ChatOSCodeReadWorkerProtocol
import ChatOSCore
import ChatOSMediaWorkerClient
import ChatOSWorkerRuntime
import CryptoKit
import Darwin
import Foundation
import XCTest
@testable import ChatOSConnector

extension CodeReadWorkerProcessIsolationTests {
    func testRealWorkerResolvesVerifiesAndMaterializesAttachment() async throws {
        let executable = try realWorkerExecutable()
        let fixture = try WorkerFixture()
        defer { fixture.dispose() }
        let workspace = try WorkerFixture()
        defer { workspace.dispose() }
        let attachment = try fixture.makeAttachment(Data("process attachment\n".utf8))
        let client = CodeReadWorkerProcessClient(executableURL: executable, timeout: 5)

        var resolveArguments = attachment.arguments
        resolveArguments["offset"] = .number(8)
        resolveArguments["limit"] = .number(10)
        let resolved = try await client.execute(
            operation: "attachment_resolve_v1",
            arguments: resolveArguments,
            projectRoot: fixture.root
        )
        guard case let .object(resolvePayload) = resolved,
              case let .string(content)? = resolvePayload["content"] else {
            return XCTFail("real worker returned an invalid attachment payload")
        }
        XCTAssertEqual(content, "attachment")

        let verified = try await client.execute(
            operation: "attachment_verify_file_v1",
            arguments: attachment.arguments,
            projectRoot: fixture.root
        )
        guard case let .object(verifyPayload) = verified,
              case let .string(relativePath)? = verifyPayload["relative_path"] else {
            return XCTFail("real worker returned an invalid verification payload")
        }
        XCTAssertEqual(relativePath, attachment.relativePath)

        var materializeArguments = attachment.arguments
        materializeArguments.merge(try workspace.identityArguments()) { _, new in new }
        let materialized = try await client.execute(
            operation: "attachment_materialize_v1",
            arguments: materializeArguments,
            projectRoot: fixture.root
        )
        guard case let .object(materializePayload) = materialized,
              case let .string(workspacePath)? = materializePayload["relative_path"] else {
            return XCTFail("real worker returned an invalid materialize payload")
        }
        XCTAssertEqual(
            try Data(contentsOf: workspace.root.appendingPathComponent(workspacePath)),
            attachment.data
        )
    }

    func testRealWorkerStreamsAttachmentAuthorizationWithoutJSONPayloadCopies() async throws {
        let executable = try realWorkerExecutable()
        let fixture = try WorkerFixture()
        defer { fixture.dispose() }
        let first = Data("streamed attachment\n".utf8)
        let second = Data(repeating: 0xa5, count: 256 * 1_024)
        let tokens = [UUID().uuidString.lowercased(), UUID().uuidString.lowercased()]
        let client = CodeReadWorkerProcessClient(executableURL: executable, timeout: 5)

        let result = try await client.execute(
            operation: "attachment_authorize_v1",
            arguments: [
                "owner_user_id": .string("stream-owner"),
                "conversation_id": .string("stream-conversation"),
                "items": .array(tokens.indices.map { index in
                    .object([
                        "token": .string(tokens[index]),
                        "byte_size": .number(Double([first, second][index].count)),
                    ])
                }),
            ],
            binaryPayloads: [first, second],
            projectRoot: fixture.root
        )
        guard case let .object(payload) = result,
              case let .array(items)? = payload["items"],
              items.count == 2 else {
            return XCTFail("real worker returned an invalid authorization payload")
        }
        let directory = fixture.root
            .appendingPathComponent(processSHA256(Data("stream-owner".utf8)))
            .appendingPathComponent(processSHA256(Data("stream-conversation".utf8)))
        XCTAssertEqual(try Data(contentsOf: directory.appendingPathComponent(tokens[0])), first)
        XCTAssertEqual(try Data(contentsOf: directory.appendingPathComponent(tokens[1])), second)
        XCTAssertEqual(
            try FileManager.default.contentsOfDirectory(atPath: directory.path).sorted(),
            tokens.sorted()
        )
        for (index, rawItem) in items.enumerated() {
            guard case let .object(item) = rawItem,
                  case let .string(digest)? = item["sha256"] else {
                return XCTFail("real worker returned an invalid digest")
            }
            XCTAssertEqual(digest, processSHA256([first, second][index]))
        }
    }

    func testRealWorkerVerifiesPreviewFileIdentity() async throws {
        let executable = try realWorkerExecutable()
        let fixture = try WorkerFixture()
        defer { fixture.dispose() }
        let data = Data(repeating: 0x39, count: 128 * 1_024)
        let file = fixture.root.appendingPathComponent("preview.bin")
        try data.write(to: file)
        let result = try await CodeReadWorkerProcessClient(
            executableURL: executable,
            timeout: 5
        ).execute(
            operation: "verify_file_identity_v1",
            arguments: [
                "name": .string(file.lastPathComponent),
                "byte_size": .number(Double(data.count)),
                "sha256": .string(processSHA256(data)),
            ],
            projectRoot: fixture.root
        )
        guard case let .object(fields) = result,
              case let .number(byteCount)? = fields["byte_count"] else {
            return XCTFail("real worker returned an invalid file identity")
        }
        XCTAssertEqual(byteCount, Double(data.count))
    }

    func testRealWorkersStageAndRestoreArtifactsIndependently() async throws {
        let executable = try realWorkerExecutable()
        let fixture = try WorkerFixture()
        defer { fixture.dispose() }
        let client = CodeReadWorkerProcessClient(executableURL: executable, timeout: 10)
        let firstData = Data(repeating: 0x41, count: 512 * 1_024)
        let secondData = Data(repeating: 0x42, count: 640 * 1_024)
        let firstSource = fixture.root.appendingPathComponent("first-source.bin")
        let secondSource = fixture.root.appendingPathComponent("second-source.bin")
        try firstData.write(to: firstSource)
        try secondData.write(to: secondSource)
        let staging = fixture.root.appendingPathComponent("staging", isDirectory: true)

        async let first = AgentArtifactUploadStager.stage(
            from: firstSource,
            in: staging,
            expectedBytes: firstData.count,
            expectedSHA256: processSHA256(firstData),
            codeReadWorker: client
        )
        async let second = AgentArtifactUploadStager.stage(
            from: secondSource,
            in: staging,
            expectedBytes: secondData.count,
            expectedSHA256: processSHA256(secondData),
            codeReadWorker: client
        )
        let (firstStaged, secondStaged) = try await (first, second)
        defer {
            AgentArtifactUploadStager.discard(firstStaged)
            AgentArtifactUploadStager.discard(secondStaged)
        }
        XCTAssertNotEqual(firstStaged.token, secondStaged.token)
        XCTAssertEqual(try Data(contentsOf: firstStaged.fileURL), firstData)
        XCTAssertEqual(try Data(contentsOf: secondStaged.fileURL), secondData)

        let restored = fixture.root
            .appendingPathComponent("restored", isDirectory: true)
            .appendingPathComponent("first.bin")
        try await AgentArtifactFileRestorer.restore(
            .init(
                fileURL: firstStaged.fileURL,
                size: firstData.count,
                sha256: processSHA256(firstData)
            ),
            to: restored,
            expectedBytes: firstData.count,
            expectedSHA256: processSHA256(firstData),
            codeReadWorker: client
        )
        XCTAssertEqual(try Data(contentsOf: restored), firstData)
        let attributes = try FileManager.default.attributesOfItem(atPath: restored.path)
        XCTAssertEqual((attributes[.posixPermissions] as? NSNumber)?.intValue, 0o600)
    }

    func testRealWorkerCleanupPreservesLockedAndFreshTemporaryFiles() async throws {
        let executable = try realWorkerExecutable()
        let fixture = try WorkerFixture()
        defer { fixture.dispose() }
        let staging = fixture.root
            .appendingPathComponent("LocalAgent/local-agent.artifact-staging", isDirectory: true)
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
        let stale = staging.appendingPathComponent(
            ".chatos-artifact-copy-\(UUID().uuidString.lowercased()).tmp"
        )
        let locked = staging.appendingPathComponent(
            ".chatos-artifact-copy-\(UUID().uuidString.lowercased()).tmp"
        )
        let fresh = staging.appendingPathComponent(
            ".chatos-artifact-copy-\(UUID().uuidString.lowercased()).tmp"
        )
        try Data("stale".utf8).write(to: stale)
        try Data("locked".utf8).write(to: locked)
        try Data("fresh".utf8).write(to: fresh)
        let oldDate = Date(timeIntervalSinceNow: -(25 * 60 * 60))
        try FileManager.default.setAttributes([.modificationDate: oldDate], ofItemAtPath: stale.path)
        try FileManager.default.setAttributes([.modificationDate: oldDate], ofItemAtPath: locked.path)
        let descriptor = locked.path.withCString {
            Darwin.open($0, O_RDWR | O_NOFOLLOW | O_CLOEXEC)
        }
        XCTAssertGreaterThanOrEqual(descriptor, 0)
        defer { if descriptor >= 0 { _ = Darwin.close(descriptor) } }
        XCTAssertEqual(flock(descriptor, LOCK_EX | LOCK_NB), 0)

        let report = try await NativeLocalTemporaryFileMaintenanceService(
            rootURL: fixture.root,
            codeReadWorker: CodeReadWorkerProcessClient(executableURL: executable, timeout: 10)
        ).cleanupStaleFiles()

        XCTAssertEqual(report.deletedEntries, 1)
        XCTAssertEqual(report.lockedEntries, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: stale.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: locked.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: fresh.path))
    }

    func testAttachmentVaultProductionAuthorizationUsesBinaryWorker() async throws {
        let executable = try realWorkerExecutable()
        let fixture = try WorkerFixture()
        defer { fixture.dispose() }
        let client = CodeReadWorkerProcessClient(executableURL: executable, timeout: 5)
        let vault = NativeLocalAgentAttachmentVault(
            rootURL: fixture.root,
            codeReadWorker: client,
            binaryCodeReadWorker: client
        )
        let bytes = Data(repeating: 0x6d, count: 512 * 1_024)
        let specs = try await vault.authorizeInWorker(
            [.init(
                id: "draft-1",
                name: "payload.bin",
                mimeType: "application/octet-stream",
                kind: .file,
                origin: .file,
                data: bytes
            )],
            ownerUserID: "vault-owner",
            conversationID: "vault-conversation"
        )
        let spec = try XCTUnwrap(specs.first)
        XCTAssertEqual(spec.attachmentID, "draft-1")
        XCTAssertEqual(spec.byteSize, UInt64(bytes.count))
        XCTAssertEqual(spec.sha256, processSHA256(bytes))
        let token = String(spec.authorizedLocalRef.dropFirst(
            NativeLocalAgentAttachmentVault.referencePrefix.count
        ))
        let file = fixture.root
            .appendingPathComponent(processSHA256(Data("vault-owner".utf8)))
            .appendingPathComponent(processSHA256(Data("vault-conversation".utf8)))
            .appendingPathComponent(token)
        XCTAssertEqual(try Data(contentsOf: file), bytes)
    }

    func testWorkerExitDuringBinaryUploadDoesNotSignalParentProcess() async throws {
        let fixture = try WorkerFixture()
        defer { fixture.dispose() }
        let worker = try fixture.makePayloadExitWorker()
        let token = UUID().uuidString.lowercased()
        do {
            _ = try await CodeReadWorkerProcessClient(
                executableURL: worker,
                timeout: 5
            ).execute(
                operation: "attachment_authorize_v1",
                arguments: [
                    "owner_user_id": .string("owner"),
                    "conversation_id": .string("conversation"),
                    "items": .array([.object([
                        "token": .string(token),
                        "byte_size": .number(2 * 1_024 * 1_024),
                    ])]),
                ],
                binaryPayloads: [Data(repeating: 0xcd, count: 2 * 1_024 * 1_024)],
                projectRoot: fixture.root
            )
            XCTFail("worker exit during binary upload must fail")
        } catch let error as CodeReadWorkerProcessClientError {
            XCTAssertEqual(error, .invalidResponse)
        }
    }

    func testHungAttachmentDoesNotBlockIndependentAttachmentWorker() async throws {
        let fixture = try WorkerFixture()
        defer { fixture.dispose() }
        let hanging = try fixture.makeWorker(name: "hanging-attachment-worker.py", hangs: true)
        let responsive = try fixture.makeWorker(
            name: "responsive-attachment-worker.py",
            hangs: false
        )
        let resourceGovernor = Self.isolatedConcurrencyGovernor
        let arguments: [String: CodeReadWorkerJSONValue] = [
            "owner_user_id": .string("owner"),
            "conversation_id": .string("conversation"),
            "token": .string(UUID().uuidString.lowercased()),
            "display_name": .string("attachment.txt"),
            "media_type": .string("text/plain"),
            "byte_size": .number(1),
            "sha256": .string(String(repeating: "0", count: 64)),
            "offset": .number(0),
            "limit": .number(1),
        ]
        let blockedCompletion = CompletionFlag()
        let blocked = Task {
            do {
                let result = try await CodeReadWorkerProcessClient(
                    executableURL: hanging, timeout: 20,
                    resourceGovernor: resourceGovernor
                ).execute(
                    operation: "attachment_resolve_v1",
                    arguments: arguments,
                    projectRoot: fixture.root
                )
                await blockedCompletion.markCompleted()
                return result
            } catch {
                await blockedCompletion.markCompleted()
                throw error
            }
        }
        try await Task.sleep(for: .milliseconds(100))
        let result = try await CodeReadWorkerProcessClient(
            executableURL: responsive, timeout: 10,
            resourceGovernor: resourceGovernor
        ).execute(
            operation: "attachment_resolve_v1",
            arguments: arguments,
            projectRoot: fixture.root
        )
        let hangingWorkerAlreadyCompleted = await blockedCompletion.isCompleted
        XCTAssertFalse(hangingWorkerAlreadyCompleted)
        guard case let .object(payload) = result,
              case let .string(value)? = payload["worker"] else {
            return XCTFail("responsive attachment worker returned an invalid result")
        }
        XCTAssertEqual(value, "independent")
        blocked.cancel()
        do {
            _ = try await blocked.value
            XCTFail("cancelled hanging attachment worker should not return")
        } catch is CancellationError {}
    }
}
