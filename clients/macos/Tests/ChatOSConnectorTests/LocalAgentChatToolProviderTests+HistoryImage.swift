import ChatOSAgentRuntime
@testable import ChatOSConnector
import ChatOSCore
import Foundation
import XCTest

extension LocalAgentChatToolProviderTests {
    func testHistoricalImageRequiresSameRoomProjectAndIssuedReferences() async throws {
        let url = databaseURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let store = try PostgresAgentGroupChatStore(databaseURL: url)
        let agent = try await store.createAgent(
            ownerUserID: "alice", draft: .init(name: "Agent", rolePrompt: "Review", modelConfigID: "test")
        )
        let room = try await store.openHumanAgentDirect(ownerUserID: "alice", agentID: agent.id)
        let project = ProjectAgentMessageProject(id: "alpha", name: "Alpha")
        let other = ProjectAgentMessageProject(id: "beta", name: "Beta")
        let data = Data([137, 80, 78, 71, 13, 10, 26, 10, 0])
        let original = try await store.postMessage(ownerUserID: "alice", roomID: room.id, draft: .init(
            senderKind: .human, senderID: "alice", content: "截图", attachments: [
                .init(name: "screen.png", mimeType: "image/png", kind: .image, origin: .pastedImage, data: data)
            ], selectedProjects: [project]
        )).message
        let attachmentID = try XCTUnwrap(original.attachmentItems.first?.id)
        for selected in [[project], [other], []] {
            let post = try await store.postMessage(ownerUserID: "alice", roomID: room.id, draft: .init(
                senderKind: .human, senderID: "alice", content: "再看一下", selectedProjects: selected
            ))
            let context = try LocalAgentChatRunContext(
                ownerUserID: "alice", projectID: room.projectID, roomID: room.id, agentID: agent.id,
                deliveryID: XCTUnwrap(post.deliveries.first?.id), triggerMessageID: post.message.id,
                rootMessageID: post.message.id, runID: UUID().uuidString, hopCount: 0, selectedProjects: selected
            )
            let provider = try LocalAgentChatToolProvider(
                store: store, context: context, progressiveCommunication: true,
                documentDraftDirectoryURL: url.deletingLastPathComponent().appendingPathComponent(UUID().uuidString)
            )
            let ref = await provider.references.messageReference(roomID: room.id, messageID: original.id)
            let fileRef = await provider.references.attachmentReference(
                roomID: room.id, messageID: original.id, attachmentID: attachmentID
            )
            func read(_ file: String) async throws -> AgentToolOutcome {
                try await provider.execute(.init(
                    id: "read", name: "chat_read_attachment",
                    arguments: try toolArguments(["message_ref": ref, "attachment_ref": file])
                ))
            }
            let rejected = try await read("forged")
            XCTAssertTrue(rejected.isError)
            XCTAssertNil(rejected.modelImage)
            let outcome = try await read(fileRef)
            if selected == [project] {
                XCTAssertFalse(outcome.isError, outcome.content)
                let image = try XCTUnwrap(outcome.modelImage)
                XCTAssertEqual(try Data(contentsOf: image.localFileURL), data)
                XCTAssertFalse(outcome.content.contains(data.base64EncodedString()))
                XCTAssertFalse(outcome.content.contains(image.localFileURL.path))
            } else {
                XCTAssertTrue(outcome.isError)
                XCTAssertNil(outcome.modelImage)
            }
        }
    }
}
