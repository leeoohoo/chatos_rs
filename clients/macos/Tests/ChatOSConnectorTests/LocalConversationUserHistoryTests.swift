@testable import ChatOSConnector
import ChatOSCore
import Foundation
import Testing

struct LocalConversationUserHistoryTests {
    func request(_ texts: [String], on turn: Int? = nil, guidance: String? = nil) async throws -> String {
        let index = turn ?? texts.count - 1
        let host = HistoryHost(texts: texts, guidance: guidance)
        return try await NativeLocalAgentPluginInstallerToolExecutor.installerRequest(
            client: .init(host: host), owner: "owner", conversationID: "chat",
            turnID: "t\(index)", runID: "r\(index)", installing: true
        )
    }

    @Test func readsLocalUserMessagesAcrossPagesAndHonorsLatestInstructions() async throws {
        let original = "帮我更新 Example"
        let more = Array(repeating: "继续", count: 20)
        #expect(try await request([original, ""] + more) == original)
        #expect(try await request([original, "先不要更新了", "继续"]) == "继续")
        #expect(try await request([original, "换个话题", "重试"]) == "重试")
        #expect(try await request([original, "继续"], guidance: "取消") == "取消")
        #expect(try await request([original], guidance: "继续") == original)
        #expect(try await request(["继续"]) == "继续")
        #expect(try await request([original, "https://github.com/org/other", "继续"]) == "继续")
        await #expect(throws: NativeLocalAgentPlatformToolError.self) {
            try await request([original, "取消"], on: 0)
        }
    }

    @Test func scoutUsesOnlyEarlierUploadsForTheSelectedPluginAndProject() async throws {
        let host = HistoryHost(texts: ["old", "new", "other plugin", "now", "later"], scout: true)
        let client = NativeLocalAgentConversationClient(host: host)
        let key = NativeDesignScoutBindings.Key(owner: "owner", project: "p", run: "r3")
        let assets = NativeDesignScoutAssets(
            attachments: [], vault: .init(rootURL: FileManager.default.temporaryDirectory),
            client: client, owner: "owner", conversation: "chat",
            historyScope: .init(key: key, turnID: "t3", messageID: "m3")
        )
        let matches = try await assets.resolve(names: ["logo.png", "private.png"])
        #expect(matches.map(\.attachmentID) == ["a1"])
        let current = NativeDesignScoutAssets(
            attachments: [.init(attachmentID: "now", displayName: "logo.png", mediaType: "image/png",
                                byteSize: 1, sha256: "0", authorizedLocalRef: "local")],
            vault: assets.vault, client: client, owner: "owner", conversation: "chat",
            historyScope: assets.historyScope
        )
        let fresh = try await current.resolve(names: ["logo.png"])
        #expect(fresh.map(\.attachmentID) == ["now"])
        await #expect(throws: NativeLocalAgentHostError.self) {
            try await NativeDesignScoutAssets(
                attachments: [], vault: assets.vault, client: client, owner: "owner", conversation: "chat",
                historyScope: .init(key: .init(owner: "owner", project: "other", run: "r3"),
                                    turnID: "t3", messageID: "m3")
            ).resolve(names: ["logo.png"])
        }
    }
}

private actor HistoryHost: LocalAgentHostClientServicing {
    let texts: [String]
    let guidance: String?
    let scout: Bool

    init(texts: [String], guidance: String? = nil, scout: Bool = false) {
        self.texts = texts
        self.guidance = guidance
        self.scout = scout
    }

    func start(ownerUserID: String) async throws {}
    func stop() async {}
    func request(command: Data) async throws -> Data {
        let input = try JSONDecoder().decode([String: LocalAgentJSONValue].self, from: command)
        let indexOnly = input["type"] == .string("get_conversation_context")
        let ids: [LocalAgentJSONValue] = if case .array(let values)? = input["local_turn_ids"] { values } else { [] }
        guard indexOnly || (input["type"] == .string("get_conversation_history") && !ids.isEmpty)
        else { throw NativeLocalAgentHostError.invalidResponse }
        let conversation: [String: Any] = [
            "conversation_id": "chat", "owner_user_id": "owner", "title": "Chat", "version": 3,
            "created_at_unix_ms": 1, "updated_at_unix_ms": 100,
            "resource": ["kind": scout ? "project" : "contact",
                         "resource_id": scout ? "p" : WorkspaceSystemContact.pluginInstallerID],
        ]
        var turns = [[String: Any]](), messages = [[String: Any]](), attachments = [[String: Any]]()
        for (i, text) in texts.enumerated() where indexOnly || ids.contains(.string("t\(i)")) {
            turns.append([
                "conversation_id": "chat", "turn_id": "t\(i)", "user_message_id": "m\(i)", "run_id": "r\(i)",
                "status": "running", "created_at_unix_ms": i, "updated_at_unix_ms": i,
            ])
            if indexOnly { continue }
            let metadata = ["explicit_capability_selection": [
                "plugin_key": i == 2 ? "other" : NativeDesignScoutIdentity.marketplaceKey,
                "component_key": NativeDesignScoutIdentity.componentKey,
            ]]
            func add(_ role: String, _ id: String, _ content: String, _ ordinal: Int) {
                messages.append([
                    "conversation_id": "chat", "turn_id": "t\(i)", "message_id": id, "ordinal": ordinal,
                    "role": role, "content": ["text": content], "metadata": metadata, "created_at_unix_ms": i,
                ])
            }
            add("user", "m\(i)", text, 3 * i + 1)
            add("assistant", "bot\(i)", "帮我更新 Other", 3 * i + 2)
            if let guidance, i == texts.count - 1 { add("user", "guide", guidance, 3 * i + 3) }
            if scout {
                attachments.append([
                    "conversation_id": "chat", "turn_id": "t\(i)", "message_id": "m\(i)", "ordinal": 1,
                    "attachment_id": "a\(i)", "display_name": i == 2 ? "private.png" : "logo.png",
                    "media_type": "image/png", "byte_size": 1, "sha256": "0", "authorized_local_ref": "ref\(i)",
                    "metadata": [:] as [String: String], "created_at_unix_ms": i,
                ])
            }
        }
        let detail: [String: Any] = [
            "conversation": conversation, "turns": turns, "messages": messages, "attachments": attachments,
        ]
        return try JSONSerialization.data(withJSONObject: [
            "type": indexOnly ? "conversation" : "conversation_history", indexOnly ? "conversation" : "page": detail,
        ] as [String: Any])
    }
}
