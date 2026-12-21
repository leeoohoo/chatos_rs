import AppKit
import ChatOSCore
import Foundation
import SwiftUI

private enum ClipboardHistoryPasteError: LocalizedError {
    case writeFailed

    var errorDescription: String? {
        "无法把所选内容写入系统剪贴板。"
    }
}

enum ClipboardThumbnailPolicy {
    static let maximumSourcePixelCount = 64_000_000
    static let maximumDisplayPixelSize = 180
    static let maximumCachedCount = 64
}

@MainActor
final class ClipboardHistoryViewModel: ObservableObject {
    @Published var group: String? { didSet { selectedIndex = 0 } }
    var groups: [String] { Set(entries.compactMap(\.favoriteGroup)).sorted() }
    @Published var query = ""
    @Published private(set) var entries: [ClipboardHistoryEntry] = []
    @Published private(set) var selectedIndex = 0
    @Published private(set) var isLoading = false
    @Published private(set) var errorMessage: String?
    @Published private(set) var noticeMessage: String?
    @Published private(set) var imageThumbnails: [UUID: NSImage] = [:]

    var onRestoreSucceeded: (() -> Void)?
    var onCancel: (() -> Void)?

    private struct ThumbnailLoad {
        let id: UUID
        let task: Task<Void, Never>
    }

    private let store: ClipboardHistoryStore
    private let pasteboard: NSPasteboard
    var retentionDays = 30
    private var restoring = false
    private var refreshTask: Task<Void, Never>?
    private var refreshGeneration: UUID?
    private var thumbnailTasks: [UUID: ThumbnailLoad] = [:]
    private var thumbnailRecency: [UUID] = []

    init(store: ClipboardHistoryStore, pasteboard: NSPasteboard = .general) {
        self.pasteboard = pasteboard
        self.store = store
    }

    deinit {
        refreshTask?.cancel()
        thumbnailTasks.values.forEach { $0.task.cancel() }
    }

    var filteredEntries: [ClipboardHistoryEntry] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let values = group.map { selected in entries.filter {
            selected.isEmpty ? $0.isPinned : $0.favoriteGroup == selected
        } } ?? entries
        guard !trimmed.isEmpty else { return values }
        return values.filter { entry in
            entry.textPreview?.localizedCaseInsensitiveContains(trimmed) == true
                || entry.sourceApplicationBundleID?.localizedCaseInsensitiveContains(trimmed) == true
                || entry.kind.rawValue.localizedCaseInsensitiveContains(trimmed)
        }
    }

    func prepareForPresentation() {
        group = nil
        query = ""
        selectedIndex = 0
        errorMessage = nil
        noticeMessage = nil
        refresh()
    }

    func refresh() {
        refreshTask?.cancel()
        let generation = UUID()
        refreshGeneration = generation
        isLoading = true
        refreshTask = Task { [weak self, store] in
            defer {
                if self?.refreshGeneration == generation {
                    self?.refreshTask = nil
                    self?.refreshGeneration = nil
                    self?.isLoading = false
                }
            }
            do {
                let values = try await store.entries()
                try Task.checkCancellation()
                guard self?.refreshGeneration == generation else { return }
                let selected = self?.selectedID
                if let group = self?.group, !group.isEmpty, !values.contains(where: { $0.favoriteGroup == group }) {
                    self?.group = nil
                }
                self?.entries = values
                self?.reselect(selected)
                self?.pruneThumbnailCache(validEntries: values)
                self?.errorMessage = nil
            } catch is CancellationError {
                return
            } catch {
                guard self?.refreshGeneration == generation else { return }
                self?.errorMessage = error.localizedDescription
            }
        }
    }

    var selectedID: UUID? {
        let values = filteredEntries
        return values.indices.contains(selectedIndex) ? values[selectedIndex].id : nil
    }

    private func reselect(_ id: UUID?) {
        let values = filteredEntries
        selectedIndex = id.flatMap { id in values.firstIndex { $0.id == id } }
            ?? min(selectedIndex, max(0, values.count - 1))
    }

    func entryWasStored(_ entry: ClipboardHistoryEntry) {
        let selected = selectedID
        let cutoff = Date().addingTimeInterval(-Double(retentionDays) * 86_400)
        var next = entries.filter { $0.id != entry.id && ($0.isPinned || $0.updatedAt >= cutoff) }
        let pinnedCount = next.prefix(while: \.isPinned).count
        next.insert(entry, at: entry.isPinned ? 0 : pinnedCount)
        let limit = pinnedCount + (entry.isPinned ? 1 : 0) + ClipboardHistoryStore.recentLimit
        if next.count > limit {
            next.removeLast(next.count - limit)
            pruneThumbnailCache(validEntries: next)
        }
        if next.count < entries.count { pruneThumbnailCache(validEntries: next) }
        entries = next
        reselect(selected)
    }

    func thumbnail(for entry: ClipboardHistoryEntry) -> NSImage? {
        imageThumbnails[entry.id]
    }

    func loadThumbnailIfNeeded(for entry: ClipboardHistoryEntry) {
        guard entry.kind == .image,
              imageThumbnails[entry.id] == nil,
              thumbnailTasks[entry.id] == nil else {
            return
        }
        let loadID = UUID()
        let task = Task { [weak self, store] in
            defer {
                if self?.thumbnailTasks[entry.id]?.id == loadID {
                    self?.thumbnailTasks[entry.id] = nil
                }
            }
            guard let payload = try? await store.payload(for: entry),
                  case let .image(data, _) = payload else {
                return
            }
            let decoded = try? await AppCancellableDetachedWork.run(priority: .utility) {
                AppImageThumbnailLoader.decode(
                    data,
                    maximumSourcePixelCount: ClipboardThumbnailPolicy.maximumSourcePixelCount,
                    maximumDisplayPixelSize: ClipboardThumbnailPolicy.maximumDisplayPixelSize
                )
            }
            guard !Task.isCancelled, let decoded else { return }
            self?.cacheThumbnail(
                decoded.makeNSImage(),
                for: entry.id
            )
        }
        thumbnailTasks[entry.id] = ThumbnailLoad(id: loadID, task: task)
    }

    func updateQuery(_ value: String) {
        query = value
        selectedIndex = 0
    }

    func moveSelection(_ direction: MoveCommandDirection) {
        let values = filteredEntries
        guard !values.isEmpty else { return }
        switch direction {
        case .up:
            selectedIndex = selectedIndex == 0 ? values.count - 1 : selectedIndex - 1
        case .down:
            selectedIndex = (selectedIndex + 1) % values.count
        default:
            return
        }
    }

    func select(_ index: Int) {
        guard filteredEntries.indices.contains(index) else { return }
        selectedIndex = index
    }

    func restoreSelected(plainText: Bool = false) {
        let values = filteredEntries
        guard values.indices.contains(selectedIndex) else { return }
        restore(values[selectedIndex], plainText: plainText)
    }

    func restore(_ entry: ClipboardHistoryEntry, plainText: Bool = false) {
        guard !restoring else { return }
        restoring = true
        Task { [weak self, store] in
            guard let self else { return }
            defer { restoring = false }
            do {
                let payload = try await store.payload(for: entry)
                let value: ClipboardHistoryPayload
                switch (plainText, payload) {
                case (true, .files(let files)): value = .text(files.map(\.path).joined(separator: "\n"))
                case (true, .url(let url)): value = .text(url.absoluteString)
                case (true, .image): return
                default: value = payload
                }
                try writeToPasteboard(value, entryID: entry.id)
                let change = pasteboard.changeCount
                errorMessage = nil
                // Copying succeeded even if the history was cleared in the meantime.
                if let updated = try? await store.recordUse(id: entry.id) {
                    entryWasStored(updated)
                    reselect(entry.id)
                }
                guard pasteboard.changeCount == change,
                      pasteboard.string(forType: ClipboardHistoryMonitor.restoredMarkerType) == entry.id.uuidString else { return }
                onRestoreSucceeded?()
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    func assignGroup(_ name: String, to id: UUID) {
        let trimmed = String(name.trimmingCharacters(in: .whitespacesAndNewlines).prefix(48))
        guard !trimmed.isEmpty else { return }
        Task {
            do {
                try await store.setPinned(true, id: id, group: trimmed)
                refresh()
            } catch { errorMessage = error.localizedDescription }
        }
    }

    func togglePinSelected() {
        let values = filteredEntries
        guard values.indices.contains(selectedIndex) else { return }
        let entry = values[selectedIndex]
        Task { [weak self, store] in
            do {
                try await store.setPinned(!entry.isPinned, id: entry.id)
                self?.refresh()
            } catch {
                self?.errorMessage = error.localizedDescription
            }
        }
    }

    func deleteSelected() {
        let values = filteredEntries
        guard values.indices.contains(selectedIndex) else { return }
        let entry = values[selectedIndex]
        Task { [weak self, store] in
            do {
                try await store.delete(id: entry.id)
                self?.entries.removeAll { $0.id == entry.id }
                self?.imageThumbnails[entry.id] = nil
                self?.thumbnailRecency.removeAll { $0 == entry.id }
                self?.thumbnailTasks.removeValue(forKey: entry.id)?.task.cancel()
                self?.selectedIndex = min(self?.selectedIndex ?? 0, max(0, (self?.filteredEntries.count ?? 1) - 1))
            } catch {
                self?.errorMessage = error.localizedDescription
            }
        }
    }

    func clearHistory() {
        Task {
            do {
                try await store.clear()
                refresh()
            } catch { errorMessage = error.localizedDescription }
        }
    }

    func cancel() {
        onCancel?()
    }

    func showAutomaticPastePermissionNotice() {
        noticeMessage = "已复制到剪贴板；授权 ChatOS 使用辅助功能后，再选择一次即可自动粘贴。"
    }

    func sourceName(for entry: ClipboardHistoryEntry) -> String? {
        guard let bundleID = entry.sourceApplicationBundleID,
              let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) else {
            return entry.sourceApplicationBundleID
        }
        return url.deletingPathExtension().lastPathComponent
    }

    private func writeToPasteboard(
        _ payload: ClipboardHistoryPayload,
        entryID: UUID
    ) throws {
        pasteboard.clearContents()
        let wrotePayload = switch payload {
        case let .text(value):
            pasteboard.setString(value, forType: .string)
        case let .url(value):
            pasteboard.setString(value.absoluteString, forType: .URL)
                && pasteboard.setString(value.absoluteString, forType: .string)
        case let .files(values):
            pasteboard.writeObjects(values as [NSURL])
        case let .image(data, pasteboardType):
            pasteboard.setData(data, forType: NSPasteboard.PasteboardType(pasteboardType))
        }
        let wroteMarker = pasteboard.setString(
            entryID.uuidString,
            forType: ClipboardHistoryMonitor.restoredMarkerType
        )
        guard wrotePayload, wroteMarker else {
            throw ClipboardHistoryPasteError.writeFailed
        }
    }

    private func pruneThumbnailCache(validEntries: [ClipboardHistoryEntry]) {
        let validIDs = Set(validEntries.lazy.filter { $0.kind == .image }.map(\.id))
        imageThumbnails = imageThumbnails.filter { validIDs.contains($0.key) }
        thumbnailRecency.removeAll { !validIDs.contains($0) }
        let invalidTaskIDs = thumbnailTasks.keys.filter { !validIDs.contains($0) }
        for id in invalidTaskIDs {
            thumbnailTasks.removeValue(forKey: id)?.task.cancel()
        }
    }

    private func cacheThumbnail(_ image: NSImage, for entryID: UUID) {
        imageThumbnails[entryID] = image
        thumbnailRecency.removeAll { $0 == entryID }
        thumbnailRecency.append(entryID)
        while thumbnailRecency.count > ClipboardThumbnailPolicy.maximumCachedCount {
            let evictedID = thumbnailRecency.removeFirst()
            imageThumbnails[evictedID] = nil
            thumbnailTasks.removeValue(forKey: evictedID)?.task.cancel()
        }
    }
}
