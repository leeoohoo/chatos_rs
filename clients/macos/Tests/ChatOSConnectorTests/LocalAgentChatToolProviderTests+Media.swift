import ChatOSAgentRuntime
@testable import ChatOSConnector
import ChatOSCore
import Foundation
import XCTest

extension LocalAgentChatToolProviderTests {
    func testAgentProactivelySeesMediaAndCanSendAndReopenMixedAttachments() async throws {
        let database = databaseURL()
        defer { try? FileManager.default.removeItem(at: database.deletingLastPathComponent()) }
        let service = NativeAgentGroupChatService(databaseURL: database)
        let store = try await service.store()
        let owner = "alice"
        let agent = try await store.createAgent(ownerUserID: owner, draft: .init(
            name: "Designer", rolePrompt: "Explain clearly", modelConfigID: "model"
        ))
        let room = try await store.openHumanAgentDirect(ownerUserID: owner, agentID: agent.id)
        let post = try await store.postMessage(ownerUserID: owner, roomID: room.id, draft: .init(
            senderKind: .human, senderID: owner, content: "这个操作是怎么走的？", selectedProjects: []
        ))
        let pending = try await store.claimNextDelivery(ownerUserID: owner, agentID: agent.id, nowUnixMs: 10)
        let delivery = try XCTUnwrap(pending)
        for language in [ChatOSLanguage.english, .simplifiedChinese] {
            for group in [false, true] {
                let messages = try LocalAgentGroupChatScheduler.initialMessages(
                    profile: agent, delivery: delivery,
                    communicationSkill: LocalAgentCompactCommunicationSkill.snapshot(language: language, audience: .manager),
                    builtinCapabilities: [], directProjects: [], groupChat: group
                )
                let system = try XCTUnwrap(messages.first?.content)
                XCTAssertTrue(system.contains(LocalAgentPromptCatalog.render(.visualReply, language: language)))
                for term in ["chat_media_create", "document_refs", "SVG", "Mermaid", "HTML", "chat_image_refs"] {
                    XCTAssertTrue(system.contains(term), term)
                }
            }
        }
        let context = try LocalAgentChatRunContext(
            ownerUserID: owner, projectID: room.projectID, roomID: room.id, agentID: agent.id,
            deliveryID: delivery.id, triggerMessageID: post.message.id, rootMessageID: post.message.id,
            runID: "visual-replies", hopCount: 0, selectedProjects: []
        )
        for language in ChatOSLanguage.allCases {
            let localized = try await LocalAgentRelayMCPServer(service: service).connect(
                context: context, progressiveCommunication: true,
                productSkillSession: .init(promptLanguage: language)
            )
            let definitions = try await localized.definitions()
            let media = try XCTUnwrap(definitions.first { $0.name == "chat_media_create" })
            XCTAssertEqual(media.description, LocalAgentPromptCatalog.render(
                .mediaCreate, language: language,
                values: ["inputs": "source, image_ref", "limit": String(AgentChatMediaFormat.maximumMessageMiB)]
            ))
            let fields = try XCTUnwrap(
                (try JSONSerialization.jsonObject(with: media.schema) as? [String: Any])?["properties"] as? [String: [String: Any]]
            )
            XCTAssertNil(fields["path"])
            XCTAssertEqual(fields["source"]?["description"] as? String,
                           LocalAgentPromptCatalog.render(.mediaSource, language: language))
            let invalid = try await localized.execute(.init(
                id: "invalid-source", name: "chat_media_create", arguments: #"{"format":"html"}"#
            ))
            XCTAssertTrue(invalid.isError)
            XCTAssertEqual(invalid.content, LocalAgentPromptCatalog.render(.mediaSingleInput, language: language))
        }
        let chat = try await LocalAgentRelayMCPServer(service: service).connect(context: context, progressiveCommunication: true)
        let registry = try await AgentToolProviderRegistry(providers: [chat])
        let session = try await LocalAgentCommunicationToolDisclosure(registry: registry, chat: chat, saved: .init(names: []))
        let visible = try await session.restore()
        XCTAssertTrue(visible.names.contains("chat_media_create"))
        func call(_ tool: String, _ args: [String: Any]) async throws -> AgentToolOutcome {
            try await session.execute(.init(id: UUID().uuidString, name: tool, arguments: toolArguments(args)))
        }
        _ = try await call("chat_read_inbox", [:])
        let empty = try await call("chat_send_message", [:])
        XCTAssertTrue(empty.isError)
        let bad = try await call("chat_media_create", ["format": "image", "path": "/private/file.png"])
        XCTAssertTrue(bad.isError)
        let forged = try await call("chat_media_create", ["format": "image", "image_ref": "image_fake"])
        XCTAssertTrue(forged.isError)
        let png = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII="
        let preview = AgentToolOutcome(try toolArguments([
            "content": [["type": "image", "mimeType": "image/jpeg", "data": "/9j/2Q=="]]
        ]))
        let plugin = await chat.withPluginImageReferences(
            preview, originals: [try XCTUnwrap(Data(base64Encoded: png))]
        )
        XCTAssertFalse(plugin.content.contains(png))
        struct Images: Decodable { let chat_image_refs: [String] }
        let images = try JSONDecoder().decode(Images.self, from: Data(plugin.content.utf8))
        let page = "<!doctype html><button>Test</button>"
        let svg = #"<svg xmlns="http://www.w3.org/2000/svg"><circle r="8"/></svg>"#
        let diagram = "flowchart LR\nA-->B"
        var refs: [String] = []
        for args in [
            ["format": "image", "image_ref": try XCTUnwrap(images.chat_image_refs.first)],
            ["format": "html", "source": page, "name": "../demo.html"],
            ["format": "svg", "source": svg],
            ["format": "mermaid", "source": diagram]
        ] {
            let prepared = try await call("chat_media_create", args)
            XCTAssertFalse(prepared.isError, prepared.content)
            XCTAssertFalse(prepared.content.contains(png))
            struct Draft: Decodable { let document_ref: String }
            refs.append(try JSONDecoder().decode(Draft.self, from: Data(prepared.content.utf8)).document_ref)
        }
        guard case .invalid = await chat.references.reserveDocuments(
            references: refs, targetRoomID: "another-room", callID: "another"
        ) else { return XCTFail("Media left the source chat") }
        let sent = try await call("chat_send_message", ["document_refs": refs])
        XCTAssertFalse(sent.isError, sent.content)
        let reuse = try await call("chat_send_message", ["content": "again", "document_refs": refs])
        XCTAssertTrue(reuse.isError)
        XCTAssertTrue(reuse.content.contains("chat_media_create"))
        let reopened = try PostgresAgentGroupChatStore(databaseURL: database)
        let history = try await reopened.listMessages(ownerUserID: owner, roomID: room.id)
        let reply = try XCTUnwrap(history.first { $0.senderKind == .agent })
        XCTAssertTrue(reply.content.isEmpty)
        XCTAssertEqual(reply.attachmentItems.map(\.kind), [.image, .file, .file, .file])
        XCTAssertEqual(reply.attachmentItems.map(\.mimeType),
                       ["image/png", "text/html", "image/svg+xml", "text/vnd.mermaid"])
        let expected = [try XCTUnwrap(Data(base64Encoded: png)), Data(page.utf8), Data(svg.utf8), Data(diagram.utf8)]
        for (attachment, data) in zip(reply.attachmentItems, expected) {
            XCTAssertFalse(attachment.name.contains("/"))
            let payload = try await reopened.messageAttachment(
                ownerUserID: owner, roomID: room.id, messageID: reply.id, attachmentID: attachment.id
            )
            XCTAssertEqual(try Data(contentsOf: XCTUnwrap(payload).localFileURL), data)
        }
    }

    func testMediaFilesRejectTraversalSymlinksAndMismatchedFormat() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).resolvingSymlinksInPath()
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let file = root.appendingPathComponent("test.html")
        try Data("<h1>Demo</h1>".utf8).write(to: file)
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("link"), withDestinationURL: root)
        let bytes = try BoundedFileReader.read(relativePath: "test.html", under: root, maximumBytes: 1024)
        XCTAssertEqual(AgentChatMediaFormat.detect("html", data: bytes), .html)
        XCTAssertNil(AgentChatMediaFormat.detect("image", data: bytes))
        XCTAssertNil(AgentChatMediaFormat.detect("video", data: bytes))
        for badPath in ["link/test.html", "../test.html", file.path, "test.html\0"] {
            XCTAssertThrowsError(try BoundedFileReader.read(relativePath: badPath, under: root, maximumBytes: 1024))
        }
        XCTAssertThrowsError(try BoundedFileReader.read(relativePath: "test.html", under: root, maximumBytes: 1))
    }
}
