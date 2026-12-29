import ChatOSAgentRuntime
@testable import ChatOSConnector
import ChatOSCore
import Foundation
import XCTest

extension LocalAgentDirectProjectCommunicationTests {
    func verifyProjectDocument(
        host: DirectTaskHostStub, service: NativeAgentGroupChatService,
        tasks: NativeLocalAgentDirectProjectTasks, projects: NativeLocalProjectsService,
        connector: NativeLocalConnectorService, context: LocalAgentChatRunContext, root: URL
    ) async throws {
        let store = try await service.store()
        let owner = context.ownerUserID
        let file = root.appendingPathComponent("Beta/report.md")
        let text = "# 检查结果\r\n" + String(repeating: "正文保留原始换行和格式  \r\n", count: 2_000) + "最后一行"
        try text.write(to: file, atomically: true, encoding: .utf8)
        try "另一个项目".write(to: root.appendingPathComponent("Alpha/report.md"), atomically: true, encoding: .utf8)
        await host.finish(summary: "See report.md")
        try await tasks.drain(ownerUserID: owner)
        let wake = try await claimResult(context, store: store)
        let skills = ProductToolSkillSession()
        var providers: [any AgentToolProvider] = [LocalAgentDirectProjectTools(
            context: wake, projectsService: projects, connector: connector, productSkills: skills, taskService: tasks
        )]
        let server = LocalAgentRelayMCPServer(service: service)
        let relay = try await server.connect(context: wake, progressiveCommunication: true, productSkillSession: skills)
        let chat = relay.bindingProjectDocuments(in: &providers)
        let registry = try await AgentToolProviderRegistry(providers: [chat] + providers)
        let disclosure = try await LocalAgentCommunicationToolDisclosure(
            registry: registry, chat: chat, saved: .init(names: LocalAgentCommunicationToolDisclosure.coreNames)
        )
        _ = try await disclosure.restore()
        func call(_ name: String, _ arguments: String = "{}") async throws -> AgentToolOutcome {
            try await disclosure.execute(.init(id: UUID().uuidString, name: name, arguments: arguments))
        }
        let inbox = try await call("chat_read_inbox")
        XCTAssertTrue(inbox.content.contains("See report.md"), inbox.content)
        _ = try await call("agent_skill_activate", #"{"skill_ref":"product-skill:chatos-project-read","tool_names":["read_file_range"]}"#)
        let read = try await call("read_file_range", #"{"project_slot":2,"path":"report.md","start_line":1,"end_line":1}"#)
        XCTAssertFalse(read.content.contains("最后一行"))
        struct Read: Decodable { let project_file_ref: String }
        let result = try JSONDecoder().decode([Read].self, from: Data(read.content.utf8))
        let ref = try XCTUnwrap(result.first?.project_file_ref)
        let old = try await server.connect(context: context, progressiveCommunication: true)
        let outside = await old.references.projectFileAuthority(reference: ref)
        XCTAssertNil(outside)
        _ = try await call("agent_skill_activate", #"{"skill_ref":"product-skill:chatos-collaboration-messaging","tool_names":["chat_document_create"]}"#)
        let args = #"{"name":"report.md","title":"检查结果","project_file_ref":"\#(ref)"}"#
        let mixed = try await call("chat_document_create", String(args.dropLast()) + #","markdown":"other"}"#)
        XCTAssertTrue(mixed.isError)
        try "changed after review".write(to: file, atomically: true, encoding: .utf8)
        let stale = try await call("chat_document_create", args)
        XCTAssertTrue(stale.isError)
        try text.write(to: file, atomically: true, encoding: .utf8)
        let prepared = try await call("chat_document_create", args)
        XCTAssertFalse(prepared.isError, prepared.content)
        XCTAssertFalse(prepared.content.contains("最后一行"))
        struct Prepared: Decodable { let document_ref: String }
        let doc = try JSONDecoder().decode(Prepared.self, from: Data(prepared.content.utf8))
        let denied = await chat.references.reserveDocuments(
            references: [doc.document_ref], targetRoomID: "another-room", callID: "other"
        )
        guard case .invalid = denied else { return XCTFail("Original must stay in its source chat") }
        let sent = try await call("chat_send_message", #"{"content":"检查结果见附件","document_refs":["\#(doc.document_ref)"]}"#)
        XCTAssertFalse(sent.isError, sent.content)
        let messages = try await store.listMessages(ownerUserID: owner, roomID: wake.roomID)
        let reply = try XCTUnwrap(messages.first { $0.content == "检查结果见附件" })
        let attachment = try XCTUnwrap(reply.attachmentItems.first)
        let payload = try await store.messageAttachment(
            ownerUserID: owner, roomID: wake.roomID, messageID: reply.id, attachmentID: attachment.id
        )
        XCTAssertEqual(try Data(contentsOf: XCTUnwrap(payload).localFileURL), Data(text.utf8))
        let inline = try await call("chat_document_create", #"{"name":"short","title":"独立说明","markdown":"补充说明"}"#)
        XCTAssertFalse(inline.isError, inline.content)
        let page = "<!doctype html><p>Beta preview</p>"
        let demo = root.appendingPathComponent("Beta/demo.html")
        try page.write(to: demo, atomically: true, encoding: .utf8)
        for invalid in [
            #"{"format":"html","path":"demo.html"}"#,
            #"{"format":"html","project_slot":1,"path":"../Beta/demo.html"}"#,
            #"{"format":"html","project_slot":3,"path":"demo.html"}"#
        ] {
            let failure = try await call("chat_media_create", invalid)
            XCTAssertTrue(failure.isError)
        }
        let media = try await call("chat_media_create", #"{"format":"html","project_slot":2,"path":"demo.html"}"#)
        XCTAssertFalse(media.isError, media.content)
        let preview = try JSONDecoder().decode(Prepared.self, from: Data(media.content.utf8))
        try FileManager.default.removeItem(at: demo)
        let delivered = try await call("chat_send_message", #"{"content":"Preview","document_refs":["\#(preview.document_ref)"]}"#)
        XCTAssertFalse(delivered.isError, delivered.content)
        let updated = try await store.listMessages(ownerUserID: owner, roomID: wake.roomID)
        let previewMessage = try XCTUnwrap(updated.first { $0.content == "Preview" })
        let html = try XCTUnwrap(previewMessage.attachmentItems.first)
        XCTAssertEqual(html.mimeType, "text/html")
        let archived = try await store.messageAttachment(
            ownerUserID: owner, roomID: wake.roomID, messageID: previewMessage.id, attachmentID: html.id
        )
        XCTAssertEqual(try Data(contentsOf: XCTUnwrap(archived).localFileURL), Data(page.utf8))
        let count = await host.creates
        XCTAssertEqual(count, 1)
    }
}
