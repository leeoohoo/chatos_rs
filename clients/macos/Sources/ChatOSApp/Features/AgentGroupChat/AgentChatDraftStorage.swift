import ChatOSCore
import CryptoKit
import Foundation

/// A private directory per account and room, alongside the local conversation store.
/// The manifest is replaced atomically after all new attachments have been written.
/// Typing only rewrites the manifest, even when a draft contains large files.
actor AgentChatDraftStorage {
    typealias Submission = AgentChatComposerState.Submission
    struct Snapshot: Sendable {
        var current: Submission?
        var pending: Submission?
        var unsent: [Submission]
    }

    private struct Record: Codable {
        let text: String
        let mentions: Set<String>
        let projects: Set<String>
        let attachments: [String]
        let id: UUID
        let checkAttachments: Bool?
    }

    private struct Manifest: Codable {
        let current: Record?
        let pending: Record?
        let unsent: [Record]
    }

    static let shared = AgentChatDraftStorage()

    nonisolated static func directory(root: URL, owner: String, room: String) -> URL {
        root.appendingPathComponent(key(owner), isDirectory: true)
            .appendingPathComponent(key(room), isDirectory: true)
    }

    private nonisolated static func key(_ value: String) -> String {
        SHA256.hash(data: Data(value.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    func read(_ directory: URL) throws -> Snapshot? {
        let file = directory.appendingPathComponent("draft.plist")
        let data: Data
        do { data = try Data(contentsOf: file) }
        catch CocoaError.fileReadNoSuchFile { return nil }
        let decoder = PropertyListDecoder()
        let manifest = try decoder.decode(Manifest.self, from: data)
        func load(_ record: Record) throws -> Submission {
            var checkAttachments = record.checkAttachments == true
            let attachments = try record.attachments.compactMap { id -> ConversationAttachmentDraft? in
                let file = directory.appendingPathComponent(Self.key(id))
                let attachment: Attachment
                do { attachment = try decoder.decode(Attachment.self, from: Data(contentsOf: file)) }
                catch CocoaError.fileReadNoSuchFile {
                    checkAttachments = true
                    return nil
                }
                return ConversationAttachmentDraft(id: id, name: attachment.name, mimeType: attachment.mimeType,
                    kind: attachment.kind, origin: attachment.origin, data: attachment.data)
            }
            return Submission(text: record.text, attachments: attachments, mentions: record.mentions,
                              projects: record.projects, id: record.id, checkAttachments: checkAttachments)
        }
        return try Snapshot(current: manifest.current.map(load), pending: manifest.pending.map(load),
                            unsent: manifest.unsent.map(load))
    }

    private struct Attachment: Codable {
        let name: String
        let mimeType: String
        let kind: ConversationAttachmentKind
        let origin: ConversationAttachmentOrigin
        let data: Data
    }

    func remove(_ directory: URL) throws {
        do { try FileManager.default.removeItem(at: directory) }
        catch CocoaError.fileNoSuchFile { }
    }

    func save(_ snapshot: Snapshot, to directory: URL) throws {
        guard snapshot.current != nil || snapshot.pending != nil || !snapshot.unsent.isEmpty else {
            return try remove(directory)
        }
        let manager = FileManager.default
        try manager.createDirectory(at: directory, withIntermediateDirectories: true,
                                    attributes: [.posixPermissions: 0o700])
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        let existing = Set(try manager.contentsOfDirectory(atPath: directory.path))
        var keep: Set<String> = ["draft.plist"]
        func record(_ submission: Submission) throws -> Record {
            for attachment in submission.attachments {
                // Imported files have immutable UUIDs independent of the original filename.
                let key = Self.key(attachment.id)
                guard keep.insert(key).inserted, !existing.contains(key) else { continue }
                let copy = Attachment(name: attachment.name, mimeType: attachment.mimeType,
                                      kind: attachment.kind, origin: attachment.origin, data: attachment.data)
                try encoder.encode(copy).write(to: directory.appendingPathComponent(key), options: .atomic)
            }
            return Record(text: submission.text, mentions: submission.mentions, projects: submission.projects,
                          attachments: submission.attachments.map(\.id), id: submission.id,
                          checkAttachments: submission.checkAttachments)
        }
        let manifest = try Manifest(current: snapshot.current.map(record), pending: snapshot.pending.map(record),
                                    unsent: snapshot.unsent.map(record))
        try encoder.encode(manifest).write(to: directory.appendingPathComponent("draft.plist"), options: .atomic)
        for key in existing.subtracting(keep) where key.count == 64 && key.allSatisfy(\.isHexDigit) {
            try manager.removeItem(at: directory.appendingPathComponent(key))
        }
    }
}
