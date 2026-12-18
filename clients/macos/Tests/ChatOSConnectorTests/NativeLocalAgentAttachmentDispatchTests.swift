@testable import ChatOSConnector
import ChatOSCore
import ChatOSMediaWorkerClient
import CryptoKit
import Foundation
import XCTest

final class NativeLocalAgentAttachmentDispatchTests: XCTestCase {
    func testContactAttachmentReadsWithoutProjectExecutorOrBuiltinGrants() async throws {
        let fixture = try AttachmentDispatchFixture()
        defer { fixture.cleanup() }
        let executor = try fixture.executor()
        let first = try await executor.execute(
            ownerUserID: "user-1", invocation: fixture.invocation(limit: 3)
        )
        guard case let .object(result) = first else { return XCTFail("Expected attachment bytes") }
        XCTAssertEqual(result["encoding"], .string("base64"))
        XCTAssertEqual(result["content"], .string(fixture.bytes.prefix(3).base64EncodedString()))
        XCTAssertEqual(result["next_offset"], .number(3))
        XCTAssertEqual(result["sha256"], .string(fixture.spec.sha256))
        let tail = try await executor.execute(
            ownerUserID: "user-1", invocation: fixture.invocation(offset: 3)
        )
        guard case let .object(rest) = tail else { return XCTFail("Expected remaining bytes") }
        XCTAssertEqual(rest["next_offset"], .null)
        XCTAssertEqual(rest["content"], .string(fixture.bytes.dropFirst(3).base64EncodedString()))
    }

    func testReadsHistoryAttachmentFromItsOriginalConversation() async throws {
        let fixture = try AttachmentDispatchFixture()
        defer { fixture.cleanup() }
        let result = try await fixture.executor(runConversationID: "current-conversation").execute(
            ownerUserID: "user-1", invocation: fixture.invocation(delivery: nil, useHistoryID: true)
        )
        guard case let .object(fields) = result else { return XCTFail("Expected historical attachment bytes") }
        XCTAssertEqual(fields["content"], .string(fixture.bytes.base64EncodedString()))
    }

    func testAttachmentBypassesProjectCapabilityDispatch() async throws {
        let fixture = try AttachmentDispatchFixture()
        defer { fixture.cleanup() }
        let projectTools = RejectingAttachmentProjectExecutor()
        let result = try await fixture.executor(projectTools: projectTools).execute(
            ownerUserID: "user-1", invocation: fixture.invocation()
        )
        guard case let .object(value) = result else { return XCTFail("Expected attachment bytes") }
        XCTAssertEqual(value["content"], .string(fixture.bytes.base64EncodedString()))
        let calls = await projectTools.callCount()
        XCTAssertEqual(calls, 0)
    }

    func testForeignRunOwnerIsRejected() async throws {
        try await assertRejected(runOwner: "other-user", expected: .invalidRunContext)
    }

    func testForeignConversationOwnerIsRejected() async throws {
        try await assertRejected(conversationOwner: "other-user", expected: .attachmentNotAuthorized)
    }

    func testForeignConversationResponseIsRejected() async throws {
        try await assertRejected(conversationID: "other-conversation", expected: .attachmentNotAuthorized)
    }

    func testForeignAttachmentRecordIsRejected() async throws {
        try await assertRejected(attachmentConversationID: "other-conversation", expected: .attachmentNotAuthorized)
    }

    func testUnregisteredReferenceIsRejected() async throws {
        try await assertRejected(reference: "local-attachment:" + UUID().uuidString.lowercased(), expected: .attachmentNotAuthorized)
    }

    func testReadLimitRemainsBounded() async throws {
        let fixture = try AttachmentDispatchFixture()
        defer { fixture.cleanup() }
        do {
            _ = try await fixture.executor().execute(
                ownerUserID: "user-1",
                invocation: fixture.invocation(limit: NativeLocalAgentAttachmentVault.maximumReadBytes + 1)
            )
            XCTFail("Oversized reads must fail")
        } catch {
            XCTAssertEqual(error as? NativeLocalAgentPlatformToolError, .invalidArguments)
        }
    }

    func testTamperedAttachmentIsRejectedThroughRealDispatch() async throws {
        let fixture = try AttachmentDispatchFixture()
        defer { fixture.cleanup() }
        let token = String(fixture.spec.authorizedLocalRef.dropFirst(NativeLocalAgentAttachmentVault.referencePrefix.count))
        let file = fixture.root
            .appendingPathComponent(NativePluginManifestLoader.sha256("user-1"))
            .appendingPathComponent(NativePluginManifestLoader.sha256("conversation-1"))
            .appendingPathComponent(token)
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
        try Data(repeating: 0, count: fixture.bytes.count).write(to: file, options: .atomic)
        do {
            _ = try await fixture.executor().execute(ownerUserID: "user-1", invocation: fixture.invocation())
            XCTFail("Tampered attachment must fail")
        } catch {
            XCTAssertEqual(error as? NativeLocalAgentAttachmentVaultError, .integrityMismatch)
        }
    }

    private func assertRejected(
        runOwner: String = "user-1",
        conversationOwner: String = "user-1",
        conversationID: String = "conversation-1",
        attachmentConversationID: String = "conversation-1",
        reference: String? = nil,
        expected: NativeLocalAgentPlatformToolError
    ) async throws {
        let fixture = try AttachmentDispatchFixture()
        defer { fixture.cleanup() }
        let executor = try fixture.executor(
            runOwner: runOwner, conversationOwner: conversationOwner,
            conversationID: conversationID, attachmentConversationID: attachmentConversationID
        )
        do {
            _ = try await executor.execute(
                ownerUserID: "user-1", invocation: fixture.invocation(reference: reference)
            )
            XCTFail("Unauthorized attachment access must fail")
        } catch {
            XCTAssertEqual(error as? NativeLocalAgentPlatformToolError, expected)
        }
    }
}

struct AttachmentDispatchFixture {
    let root: URL
    // Opaque binary fixture: no résumé/private data is used by these tests.
    let bytes: Data
    let spec: LocalAgentConversationAttachmentSpec

    init(bytes: Data = Data([0x50, 0x4b, 0xff, 0x00, 0xfe, 0x80]), name: String = "test.docx",
         mediaType: String = "application/vnd.openxmlformats-officedocument.wordprocessingml.document") throws {
        self.bytes = bytes
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("attachment-dispatch-\(UUID().uuidString)", isDirectory: true)
        let token = UUID().uuidString.lowercased()
        let directory = root
            .appendingPathComponent(Self.sha256(Data("user-1".utf8)), isDirectory: true)
            .appendingPathComponent(Self.sha256(Data("conversation-1".utf8)), isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try bytes.write(to: directory.appendingPathComponent(token), options: .atomic)
        spec = .init(
            attachmentID: "attachment-1",
            displayName: name,
            mediaType: mediaType,
            byteSize: UInt64(bytes.count),
            sha256: Self.sha256(bytes),
            authorizedLocalRef: NativeLocalAgentAttachmentVault.referencePrefix + token,
            metadata: .object(["kind": .string(ConversationAttachmentKind.file.rawValue)])
        )
    }

    func cleanup() { try? FileManager.default.removeItem(at: root) }

    private static func sha256(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    func executor(
        projectTools: (any NativeLocalAgentProjectToolExecuting)? = nil,
        runOwner: String = "user-1",
        conversationOwner: String = "user-1",
        conversationID: String = "conversation-1",
        runConversationID: String = "conversation-1",
        attachmentConversationID: String = "conversation-1",
        workspaceResolver: (any NativeLocalAgentAttachmentWorkspaceResolving)? = nil,
        mainChat: Bool = false,
        mediaWorker: any MediaWorkerImageNormalizing = MediaWorkerProcessClient.shared,
        onImageRequest: (@Sendable (String) throws -> Void)? = nil
    ) throws -> NativeLocalAgentPlatformToolExecutor {
        let run: [String: Any] = [
            "type": "run",
            "run": [
                "run_id": "run-1", "owner_user_id": runOwner,
                "owner_entity_type": mainChat ? "conversation" : "task", "owner_entity_id": mainChat ? "conversation-1" : "task-1",
                "profile_key": mainChat ? "main_chat" : "task_execution",
                "capability_policy_revision": "policy-1", "status": "running", "version": 1,
                "created_at_unix_ms": 1, "updated_at_unix_ms": 1,
                "input": [
                    (mainChat ? "conversation_id" : "source_conversation_id"): runConversationID,
                    "tool_options": [
                        "requires_execution": false, "enabled_builtin_kinds": [], "plugin_hints": [],
                        "plugin_release_snapshots": [],
                    ],
                ],
            ],
        ]
        let attachment: [String: Any] = [
            "attachment_id": spec.attachmentID, "conversation_id": attachmentConversationID,
            "turn_id": "turn-1", "message_id": "message-1", "ordinal": 1,
            "display_name": spec.displayName, "media_type": spec.mediaType,
            "byte_size": spec.byteSize, "sha256": spec.sha256,
            "authorized_local_ref": spec.authorizedLocalRef,
            "metadata": [:], "created_at_unix_ms": 1,
        ]
        return .init(
            host: AttachmentDispatchHost(
                run: try JSONSerialization.data(withJSONObject: run),
                attachment: attachment,
                conversationOwner: conversationOwner,
                conversationID: conversationID,
                onImageRequest: onImageRequest
            ), attachmentRootURL: root, projectTools: projectTools,
            attachmentWorkspaceResolver: workspaceResolver,
            mediaWorker: mediaWorker,
            codeReadWorker: ConnectorCoreCodeReadWorker()
        )
    }

    func invocation(reference: String? = nil, offset: Int = 0, limit: Int = 65_536, delivery: String? = "content",
                    toolName: String = NativeLocalAgentPlatformToolCatalog.attachmentReadToolName,
                    useHistoryID: Bool = false) -> LocalAgentToolInvocationRecord {
        var arguments: [String: LocalAgentJSONValue] = [
            "offset": .number(Double(offset)), "limit": .number(Double(limit)),
        ]
        if useHistoryID {
            arguments["attachment_id"] = .string(spec.attachmentID)
        } else {
            arguments["authorized_local_ref"] = .string(reference ?? spec.authorizedLocalRef)
        }
        if let delivery { arguments["delivery"] = .string(delivery) }
        return .init(
            invocationID: "invocation-1", runID: "run-1", batchID: "batch-1", callID: "call-1",
            toolName: toolName,
            executionRoute: "platform",
            arguments: .object(arguments), sideEffecting: false, requiresApproval: false, approvalStatus: "not_required",
            approvalDecidedBy: nil, approvalReason: nil, approvalDecidedAtUnixMs: nil,
            status: "running", result: nil, error: nil, version: 1, claimToken: "claim-1",
            claimUntilUnixMs: 2, createdAtUnixMs: 1, updatedAtUnixMs: 1
        )
    }
}

private actor AttachmentDispatchHost: LocalAgentHostClientServicing {
    let run: Data
    let attachment: [String: Any]
    let conversationOwner: String
    let conversationID: String
    let onImageRequest: (@Sendable (String) throws -> Void)?

    init(
        run: Data,
        attachment: [String: Any],
        conversationOwner: String,
        conversationID: String,
        onImageRequest: (@Sendable (String) throws -> Void)?
    ) {
        self.run = run
        self.attachment = attachment
        self.conversationOwner = conversationOwner
        self.conversationID = conversationID
        self.onImageRequest = onImageRequest
    }
    func start(ownerUserID: String) async throws {}
    func stop() async {}
    func request(command: Data) async throws -> Data {
        let object = try JSONSerialization.jsonObject(with: command) as? [String: Any]
        switch object?["type"] as? String {
        case "get_run": return run
        case "resolve_tool_attachment":
            XCTAssertEqual(object?["owner_user_id"] as? String, conversationOwner)
            XCTAssertEqual(object?["invocation_id"] as? String, "invocation-1")
            XCTAssertEqual(object?["claim_token"] as? String, "claim-1")
            return try JSONSerialization.data(withJSONObject: [
                "type": "conversation_attachment", "attachment": attachment,
            ])
        case "interpret_attachment_image":
            let url = try XCTUnwrap(object?["image_url"] as? String)
            XCTAssertTrue(url.hasPrefix("data:image/png;base64,"))
            XCTAssertEqual(object?["invocation_id"] as? String, "invocation-1")
            XCTAssertEqual(object?["claim_token"] as? String, "claim-1")
            try onImageRequest?(url)
            return try JSONSerialization.data(withJSONObject: [
                "type": "attachment_image_interpretation",
                "description": "The screenshot shows a navigation button.",
            ])
        case "get_conversation_attachment":
            let requestedOwner = object?["owner_user_id"] as? String
            let requestedConversation = object?["conversation_id"] as? String
            let requestedReference = object?["authorized_local_ref"] as? String
            let attachmentConversation = attachment["conversation_id"] as? String
            let attachmentReference = attachment["authorized_local_ref"] as? String
            let authorized = conversationOwner == requestedOwner
                && conversationID == requestedConversation
                && attachmentConversation == requestedConversation
                && attachmentReference == requestedReference
            let responseAttachment: Any = authorized ? attachment as Any : NSNull()
            return try JSONSerialization.data(withJSONObject: [
                "type": "conversation_attachment",
                "attachment": responseAttachment,
            ])
        default: throw CocoaError(.featureUnsupported)
        }
    }
}

private actor RejectingAttachmentProjectExecutor: NativeLocalAgentProjectToolExecuting {
    private var calls = 0
    func execute(ownerUserID: String, invocation: LocalAgentToolInvocationRecord) async throws -> LocalAgentJSONValue {
        calls += 1
        throw NativeLocalAgentPlatformToolError.capabilityNotSelected
    }
    func callCount() -> Int { calls }
    func reset() async {}
}
