import ChatOSAPI
import ChatOSCore
import CryptoKit
import Foundation

/// Each completed creation has its own atomic manifest and local media files.
/// Relative filenames keep records valid across app reinstalls and directory moves.
actor MediaStudioHistoryStore:
    MediaStudioHistoryLoading,
    MediaStudioImageHistoryPersisting,
    MediaStudioVideoHistoryPersisting,
    MediaStudioDurableVideoHistoryPersisting
{
    private static let maximumManifestBytes = 2 * 1_024 * 1_024
    nonisolated static let defaultPageSize = MediaStudioHistoryUseCase.defaultPageSize

    typealias Cursor = MediaStudioHistoryCursor
    typealias Snapshot = MediaStudioHistoryPage

    private struct Candidate {
        var folder: URL
        var cursor: Cursor
    }

    private struct Asset: Codable {
        var id: String
        var mimeType: String
        var filename: String
        var revisedPrompt: String?
    }

    private struct Entry: Codable {
        var version = 1
        var id: String
        var kind: String
        var prompt: String
        var modelName: String
        var createdAt: Date
        var assets: [Asset]
    }

    private var indexedRecords: [String: [Candidate]] = [:]

    private let root: URL
    private let transport: any HTTPTransport

    init(root: URL? = nil, transport: any HTTPTransport = URLSessionHTTPTransport()) {
        self.root = (root ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("ChatOSSwift/MediaStudio", isDirectory: true)).resolvingSymlinksInPath()
        self.transport = transport
    }

    func load(owner: String, after cursor: Cursor? = nil,
              limit requestedLimit: Int = defaultPageSize) async throws -> Snapshot {
        try loadPage(owner: owner, after: cursor, limit: requestedLimit)
    }

    /// A generic durable video uses the same UUID for its job and committed history folder.
    /// Missing records are unreferenced; malformed or symlinked records fail closed.
    func referencesDurableVideoJob(id: UUID, owner: String) throws -> Bool {
        let folder = ownerDirectory(owner).appendingPathComponent(
            id.uuidString.lowercased(),
            isDirectory: true
        )
        guard FileManager.default.fileExists(atPath: folder.path) else { return false }
        let values = try folder.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        guard values.isDirectory == true, values.isSymbolicLink != true else {
            throw HistoryError.invalidRecord
        }
        let entry = try JSONDecoder().decode(
            Entry.self,
            from: AppBoundedFileReader.read(
                folder.appendingPathComponent("record.json"),
                maximumBytes: Self.maximumManifestBytes
            )
        )
        let asset = entry.assets.first
        guard entry.version == 1,
              entry.id == id.uuidString.lowercased(),
              entry.kind == "video",
              entry.assets.count == 1,
              let asset,
              asset.filename == URL(
                  fileURLWithPath: asset.filename
              ).lastPathComponent,
              !asset.filename.hasPrefix(".") else {
            throw HistoryError.invalidRecord
        }
        let assetValues = try folder.appendingPathComponent(asset.filename)
            .resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
        guard assetValues.isRegularFile == true, assetValues.isSymbolicLink != true else {
            throw HistoryError.invalidRecord
        }
        return true
    }

    private func loadPage(owner: String, after cursor: Cursor?,
                          limit requestedLimit: Int) throws -> Snapshot {
        let limit = min(max(requestedLimit, 1), 200)
        let trash = try loadTrash(owner: owner)
        let records = try historyIndex(owner: owner)
        let start = cursor.map { cursor in
            Self.insertionIndex(in: records) { Self.isAfter($0.cursor, cursor: cursor) }
        } ?? 0
        let candidates = records[start...].lazy.filter { trash.items[$0.cursor.recordID] == nil }
            .prefix(limit + 1)
        let hasMore = candidates.count > limit
        let page = candidates.prefix(limit)
        var snapshot = Snapshot()
        for candidate in page {
            try Task.checkCancellation()
            let folder = candidate.folder
            let manifest = folder.appendingPathComponent("record.json")
            do {
                let entry = try JSONDecoder().decode(
                    Entry.self,
                    from: AppBoundedFileReader.read(
                        manifest,
                        maximumBytes: Self.maximumManifestBytes
                    )
                )
                guard entry.version == 1, entry.id == folder.lastPathComponent,
                      !entry.assets.isEmpty else { throw HistoryError.invalidRecord }
                for asset in entry.assets {
                    guard asset.filename == URL(fileURLWithPath: asset.filename).lastPathComponent,
                          !asset.filename.hasPrefix("."),
                          FileManager.default.fileExists(atPath: folder.appendingPathComponent(asset.filename).path)
                    else { throw HistoryError.invalidRecord }
                }
                switch entry.kind {
                case "image": snapshot.images.append(imageItem(entry, folder: folder))
                case "video": snapshot.videos.append(videoItem(entry, folder: folder))
                default: throw HistoryError.invalidRecord
                }
            } catch {
                // Preserve damaged files for recovery and keep other records visible.
                snapshot.unreadableCount += 1
            }
        }
        snapshot.images.sort { $0.createdAt > $1.createdAt }
        snapshot.videos.sort { $0.createdAt > $1.createdAt }
        if hasMore, let last = page.last { snapshot.nextCursor = last.cursor }
        return snapshot
    }

    private func historyIndex(owner: String) throws -> [Candidate] {
        if let records = indexedRecords[owner] { return records }
        let directory = ownerDirectory(owner)
        guard FileManager.default.fileExists(atPath: directory.path) else { return [] }
        guard let folders = FileManager.default.enumerator(
            at: directory,
            includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
            options: [.skipsHiddenFiles, .skipsSubdirectoryDescendants]
        ) else { throw CocoaError(.fileReadUnknown) }
        var records: [Candidate] = []
        for case let folder as URL in folders {
            try Task.checkCancellation()
            let values = try? folder.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            guard values?.isDirectory == true, values?.isSymbolicLink != true,
                  let record = candidate(for: folder) else { continue }
            records.append(record)
        }
        records.sort { Self.isNewer($0.cursor, than: $1.cursor) }
        indexedRecords[owner] = records
        return records
    }

    private func candidate(for folder: URL) -> Candidate? {
        let manifest = folder.appendingPathComponent("record.json")
        guard let values = try? manifest.resourceValues(forKeys: [
            .isRegularFileKey, .isSymbolicLinkKey, .contentModificationDateKey
        ]), values.isRegularFile == true, values.isSymbolicLink != true else { return nil }
        return Candidate(folder: folder, cursor: .init(
            modifiedAt: values.contentModificationDate ?? .distantPast,
            recordID: folder.lastPathComponent
        ))
    }

    private static func insertionIndex(
        in records: [Candidate],
        where predicate: (Candidate) -> Bool
    ) -> Int {
        var lower = 0
        var upper = records.count
        while lower < upper {
            let middle = lower + (upper - lower) / 2
            if predicate(records[middle]) {
                upper = middle
            } else {
                lower = middle + 1
            }
        }
        return lower
    }

    private static func isNewer(_ lhs: Cursor, than rhs: Cursor) -> Bool {
        if lhs.modifiedAt != rhs.modifiedAt { return lhs.modifiedAt > rhs.modifiedAt }
        return lhs.recordID > rhs.recordID
    }

    private static func isAfter(_ value: Cursor, cursor: Cursor) -> Bool {
        if value.modifiedAt != cursor.modifiedAt { return value.modifiedAt < cursor.modifiedAt }
        return value.recordID < cursor.recordID
    }

    func saveImage(_ result: ImageGenerationResult, prompt: String, owner: String) async throws -> MediaStudioImageHistoryItem {
        guard !result.images.isEmpty else { throw HistoryError.invalidRecord }
        let folder = try newFolder(owner: owner)
        var assets: [Asset] = []
        for image in result.images {
            try Task.checkCancellation()
            let filename = "\(UUID().uuidString).\(fileExtension(image.mimeType))"
            let destination = folder.appendingPathComponent(filename)
            if let base64 = image.base64Data,
               base64.utf8.count <= MediaStudioImageLoader.maximumEncodedCharacters,
               let decoded = Data(base64Encoded: base64) {
                guard !decoded.isEmpty, decoded.count <= 20 * 1024 * 1024 else {
                    throw HistoryError.invalidRecord
                }
                try decoded.write(to: destination, options: .atomic)
            } else if let url = image.url, url.isFileURL {
                let expectedBytes: Int
                if let mediaFile = image.mediaFile, mediaFile.url == url {
                    expectedBytes = mediaFile.byteCount
                } else {
                    let values = try url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
                    guard values.isRegularFile == true, let fileSize = values.fileSize else {
                        throw HistoryError.invalidRecord
                    }
                    expectedBytes = fileSize
                }
                guard expectedBytes > 0, expectedBytes <= 20 * 1024 * 1024 else {
                    throw HistoryError.invalidRecord
                }
                try await AppCancellableDetachedWork.run {
                    try AppBoundedFileReader.copy(
                        url,
                        to: destination,
                        expectedBytes: expectedBytes,
                        maximumBytes: 20 * 1024 * 1024
                    )
                }
            } else if let url = image.url, url.scheme?.lowercased() == "https" {
                do {
                    let downloaded = try await MediaStudioImageLoader.downloadedFile(
                        from: url,
                        transport: transport
                    )
                    defer { withExtendedLifetime(downloaded) {} }
                    try await AppCancellableDetachedWork.run {
                        try AppBoundedFileReader.copy(
                            downloaded.url,
                            to: destination,
                            expectedBytes: downloaded.byteCount,
                            maximumBytes: 20 * 1_024 * 1_024
                        )
                    }
                } catch MediaStudioImageLoader.ImageError.downloadFailed {
                    throw HistoryError.imageDownloadFailed
                }
            } else {
                throw HistoryError.invalidRecord
            }
            assets.append(Asset(id: image.id, mimeType: image.mimeType, filename: filename, revisedPrompt: image.revisedPrompt))
        }
        let entry = Entry(id: folder.lastPathComponent, kind: "image", prompt: prompt,
                          modelName: result.modelName, createdAt: date(result.createdAt), assets: assets)
        try commit(entry, folder: folder, owner: owner)
        return imageItem(entry, folder: folder)
    }

    func saveVideo(
        _ result: VideoGenerationResult,
        prompt: String,
        owner: String
    ) async throws -> MediaStudioVideoHistoryItem {
        try await saveVideo(
            result,
            prompt: prompt,
            owner: owner,
            durableRecordID: UUID().uuidString.lowercased()
        )
    }

    func saveVideo(
        _ result: VideoGenerationResult,
        prompt: String,
        owner: String,
        durableRecordID: String
    ) async throws -> MediaStudioVideoHistoryItem {
        let maximumBytes = 512 * 1_024 * 1_024
        guard (result.videoFile != nil) != (!result.videoData.isEmpty) else {
            throw HistoryError.invalidRecord
        }
        guard UUID(uuidString: durableRecordID) != nil,
              durableRecordID == URL(fileURLWithPath: durableRecordID).lastPathComponent,
              !durableRecordID.hasPrefix(".") else {
            throw HistoryError.invalidRecord
        }
        let id = durableRecordID.lowercased()
        let trash = try loadTrash(owner: owner)
        guard !trash.purgedVideoIDs.contains(id), trash.items[id]?.isPurging != true else {
            throw HistoryError.deletedRecord
        }
        let folder = ownerDirectory(owner).appendingPathComponent(
            id,
            isDirectory: true
        )
        let manifest = folder.appendingPathComponent("record.json")
        if FileManager.default.fileExists(atPath: manifest.path) {
            let entry = try JSONDecoder().decode(
                Entry.self,
                from: AppBoundedFileReader.read(
                    manifest,
                    maximumBytes: Self.maximumManifestBytes
                )
            )
            guard entry.version == 1,
                  entry.id == folder.lastPathComponent,
                  entry.kind == "video",
                  entry.prompt == prompt,
                  entry.assets.count == 1,
                  entry.assets[0].id == result.id,
                  FileManager.default.fileExists(
                      atPath: folder.appendingPathComponent(entry.assets[0].filename).path
                  ) else {
                throw HistoryError.invalidRecord
            }
            return videoItem(entry, folder: folder)
        }
        // Without a committed manifest the folder is an interrupted local finalize, not a
        // visible history record. Reusing the stable ID makes retry cleanup deterministic.
        if FileManager.default.fileExists(atPath: folder.path) {
            try FileManager.default.removeItem(at: folder)
        }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var committed = false
        defer {
            if !committed { try? FileManager.default.removeItem(at: folder) }
        }
        let filename = "video.\(result.mimeType == "video/quicktime" ? "mov" : "mp4")"
        let destinationURL = folder.appendingPathComponent(filename)
        if let videoFile = result.videoFile {
            try await AppCancellableDetachedWork.run {
                try AppBoundedFileReader.copy(
                    videoFile.url,
                    to: destinationURL,
                    expectedBytes: videoFile.byteCount,
                    maximumBytes: maximumBytes
                )
            }
        } else {
            guard result.videoData.count <= maximumBytes else { throw HistoryError.invalidRecord }
            try await AppCancellableDetachedWork.run {
                try result.videoData.write(to: destinationURL, options: .atomic)
            }
        }
        let entry = Entry(id: folder.lastPathComponent, kind: "video", prompt: prompt,
                          modelName: result.modelName, createdAt: date(result.createdAt),
                          assets: [Asset(id: result.id, mimeType: result.mimeType, filename: filename)])
        try commit(entry, folder: folder, owner: owner)
        committed = true
        return videoItem(entry, folder: folder)
    }

    private func ownerDirectory(_ owner: String) -> URL {
        let key = SHA256.hash(data: Data(owner.utf8)).map { String(format: "%02x", $0) }.joined()
        return root.appendingPathComponent("Accounts/\(key)", isDirectory: true)
    }

    private func newFolder(owner: String) throws -> URL {
        let folder = ownerDirectory(owner).appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    private func commit(_ entry: Entry, folder: URL, owner: String) throws {
        let data = try JSONEncoder().encode(entry)
        guard data.count <= Self.maximumManifestBytes else { throw HistoryError.invalidRecord }
        try data.write(to: folder.appendingPathComponent("record.json"), options: .atomic)
        if let records = indexedRecords[owner], let record = candidate(for: folder) {
            let index = Self.insertionIndex(in: records) { Self.isNewer(record.cursor, than: $0.cursor) }
            indexedRecords[owner]?.insert(record, at: index)
        }
    }

    private func imageItem(_ entry: Entry, folder: URL) -> MediaStudioImageHistoryItem {
        .init(id: entry.id, prompt: entry.prompt, modelName: entry.modelName, createdAt: entry.createdAt,
              images: entry.assets.map {
                  .init(id: $0.id, mimeType: $0.mimeType, url: localURL(folder: folder, filename: $0.filename), revisedPrompt: $0.revisedPrompt)
              })
    }

    private func videoItem(_ entry: Entry, folder: URL) -> MediaStudioVideoHistoryItem {
        .init(id: entry.id, prompt: entry.prompt, modelName: entry.modelName, createdAt: entry.createdAt,
              fileURL: localURL(folder: folder, filename: entry.assets[0].filename))
    }

    private func localURL(folder: URL, filename: String) -> URL {
        // Directory enumeration can return a different alias (e.g. /private/var).
        // Normalize existing files consistently for both new and restored records.
        folder.appendingPathComponent(filename).resolvingSymlinksInPath()
    }

    private func date(_ text: String) -> Date {
        ISO8601DateFormatter().date(from: text) ?? Date()
    }

    private func fileExtension(_ mimeType: String) -> String {
        switch mimeType.lowercased() {
        case "image/jpeg": "jpg"
        case "image/webp": "webp"
        case "image/gif": "gif"
        default: "png"
        }
    }
}

extension MediaStudioHistoryStore {
    func loadTrash(owner: String) throws -> MediaStudioHistoryTrash {
        let directory = try checkedOwnerDirectory(owner)
        let url = directory.appendingPathComponent(".history-trash.json")
        guard FileManager.default.fileExists(atPath: url.path) else { return .init() }
        try requireRegularFile(url)
        return try JSONDecoder().decode(
            MediaStudioHistoryTrash.self,
            from: AppBoundedFileReader.read(url, maximumBytes: 32 * 1_024 * 1_024)
        )
    }

    func moveToTrash(_ item: MediaStudioHistoryTrashItem, owner: String) throws -> MediaStudioHistoryTrash {
        var trash = try loadTrash(owner: owner)
        guard trash.items[item.id] == nil else { return trash }
        var recorded = item
        if !item.kind.isStory {
            let folder = try recordFolder(id: item.id, owner: owner)
            let entry = try readManagedEntry(in: folder, id: item.id)
            guard entry.kind == item.kind.rawValue else { throw HistoryError.invalidRecord }
            recorded.title = entry.prompt
            recorded.fileCount = entry.assets.count
        }
        recorded.title = String(recorded.title.prefix(240))
        recorded.deletedAt = .now
        recorded.isPurging = false
        trash.items[item.id] = recorded
        try writeTrash(trash, owner: owner)
        return trash
    }

    func restoreFromTrash(
        id: String,
        owner: String
    ) throws -> (trash: MediaStudioHistoryTrash, page: Snapshot) {
        var trash = try loadTrash(owner: owner)
        var page = Snapshot()
        guard let item = trash.items[id], !item.isPurging else { return (trash, page) }
        if !item.kind.isStory {
            let folder = try recordFolder(id: id, owner: owner)
            let entry = try readManagedEntry(in: folder, id: id)
            if item.kind == .image { page.images = [imageItem(entry, folder: folder)] }
            if item.kind == .video { page.videos = [videoItem(entry, folder: folder)] }
        }
        trash.items.removeValue(forKey: id)
        try writeTrash(trash, owner: owner)
        return (trash, page)
    }

    func permanentlyDelete(
        ids: [String],
        owner: String,
        jobs: MediaStudioVideoJobStore
    ) async throws -> (trash: MediaStudioHistoryTrash, failedCount: Int) {
        let initialTrash = try loadTrash(owner: owner)
        var eligible: [MediaStudioHistoryTrashItem] = []
        var failedCount = 0
        for id in Set(ids) {
            try Task.checkCancellation()
            guard let item = initialTrash.items[id], !item.kind.isStory else { continue }
            do {
                if item.kind == .video, let jobID = UUID(uuidString: id),
                   let job = try await jobs.snapshotIfPresent(id: jobID, owner: owner),
                   !job.status.isTerminal {
                    throw HistoryError.recordInUse
                }
                eligible.append(item)
            } catch {
                failedCount += 1
            }
        }

        // Recheck after awaiting the job store. A newer trash entry needs a new confirmation.
        var trash = try loadTrash(owner: owner)
        var pending: [(id: String, folder: URL, staged: URL)] = []
        for item in eligible {
            try Task.checkCancellation()
            guard var current = trash.items[item.id], current == item else { continue }
            do {
                let folder = try recordFolder(id: item.id, owner: owner)
                let staged = folder.deletingLastPathComponent().appendingPathComponent(".purging-\(item.id)")
                if !item.isPurging { try validatePurgeContents(folder, item: item) }
                current.isPurging = true
                trash.items[item.id] = current
                if item.kind == .video { trash.purgedVideoIDs.insert(item.id) }
                pending.append((item.id, folder, staged))
            } catch {
                failedCount += 1
            }
        }
        guard !pending.isEmpty else { return (trash, failedCount) }

        // Journal the whole batch before moving files. A restart can retry incomplete items.
        try writeTrash(trash, owner: owner)
        let fileManager = FileManager.default
        var removed: Set<String> = []
        for record in pending {
            do {
                if fileManager.fileExists(atPath: record.folder.path) {
                    guard let item = trash.items[record.id] else { throw HistoryError.invalidRecord }
                    try validatePurgeContents(record.folder, item: item)
                    try fileManager.moveItem(at: record.folder, to: record.staged)
                }
                if fileManager.fileExists(atPath: record.staged.path) {
                    let values = try record.staged.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
                    guard values.isDirectory == true, values.isSymbolicLink != true else {
                        throw HistoryError.invalidRecord
                    }
                    try fileManager.removeItem(at: record.staged)
                }
                removed.insert(record.id)
                trash.items.removeValue(forKey: record.id)
            } catch {
                failedCount += 1
            }
        }
        indexedRecords[owner]?.removeAll { removed.contains($0.cursor.recordID) }
        try writeTrash(trash, owner: owner)
        return (trash, failedCount)
    }

    private func validatePurgeContents(_ folder: URL, item: MediaStudioHistoryTrashItem) throws {
        let entry = try readManagedEntry(in: folder, id: item.id)
        let contents = try FileManager.default.contentsOfDirectory(atPath: folder.path)
        guard entry.kind == item.kind.rawValue,
              Set(contents).subtracting([".DS_Store"]) == Set(entry.assets.map(\.filename) + ["record.json"]) else {
            throw HistoryError.invalidRecord
        }
    }

    func trashPreview(for item: MediaStudioHistoryTrashItem, owner: String) throws -> MediaStudioHistoryTrashPreview? {
        guard !item.isPurging, !item.kind.isStory else { return nil }
        let folder = try recordFolder(id: item.id, owner: owner)
        let entry = try readManagedEntry(in: folder, id: item.id)
        if entry.kind == "video" { return .video(videoItem(entry, folder: folder).fileURL) }
        return imageItem(entry, folder: folder).images.first.map(MediaStudioHistoryTrashPreview.image)
    }

    private func checkedOwnerDirectory(_ owner: String) throws -> URL {
        let directory = ownerDirectory(owner)
        guard directory.resolvingSymlinksInPath().path == directory.path else {
            throw HistoryError.invalidRecord
        }
        return directory
    }

    private func writeTrash(_ trash: MediaStudioHistoryTrash, owner: String) throws {
        let directory = try checkedOwnerDirectory(owner)
        let data = try JSONEncoder().encode(trash)
        guard data.count <= 32 * 1_024 * 1_024 else { throw HistoryError.invalidRecord }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try data.write(to: directory.appendingPathComponent(".history-trash.json"), options: .atomic)
    }

    private func recordFolder(id: String, owner: String) throws -> URL {
        guard UUID(uuidString: id) != nil else { throw HistoryError.invalidRecord }
        return try checkedOwnerDirectory(owner).appendingPathComponent(id, isDirectory: true)
    }

    private func readManagedEntry(in folder: URL, id: String) throws -> Entry {
        let values = try folder.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        guard values.isDirectory == true, values.isSymbolicLink != true else {
            throw HistoryError.invalidRecord
        }
        let manifest = folder.appendingPathComponent("record.json")
        try requireRegularFile(manifest)
        let entry = try JSONDecoder().decode(Entry.self, from: AppBoundedFileReader.read(
            manifest, maximumBytes: Self.maximumManifestBytes
        ))
        guard entry.version == 1, entry.id == id,
              (entry.kind == "image" && !entry.assets.isEmpty) ||
                (entry.kind == "video" && entry.assets.count == 1) else {
            throw HistoryError.invalidRecord
        }
        for asset in entry.assets {
            guard !asset.filename.isEmpty, !asset.filename.hasPrefix("."),
                  asset.filename == URL(fileURLWithPath: asset.filename).lastPathComponent else {
                throw HistoryError.invalidRecord
            }
            try requireRegularFile(folder.appendingPathComponent(asset.filename))
        }
        return entry
    }

    private func requireRegularFile(_ url: URL) throws {
        let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
        guard values.isRegularFile == true, values.isSymbolicLink != true else {
            throw HistoryError.invalidRecord
        }
    }
}

private enum HistoryError: LocalizedError {
    case invalidRecord, imageDownloadFailed, deletedRecord, recordInUse

    var errorDescription: String? {
        switch self {
        case .invalidRecord: "创作文件或记录无效。"
        case .deletedRecord: "这条创作记录已彻底删除。"
        case .recordInUse: "视频任务仍在使用这条记录，请等任务完成后再删除。"
        case .imageDownloadFailed: "未能下载生成的图片到本机。"
        }
    }
}
