import ChatOSCore
import Foundation

enum ClipboardHistoryStoreError: LocalizedError {
    case databaseUnavailable
    case database(String)
    case payloadMissing

    var errorDescription: String? {
        switch self {
        case .databaseUnavailable: "Clipboard history database is unavailable."
        case let .database(message): message
        case .payloadMissing: "The clipboard payload is no longer available."
        }
    }
}

actor ClipboardHistoryStore {
    private static let maximumPayloadBytes = 25 * 1_024 * 1_024
    private static let maximumTypeBytes = 16 * 1_024
    static let recentLimit = 500
    private var retentionDays = 30
    private let rootURL: URL
    private let payloadDirectoryURL: URL
    private let database: DesktopPostgres?

    init(rootURL: URL = ClipboardHistoryStore.defaultRootURL) {
        self.rootURL = rootURL
        self.payloadDirectoryURL = rootURL.appendingPathComponent("Payloads", isDirectory: true)
        do {
            try FileManager.default.createDirectory(
                at: payloadDirectoryURL,
                withIntermediateDirectories: true
            )
            let databaseURL = rootURL.appendingPathComponent("clipboard.pgstore")
            database = try DesktopPostgres(at: databaseURL, component: "clipboard", schema: """
                CREATE TABLE IF NOT EXISTS clipboard_entries (
                    id TEXT PRIMARY KEY,
                    kind TEXT NOT NULL,
                    created_at DOUBLE PRECISION NOT NULL,
                    updated_at DOUBLE PRECISION NOT NULL,
                    content_hash TEXT NOT NULL UNIQUE,
                    text_preview TEXT,
                    source_bundle_id TEXT,
                    payload_reference TEXT NOT NULL,
                    byte_count BIGINT NOT NULL,
                    is_pinned BIGINT NOT NULL DEFAULT 0,
                    favorite_group TEXT
                );
                CREATE INDEX clipboard_entries_updated ON clipboard_entries(is_pinned DESC, updated_at DESC);
                """)
        } catch {
            database = nil
        }
    }

    func add(
        payload: ClipboardHistoryPayload,
        contentHash: String,
        preview: String?,
        sourceBundleID: String?
    ) throws -> ClipboardHistoryEntry {
        guard database != nil else { throw ClipboardHistoryStoreError.databaseUnavailable }
        let now = Date()
        if let existing = try entry(contentHash: contentHash) {
            return try recordUse(id: existing.id, sourceBundleID: sourceBundleID)
        }

        let id = UUID()
        let encoded = try Self.encode(payload: payload)
        let payloadReference = "Payloads/\(id.uuidString).\(encoded.extensionName)"
        let payloadURL = rootURL.appendingPathComponent(payloadReference)
        try encoded.data.write(to: payloadURL, options: .atomic)
        if case let .image(_, pasteboardType) = payload {
            try pasteboardType.write(
                to: payloadURL.deletingPathExtension().appendingPathExtension("type"),
                atomically: true,
                encoding: .utf8
            )
        }

        let sql = """
            INSERT INTO clipboard_entries
            (id, kind, created_at, updated_at, content_hash, text_preview, source_bundle_id, payload_reference, byte_count, is_pinned)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, 0);
            """
        do {
            try run(sql, [.text(id.uuidString), .text(payload.kind.rawValue),
                .double(now.timeIntervalSince1970), .double(now.timeIntervalSince1970),
                .text(contentHash), .optionalText(preview), .optionalText(sourceBundleID),
                .text(payloadReference), .integer(Int64(encoded.data.count))])
        } catch {
            removePayload(payloadReference)
            throw error
        }
        try cleanupIfNeeded()
        return ClipboardHistoryEntry(
            id: id,
            kind: payload.kind,
            createdAt: now,
            updatedAt: now,
            contentHash: contentHash,
            textPreview: preview,
            sourceApplicationBundleID: sourceBundleID,
            payloadReference: payloadReference,
            byteCount: Int64(encoded.data.count),
            isPinned: false
        )
    }

    // Restores carry a pasteboard marker so the monitor deliberately skips them.
    // Touch the existing row only after a successful write, preserving its origin and group.
    func recordUse(id: UUID, sourceBundleID: String? = nil) throws -> ClipboardHistoryEntry {
        let sql = """
            UPDATE clipboard_entries SET updated_at = ?, source_bundle_id = COALESCE(?, source_bundle_id)
            WHERE id = ?;
            """
        try run(sql, [.double(Date().timeIntervalSince1970), .optionalText(sourceBundleID), .text(id.uuidString)])
        guard let updated = try entry(id: id) else { throw ClipboardHistoryStoreError.payloadMissing }
        return updated
    }

    func entries(limit: Int = Int.max) throws -> [ClipboardHistoryEntry] {
        let sql = """
            SELECT id, kind, created_at, updated_at, content_hash, text_preview,
                   source_bundle_id, payload_reference, byte_count, is_pinned, favorite_group
            FROM clipboard_entries
            ORDER BY is_pinned DESC, updated_at DESC
            LIMIT ?;
            """
        return try run(sql, [.integer(Int64(max(1, limit)))]).compactMap(Self.decodeEntry)
    }

    func payload(for entry: ClipboardHistoryEntry) throws -> ClipboardHistoryPayload {
        let url = rootURL.appendingPathComponent(entry.payloadReference)
        guard entry.byteCount > 0,
              entry.byteCount <= Int64(Self.maximumPayloadBytes),
              let data = try? AppBoundedFileReader.read(
                  url,
                  maximumBytes: Int(entry.byteCount)
              ),
              data.count == entry.byteCount else {
            throw ClipboardHistoryStoreError.payloadMissing
        }
        switch entry.kind {
        case .text:
            return .text(String(decoding: data, as: UTF8.self))
        case .url:
            guard let url = URL(string: String(decoding: data, as: UTF8.self)) else {
                throw ClipboardHistoryStoreError.payloadMissing
            }
            return .url(url)
        case .files:
            return .files(try JSONDecoder().decode([URL].self, from: data))
        case .image:
            let typeURL = url.deletingPathExtension().appendingPathExtension("type")
            let type = (try? AppBoundedFileReader.read(
                typeURL,
                maximumBytes: Self.maximumTypeBytes
            )).map { String(decoding: $0, as: UTF8.self) } ?? "public.png"
            return .image(data: data, pasteboardType: type)
        }
    }

    func setPinned(_ pinned: Bool, id: UUID, group: String? = nil) throws {
        try run("UPDATE clipboard_entries SET is_pinned = ?, favorite_group = ? WHERE id = ?",
                [.integer(pinned ? 1 : 0), .optionalText(pinned ? group : nil), .text(id.uuidString)])
        if !pinned { try cleanupIfNeeded() }
    }

    func delete(id: UUID) throws {
        try remove(matching: "id = ?", id: id)
    }

    func clear(includePinned: Bool = false) throws {
        try remove(matching: includePinned ? "TRUE" : "is_pinned = 0")
    }

    func setRetention(days: Int) throws {
        retentionDays = max(1, min(365, days))
        try cleanupIfNeeded()
    }

    private func cleanupIfNeeded() throws {
        // The existing (is_pinned, updated_at) index handles both age and count.
        try remove(matching: """
            is_pinned = 0 AND updated_at < ?
            OR id IN (SELECT id FROM clipboard_entries WHERE is_pinned = 0
                      ORDER BY updated_at DESC OFFSET \(Self.recentLimit))
            """, cutoff: Date().addingTimeInterval(-Double(retentionDays) * 86_400))
    }

    private func remove(matching predicate: String, id: UUID? = nil, cutoff: Date? = nil) throws {
        var values = [PGValue]()
        if let id { values.append(.text(id.uuidString)) }
        if let cutoff { values.append(.double(cutoff.timeIntervalSince1970)) }
        for row in try run("DELETE FROM clipboard_entries WHERE \(predicate) RETURNING payload_reference", values) {
            if let reference = row.text(0) { removePayload(reference) }
        }
    }

    private func entry(contentHash: String) throws -> ClipboardHistoryEntry? {
        try singleEntry(sql: """
            SELECT id, kind, created_at, updated_at, content_hash, text_preview,
                   source_bundle_id, payload_reference, byte_count, is_pinned, favorite_group
            FROM clipboard_entries WHERE content_hash = ? LIMIT 1;
            """, value: contentHash)
    }

    private func entry(id: UUID) throws -> ClipboardHistoryEntry? {
        try singleEntry(sql: """
            SELECT id, kind, created_at, updated_at, content_hash, text_preview,
                   source_bundle_id, payload_reference, byte_count, is_pinned, favorite_group
            FROM clipboard_entries WHERE id = ? LIMIT 1;
            """, value: id.uuidString)
    }

    private func singleEntry(sql: String, value: String) throws -> ClipboardHistoryEntry? {
        try run(sql, [.text(value)]).first.flatMap(Self.decodeEntry)
    }

    private func removePayload(_ reference: String) {
        let url = rootURL.appendingPathComponent(reference).standardizedFileURL
        guard url.deletingLastPathComponent().path == payloadDirectoryURL.standardizedFileURL.path else { return }
        try? FileManager.default.removeItem(at: url)
        try? FileManager.default.removeItem(
            at: url.deletingPathExtension().appendingPathExtension("type")
        )
    }

    @discardableResult
    private func run(_ sql: String, _ values: [PGValue]) throws -> [PGRow] {
        guard let database else { throw ClipboardHistoryStoreError.databaseUnavailable }
        return try database.run(sql, values)
    }

    private static func decodeEntry(_ statement: PGRow) -> ClipboardHistoryEntry? {
        guard let idText = text(statement, column: 0),
              let id = UUID(uuidString: idText),
              let kindText = text(statement, column: 1),
              let kind = ClipboardContentKind(rawValue: kindText),
              let contentHash = text(statement, column: 4),
              let payloadReference = text(statement, column: 7) else {
            return nil
        }
        return ClipboardHistoryEntry(
            id: id,
            kind: kind,
            createdAt: Date(timeIntervalSince1970: statement.double(2)),
            updatedAt: Date(timeIntervalSince1970: statement.double(3)),
            contentHash: contentHash,
            textPreview: text(statement, column: 5),
            sourceApplicationBundleID: text(statement, column: 6),
            payloadReference: payloadReference,
            byteCount: Int64(statement.integer(8)),
            isPinned: statement.integer(9) != 0,
            favoriteGroup: text(statement, column: 10)
        )
    }

    private static func text(_ row: PGRow, column: Int32) -> String? {
        row.text(column)
    }

    private static func encode(
        payload: ClipboardHistoryPayload
    ) throws -> (data: Data, extensionName: String) {
        switch payload {
        case let .text(value):
            return (Data(value.utf8), "txt")
        case let .url(value):
            return (Data(value.absoluteString.utf8), "url")
        case let .files(values):
            return (try JSONEncoder().encode(values), "files")
        case let .image(data, pasteboardType):
            let extensionName = pasteboardType.contains("tiff") ? "tiff" : "png"
            return (data, extensionName)
        }
    }

    static let defaultRootURL: URL = FileManager.default.urls(
        for: .applicationSupportDirectory,
        in: .userDomainMask
    )[0]
        .appendingPathComponent("ChatOS", isDirectory: true)
        .appendingPathComponent("ClipboardHistory", isDirectory: true)
}
