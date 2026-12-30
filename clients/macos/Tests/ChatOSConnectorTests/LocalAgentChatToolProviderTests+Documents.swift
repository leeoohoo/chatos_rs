import AppKit
import ChatOSAgentRuntime
@testable import ChatOSConnector
import ChatOSCore
import XCTest

extension LocalAgentChatToolProviderTests {
    private func wordData(_ text: String, type: NSAttributedString.DocumentType) throws -> Data {
        let string = NSAttributedString(string: text)
        return try string.data(from: NSRange(location: 0, length: string.length), documentAttributes: [.documentType: type])
    }

    private struct DocumentChat {
        let store: PostgresAgentGroupChatStore
        let message: ProjectAgentMessage
        let profile: LocalAgentProfile
        var provider: LocalAgentChatToolProvider

        init(url: URL, files: [(String, Data)]) async throws {
            let store = try PostgresAgentGroupChatStore(databaseURL: url)
            self.store = store
            let profile = try await store.createAgent(
                ownerUserID: "alice", draft: .init(name: "Reader", rolePrompt: "Read", modelConfigID: "test")
            )
            self.profile = profile
            let room = try await store.openHumanAgentDirect(ownerUserID: "alice", agentID: profile.id)
            let projects = [ProjectAgentMessageProject(id: "a", name: "A"), .init(id: "b", name: "B")]
            let post = try await store.postMessage(ownerUserID: "alice", roomID: room.id, draft: .init(
                senderKind: .human, senderID: "alice", content: "读附件", attachments: files.map {
                    .init(name: $0.0, mimeType: "application/octet-stream", kind: .file, origin: .file, data: $0.1)
                }, selectedProjects: projects
            ))
            message = post.message
            let context = try LocalAgentChatRunContext(
                ownerUserID: "alice", projectID: room.projectID, roomID: room.id, agentID: profile.id,
                deliveryID: XCTUnwrap(post.deliveries.first?.id), triggerMessageID: post.message.id,
                rootMessageID: post.message.id, runID: UUID().uuidString, hopCount: 0, selectedProjects: projects
            )
            provider = try LocalAgentChatToolProvider(
                store: store, context: context, progressiveCommunication: true,
                documentDraftDirectoryURL: url.deletingLastPathComponent().appendingPathComponent("drafts")
            )
        }

        func read(_ index: Int, offset: Int = 0, limit: Int = 12_000, forged: Bool = false) async throws -> NativeJSONValue {
            let ref = await provider.references.messageReference(roomID: message.roomID, messageID: message.id)
            let file = await provider.references.attachmentReference(
                roomID: message.roomID, messageID: message.id, attachmentID: message.attachmentItems[index].id
            )
            let args: NativeJSONValue = .object([
                "message_ref": .string(ref), "attachment_ref": .string(forged ? "forged" : file),
                "offset": .number(Double(offset)), "limit": .number(Double(limit))
            ])
            let outcome = try await provider.execute(.init(
                id: UUID().uuidString, name: "chat_read_attachment", arguments: args.canonicalJSONString
            ))
            XCTAssertFalse(outcome.content.contains("AgentGroupChatAttachments/"))
            XCTAssertFalse(outcome.content.contains("chatos-document-"))
            return try JSONDecoder().decode(NativeJSONValue.self, from: Data(outcome.content.utf8))
        }
    }

    func testWordAttachmentsWithoutPluginReturnPagedBodyAndCheckIntegrity() async throws {
        let url = databaseURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let text = "第一行中文第二行内容"
        let doc = try wordData(text, type: .docFormat)
        let docx = try wordData(text, type: .officeOpenXML)
        let chat = try await DocumentChat(url: url, files: [
            ("旧版.doc", doc), ("新版.DOCX", docx), ("other.bin", Data([0, 1, 255])),
            ("broken.docx", Data([0, 1, 2])), ("readme.txt", Data(text.utf8))
        ])
        let forged = try await chat.read(0, forged: true)
        XCTAssertEqual(forged.jsonObject?["error"]?.jsonObject?["code"], .string("invalid_attachment_ref"))
        for index in [0, 1, 4] {
            let first = try await chat.read(index, limit: 3)
            XCTAssertEqual(first.jsonObject?["content"], .string("第一行"))
            XCTAssertEqual(first.jsonObject?["next_offset"], .number(3))
            XCTAssertEqual(first.jsonObject?["has_more"], .bool(true))
            let next = try await chat.read(index, offset: 3)
            XCTAssertEqual(next.jsonObject?["content"], .string("中文第二行内容"))
            XCTAssertEqual(next.jsonObject?["next_offset"], .null)
            XCTAssertEqual(next.jsonObject?["has_more"], .bool(false))
        }
        let other = try await chat.read(2)
        XCTAssertEqual(other.jsonObject?["content"], .null)
        XCTAssertEqual(other.jsonObject?["multimodal_on_trigger"], .bool(false))
        let broken = try await chat.read(3)
        XCTAssertEqual(broken.jsonObject?["error"]?.jsonObject?["code"], .string("attachment_extraction_failed"))

        let payload = try await chat.store.messageAttachment(
            ownerUserID: "alice", roomID: chat.message.roomID, messageID: chat.message.id,
            attachmentID: chat.message.attachmentItems[0].id
        )
        try Data(repeating: 1, count: doc.count).write(to: XCTUnwrap(payload).localFileURL)
        let tampered = try await chat.read(0)
        XCTAssertEqual(tampered.jsonObject?["error"]?.jsonObject?["field"], .string("attachment.data"))
    }

    func testDocumentPluginSeesSingleSnapshotAndReportsExtractionLimits() async throws {
        let url = databaseURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let bytes = Data([0, 2, 3, 4])
        var chat = try await DocumentChat(url: url, files: [("账单.xlsx", bytes), ("other.pdf", Data([1, 2]))])
        let unavailable = try await chat.read(0)
        XCTAssertEqual(unavailable.jsonObject?["error"]?.jsonObject?["code"], .string("attachment_extraction_failed"))
        let digest = NativePluginHash.sha256(bytes)
        chat.provider.documentPlugin = { root, path in
            XCTAssertEqual(path, "source.xlsx")
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), [path])
            XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent(path)), bytes)
            return .init(#"{"structuredContent":{"source":{"sha256":"\#(digest)"},"sections":[{"kind":"sheet","index":1,"name":"费用","text":"A1 余额"}],"truncated":true}}"#)
        }
        let result = try await chat.read(0)
        XCTAssertEqual(result.jsonObject?["content"], .string("[费用]\nA1 余额"))
        XCTAssertEqual(result.jsonObject?["has_more"], .bool(false))
        XCTAssertEqual(result.jsonObject?["extraction_truncated"], .bool(true))
        chat.provider.documentPlugin = { _, _ in throw CancellationError() }
        let page = try await chat.read(0, offset: 5, limit: 2)
        XCTAssertEqual(page.jsonObject?["content"], .string("A1"))
        XCTAssertEqual(page.jsonObject?["next_offset"], .number(7))
        do {
            _ = try await chat.read(1)
            XCTFail("Cancellation must propagate")
        } catch is CancellationError {}
    }

    func testLongWordAttachmentCanPagePastPluginLimit() async throws {
        let url = databaseURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let text = String(repeating: "长文档", count: 11_000) + "末段"
        let bytes = try wordData(text, type: .officeOpenXML)
        let digest = NativePluginHash.sha256(bytes)
        var chat = try await DocumentChat(url: url, files: [("long.docx", bytes)])
        chat.provider.documentPlugin = { _, _ in
            .init(#"{"structuredContent":{"source":{"sha256":"\#(digest)"},"sections":[{"kind":"document","index":1,"text":"长文档"}],"truncated":true}}"#)
        }
        let first = try await chat.read(0)
        XCTAssertEqual(first.jsonObject?["extracted_by"], .string("textutil"))
        XCTAssertEqual(first.jsonObject?["next_offset"], .number(12_000))
        XCTAssertEqual(first.jsonObject?["extraction_truncated"], .bool(false))
        let last = try await chat.read(0, offset: 33_000)
        XCTAssertEqual(last.jsonObject?["content"], .string("末段"))
        XCTAssertEqual(last.jsonObject?["has_more"], .bool(false))
    }

    func testDirectChatUsesInstalledDocumentPluginForWord() async throws {
        guard let path = ProcessInfo.processInfo.environment["CHATOS_DOCUMENT_TEST_PACKAGE_ROOT"] else {
            throw XCTSkip("Provide an unpacked Document plugin to exercise the native sandbox")
        }
        let url = databaseURL()
        let root = url.deletingLastPathComponent()
        defer { try? FileManager.default.removeItem(at: root) }
        let installation = URL(fileURLWithPath: path, isDirectory: true)
        let manifest = try NativePluginManifestLoader.loadManifest(from: installation.appendingPathComponent("chatos.plugin.json"))
        var record = try nativePluginTestRecord(installationURL: installation, version: manifest.version)
        record.pluginKey = NativeDocumentPluginIdentity.marketplaceKey
        let text = "附件正文测试"
        var chat = try await DocumentChat(url: url, files: [
            ("old.doc", try wordData(text, type: .docFormat)), ("new.docx", try wordData(text, type: .officeOpenXML))
        ])
        let stateURL = root.appendingPathComponent("state.json")
        var state = NativeConnectorPersistentState.empty
        state.user = .init(id: "alice", username: "alice", displayName: nil, role: "user")
        state.deviceID = "device-1"
        state.installedPluginIDs = [record.pluginID]
        state.installedPluginRecords = [record.pluginID: record]
        try JSONEncoder().encode(state).write(to: stateURL)
        let service = try NativeLocalConnectorService(
            configuration: .init(gatewayBaseURL: URL(string: "http://127.0.0.1:1")!, stateURL: stateURL),
            ticketProvider: AgentPluginTestTicketProvider()
        )
        let options = try await service.installedAgentPlugins(ownerUserID: "alice").map {
            LocalAgentTodoPluginOption(pluginID: $0.pluginID, componentKey: $0.componentKey,
                                       displayName: $0.displayName, description: $0.description, pluginKey: $0.pluginKey,
                                       releaseID: $0.releaseID, version: $0.version, artifactSHA256: $0.artifactSHA256)
        }
        let context = chat.provider.context
        let broker = try XCTUnwrap(NativeAgentCapabilityToolProvider.directChat(
            service: service, context: context, profile: chat.profile, member: .init(
                ownerUserID: "alice", roomID: context.roomID, agentID: chat.profile.id,
                draft: .init(role: "assistant"), joinedAtUnixMs: 1
            ), catalog: options
        ))
        let authorized = await broker.options
        chat.provider.documentPlugin = try XCTUnwrap(ChatAttachmentDocument.authorizedPlugin(
            service: service, context: context, options: authorized
        ))
        for (index, reader) in ["textutil", "document_extract_text"].enumerated() {
            let result = try await chat.read(index)
            XCTAssertEqual(result.jsonObject?["extracted_by"], .string(reader))
            XCTAssertEqual(result.jsonObject?["content"], .string(text))
            XCTAssertEqual(result.jsonObject?["extraction_truncated"], .bool(false))
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("LocalAgent/ConversationWorkspaces").path))
    }
}
