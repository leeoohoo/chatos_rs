@testable import ChatOSConnector
import ChatOSCore
import Foundation
import XCTest

final class DirectTaskRemoteTargetTests: XCTestCase {
    typealias Target = DirectTaskRemoteTarget
    typealias Turn = Target.PriorTurn

    private func record(_ name: String, owner: String = "alice", updated: Int64 = 20) -> LocalRemoteConnectionRecord {
        .init(connectionID: "id-\(name)", ownerUserID: owner, name: name, host: "\(name).invalid", port: 22,
              username: "fixture", authenticationType: "password", hasPassword: true, hasPrivateKeyPath: false,
              hasCertificatePath: false, defaultRemotePath: nil, hostKeyPolicy: "strict", localConnectorDeviceID: "device",
              localConnectorWorkspaceID: "workspace", jumpEnabled: false, jumpConnectionID: nil, jumpHost: nil,
              jumpPort: nil, jumpUsername: nil, hasJumpPrivateKeyPath: false, hasJumpCertificatePath: false,
              hasJumpPassword: false, lastActiveAtUnixMs: nil, version: 7, updatedAtUnixMs: updated)
    }

    private func turn(_ message: String, _ bindings: [Turn.Binding] = []) -> Turn {
        .init(message: message, createdAtUnixMs: 30, bindings: bindings)
    }

    private func follow(_ turns: [Turn], label: String = "stage", message: String = "再查一下",
                        connections: [LocalRemoteConnectionRecord]? = nil) throws -> Target {
        try Target.resolve(label, message: message, owner: "alice",
                           connections: connections ?? [record("stage"), record("backup")],
                           projectID: "a", history: { _ in turns })
    }

    func testNewestServerWinsAndAmbiguousHistoryCannotSelectAnOlderOne() throws {
        let older = turn("查一下stage服务器")
        let newer = turn("换成 backup")
        XCTAssertThrowsError(try follow([older], message: "改查backup"))
        XCTAssertThrowsError(try follow([newer, older]))
        XCTAssertThrowsError(try follow([turn("stage 和 backup"), older]))
        XCTAssertEqual(try follow([newer, older], label: "BACKUP").id, "id-backup")
        XCTAssertEqual(try follow([newer], message: "改回stage").id, "id-stage")
    }

    func testHistoryRequiresExactUserLabelAndUnchangedOwnedConnection() throws {
        let exact = turn("检查一下stage")
        XCTAssertEqual(try follow([turn("Check stage.")]).id, "id-stage")
        XCTAssertThrowsError(try follow([turn("Check stage.other.")]))
        for text in ["stage-11", "stage.invalid", "/stage/config", "name@stage", "stage_1"] {
            XCTAssertThrowsError(try follow([turn(text)]))
        }
        XCTAssertThrowsError(try follow([exact], label: "stage.invalid"))
        XCTAssertThrowsError(try follow([exact], connections: []))
        XCTAssertThrowsError(try follow([exact], connections: [record("stage", owner: "bob")]))
        XCTAssertThrowsError(try follow([exact], connections: [record("stage", updated: 31)]))
        XCTAssertThrowsError(try follow([exact], connections: [record("stage"), record("stage")]))
        XCTAssertEqual(try follow([turn("查 stage.invalid")], label: "stage.invalid").id, "id-stage")
    }

    func testPriorReceiptCannotSwitchProjectConnectionOrVersion() throws {
        let target = Target(id: "id-stage", version: 7)
        let pinned = Turn.Binding(target: target, projectID: "a", label: "stage")
        let earlier = turn("查stage", [pinned])
        XCTAssertEqual(try follow([earlier]), target)
        XCTAssertEqual(try follow([turn("继续", [pinned])]), target)
        XCTAssertThrowsError(try follow([turn("继续", [pinned])], label: "stage.invalid"))
        let legacy = Turn.Binding(target: target, projectID: "a")
        XCTAssertEqual(try follow([turn("查stage", [legacy])]), target)
        for changed in [Turn.Binding(target: target, projectID: "b"),
                        .init(target: .init(id: "old-id", version: 7), projectID: "a"),
                        .init(target: .init(id: "id-stage", version: 6), projectID: "a")] {
            XCTAssertThrowsError(try follow([turn("查stage", [changed]), earlier]))
        }
        let second = Turn.Binding(target: .init(id: "id-backup", version: 1), projectID: "a")
        XCTAssertThrowsError(try follow([turn("查stage", [pinned, second]), earlier]))
    }

    func testAssistantAndLaterMessagesCannotSupplyServerAndPersistedPinIsRechecked() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("direct-target-\(UUID())")
        defer { try? FileManager.default.removeItem(at: folder) }
        let service = NativeAgentGroupChatService(databaseURL: folder.appendingPathComponent("chat.db"))
        let store = try await service.store()
        let agent = try await store.createAgent(ownerUserID: "alice", draft: .init(
            name: "Agent", rolePrompt: "Read", modelConfigID: "model"
        ))
        let room = try await store.openHumanAgentDirect(ownerUserID: "alice", agentID: agent.id)
        func post(_ text: String) async throws -> (LocalAgentChatRunContext, ProjectAgentMessage) {
            let result = try await store.postMessage(ownerUserID: "alice", roomID: room.id, draft: .init(
                senderKind: .human, senderID: "alice", content: text, selectedProjects: []
            ))
            let context = try LocalAgentChatRunContext(
                ownerUserID: "alice", projectID: room.projectID, roomID: room.id, agentID: agent.id,
                deliveryID: XCTUnwrap(result.deliveries.first?.id), triggerMessageID: result.message.id,
                rootMessageID: result.message.id, runID: UUID().uuidString, hopCount: 0, selectedProjects: []
            )
            return (context, result.message)
        }
        _ = try await store.postMessage(ownerUserID: "alice", roomID: room.id, draft: .init(
            senderKind: .agent, senderID: agent.id, content: "stage", selectedProjects: []
        ))
        let (initial, message) = try await post("继续")
        let (named, _) = try await post("检查 stage")
        func lookup(_ context: LocalAgentChatRunContext, _ trigger: ProjectAgentMessage) async throws -> Target {
            try await store.resolveDirectRemoteTarget("stage", context: context, trigger: trigger,
                                                      project: nil, connections: [record("stage")])
        }
        do {
            _ = try await lookup(initial, message)
            XCTFail("Neither the assistant nor a message after the trigger can select a server")
        } catch Target.ResolutionError.notNamed {}
        try await store.saveDirectTaskRequest(.init(
            graphID: "test", source: named, project: nil, computerFileReadWrite: false, signature: "test",
            command: .object([:]), remoteTarget: .init(id: "id-stage", version: 6), remoteLabel: "stage"
        ))
        let (next, followUp) = try await post("现在呢")
        do {
            _ = try await lookup(next, followUp)
            XCTFail("A changed connection cannot be silently rebound")
        } catch Target.ResolutionError.changed {}
    }
}
