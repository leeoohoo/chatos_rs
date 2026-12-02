import ChatOSCore
import CryptoKit
import Foundation

actor NativeDesignScoutBindings {
    static let shared = NativeDesignScoutBindings()

    struct Key: Hashable, Sendable {
        let owner: String
        let project: String
        let run: String
    }

    private struct Entry {
        let selection: PluginDesignSelection
        let lastUsed: Date
    }

    private var entries: [Key: Entry] = [:]
    private var previews: [Key: NativeDesignScoutPreview] = [:]
    private var assets: [Key: NativeDesignScoutAssets] = [:]
    private var inherited: Set<Key> = []
    private var active: Set<Key> = []

    func begin(_ key: Key) -> Bool { active.insert(key).inserted }

    func end(_ key: Key) { active.remove(key) }

    func preview(for key: Key) -> NativeDesignScoutPreview? { previews[key] }

    func setAssets(_ mount: NativeDesignScoutAssets, for key: Key) { assets[key] = mount }

    func assetMount(for key: Key) -> NativeDesignScoutAssets? { assets[key] }

    func inherit(from sourceRunID: String, to key: Key) {
        guard sourceRunID != key.run, inherited.insert(key).inserted else { return }
        let source = Key(owner: key.owner, project: key.project, run: sourceRunID)
        if entries[key] == nil { set(selection(for: source), for: key) }
        if assets[key] == nil { assets[key] = assets[source] }
    }

    func setPreview(_ preview: NativeDesignScoutPreview?, for key: Key) async {
        let previous = previews.removeValue(forKey: key)
        previews[key] = preview
        await previous?.close()
    }

    func release(runID: String) async {
        inherited = inherited.filter { $0.run != runID }
        for key in entries.keys.filter({ $0.run == runID }) { entries.removeValue(forKey: key) }
        for key in assets.keys.filter({ $0.run == runID }) { assets.removeValue(forKey: key) }
        for key in previews.keys.filter({ $0.run == runID }) { await setPreview(nil, for: key) }
    }

    func release(owner: String) async {
        let keys = Set(entries.keys).union(assets.keys).union(previews.keys).union(inherited)
        for runID in Set(keys.filter({ $0.owner == owner }).map(\.run)) { await release(runID: runID) }
    }

    func selection(for key: Key) -> PluginDesignSelection? {
        guard let entry = entries[key], Date().timeIntervalSince(entry.lastUsed) < 86_400 else {
            entries.removeValue(forKey: key)
            return nil
        }
        entries[key] = Entry(selection: entry.selection, lastUsed: Date())
        return entry.selection
    }

    func set(_ selection: PluginDesignSelection?, for key: Key) {
        if let selection, selection.isValid {
            if entries.count >= 256 {
                let cutoff = Date().addingTimeInterval(-86_400)
                entries = entries.filter { $0.value.lastUsed >= cutoff }
                if entries.count >= 256, let oldest = entries.min(by: { $0.value.lastUsed < $1.value.lastUsed })?.key {
                    entries.removeValue(forKey: oldest)
                }
            }
            entries[key] = Entry(selection: selection, lastUsed: Date())
        } else {
            entries.removeValue(forKey: key)
        }
    }
}

struct NativeDesignScoutAssets: Sendable {
    let attachments: [LocalAgentConversationAttachmentSpec]
    let vault: NativeLocalAgentAttachmentVault
    let client: NativeLocalAgentConversationClient
    let owner: String
    let conversation: String

    func read(names: Set<String>) async throws -> [NativeJSONValue] {
        var total: UInt64 = 0
        var result: [NativeJSONValue] = []
        for name in names.sorted() {
            let matches = attachments.filter { $0.displayName == name }
            guard matches.count == 1, let spec = matches.first else {
                throw NativePluginRuntimeError.invalidRequest("请使用当前消息中唯一的附件名称。")
            }
            total += spec.byteSize
            guard spec.byteSize <= 1_000_000, total <= 4_000_000 else {
                throw NativePluginRuntimeError.invalidRequest("每个站点附件最多 1 MB，每批附件最多 4 MB。")
            }
            guard let record = try await client.attachment(
                ownerUserID: owner, conversationID: conversation, authorizedLocalRef: spec.authorizedLocalRef
            ), record.sha256 == spec.sha256, record.byteSize == spec.byteSize else {
                throw NativePluginRuntimeError.invalidRequest("当前消息的附件不可用。")
            }
            let source = try await vault.verifiedFile(record, ownerUserID: owner, conversationID: conversation)
            let data = try Data(contentsOf: source.url, options: .mappedIfSafe)
            let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
            guard data.count == Int(spec.byteSize), digest == record.sha256 else {
                throw NativePluginRuntimeError.invalidRequest("附件已变化，请重新添加。")
            }
            result.append(.object(["name": .string(name), "base64": .string(data.base64EncodedString())]))
        }
        return result
    }
}

extension PluginDesignSelection {
    init?(scoutJSON value: NativeJSONValue) {
        guard let fields = value.jsonObject,
              let id = fields["id"]?.jsonString, let revision = fields["revision"]?.jsonString,
              let version = fields["version"]?.jsonString else { return nil }
        self.init(id: id, revision: revision, version: version, target: fields["target"]?.jsonString)
        guard isValid else { return nil }
    }

    var scoutJSON: NativeJSONValue {
        var fields: [String: NativeJSONValue] = [
            "id": .string(id), "revision": .string(revision), "version": .string(version),
        ]
        if let target { fields["target"] = .string(target) }
        return .object(fields)
    }
}
