import AppKit
import ChatOSCore
@testable import ChatOSApp
import Testing
import SQLite3

struct UtilityReviewTests {
    private func directory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    @Test @MainActor
    func searchRestorePromotesSameEntryAndKeepsPinsOnReopen() async throws {
        let root = try directory()
        let board = NSPasteboard.withUniqueName()
        defer {
            board.releaseGlobally()
            try? FileManager.default.removeItem(at: root)
        }
        let store = ClipboardHistoryStore(rootURL: root)
        let model = ClipboardHistoryViewModel(store: store, pasteboard: board)
        let old = try await store.add(payload: .text("old"), contentHash: "1", preview: "old", sourceBundleID: "example")
        let pin = try await store.add(payload: .text("pin"), contentHash: "2", preview: "pin", sourceBundleID: nil)
        try await store.setPinned(true, id: pin.id, group: "saved")
        let new = try await store.add(payload: .text("new"), contentHash: "3", preview: "new", sourceBundleID: nil)
        model.prepareForPresentation()
        for _ in 0..<100 where model.isLoading { try await Task.sleep(for: .milliseconds(5)) }
        #expect(model.entries.map(\.id) == [pin.id, new.id, old.id])
        model.updateQuery("old")
        var succeeded = false
        model.onRestoreSucceeded = { succeeded = true }
        model.restoreSelected()
        for _ in 0..<100 where !succeeded { try await Task.sleep(for: .milliseconds(5)) }
        #expect(succeeded)
        #expect(board.string(forType: .string) == "old")
        #expect(model.entries.map(\.id) == [pin.id, old.id, new.id])
        let reopened = ClipboardHistoryStore(rootURL: root)
        let entries = try await reopened.entries()
        #expect(entries.map(\.id) == [pin.id, old.id, new.id])
        #expect(entries[1].sourceApplicationBundleID == "example")
        #expect(entries[1].updatedAt > old.updatedAt)
        try await reopened.clear()
        let kept = try await reopened.entries()
        #expect(kept.map(\.id) == [pin.id])
        #expect(kept.first?.favoriteGroup == "saved")
    }

    @Test @MainActor
    func failedRestoreDoesNotPromoteAndPlainPasteUsesPaths() async throws {
        let root = try directory()
        let board = NSPasteboard.withUniqueName()
        defer {
            board.releaseGlobally()
            try? FileManager.default.removeItem(at: root)
        }
        let store = ClipboardHistoryStore(rootURL: root)
        let model = ClipboardHistoryViewModel(store: store, pasteboard: board)
        let old = try await store.add(payload: .text("old"), contentHash: "1", preview: "old", sourceBundleID: nil)
        let file = try await store.add(payload: .files([root]), contentHash: "2", preview: "file", sourceBundleID: nil)
        try FileManager.default.removeItem(at: root.appendingPathComponent(old.payloadReference))
        model.restore(old)
        for _ in 0..<100 where model.errorMessage == nil { try await Task.sleep(for: .milliseconds(5)) }
        #expect(model.errorMessage != nil)
        #expect(try await store.entries().first?.id == file.id)
        model.restore(file, plainText: true)
        for _ in 0..<100 where model.errorMessage != nil { try await Task.sleep(for: .milliseconds(5)) }
        #expect(board.string(forType: .string) == root.path)
    }

    @Test @MainActor
    func boundedHistoryKeepsSelectionAndMatchesStore() async throws {
        let root = try directory()
        let board = NSPasteboard.withUniqueName()
        defer {
            board.releaseGlobally()
            try? FileManager.default.removeItem(at: root)
        }
        let store = ClipboardHistoryStore(rootURL: root)
        let model = ClipboardHistoryViewModel(store: store, pasteboard: board)
        for i in 0..<550 {
            let item = try await store.add(payload: .text(String(i)), contentHash: String(i), preview: String(i), sourceBundleID: nil)
            model.entryWasStored(item)
            if i == 100 { model.select(0) }
        }
        #expect(model.entries.count == 500)
        #expect(model.entries[model.selectedIndex].textPreview == "100")
        let entries = try await store.entries()
        #expect(entries.map(\.id) == model.entries.map(\.id))
    }

    @Test func oldSchemaMigratesWithoutLosingPinsAndRetentionRemovesOnlyExpiredRows() async throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let pinned: ClipboardHistoryEntry
        do {
            let store = ClipboardHistoryStore(rootURL: root)
            pinned = try await store.add(payload: .text("saved"), contentHash: "pin", preview: "saved", sourceBundleID: nil)
            try await store.setPinned(true, id: pinned.id)
            _ = try await store.add(payload: .text("expired"), contentHash: "old", preview: "old", sourceBundleID: nil)
        }
        var db: OpaquePointer?
        try #require(sqlite3_open(root.appendingPathComponent("clipboard.sqlite").path, &db) == SQLITE_OK)
        let sql = "ALTER TABLE clipboard_entries DROP COLUMN favorite_group; UPDATE clipboard_entries SET updated_at = 1000;"
        let status = sqlite3_exec(db, sql, nil, nil, nil)
        sqlite3_close(db)
        try #require(status == SQLITE_OK)
        let reopened = ClipboardHistoryStore(rootURL: root)
        #expect(try await reopened.entries().count == 2)
        try await reopened.setRetention(days: 7)
        #expect(try await reopened.entries().map(\.id) == [pinned.id])
        #expect(try await reopened.payload(for: pinned) == .text("saved"))
    }

    @Test func concurrentCapturesNeverReplaceEachOther() async throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let target = root.appendingPathComponent("same.png")
        try await withThrowingTaskGroup(of: Void.self) { group in
            for i in 0..<16 {
                group.addTask {
                    let tmp = root.appendingPathComponent(UUID().uuidString)
                    try Data([UInt8(i)]).write(to: tmp)
                    _ = try CaptureFile.install(tmp, as: target)
                }
            }
            try await group.waitForAll()
        }
        let files = try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
        #expect(files.count == 16)
        #expect(try Set(files.map { try Data(contentsOf: $0) }).count == 16)
    }

    @Test func rankingAndInitialsAtScale() {
        let rows = (0..<5000).map { i in
            QuickSearchIndex.Item(id: String(i), kind: .chatOS, title: "项目 \(i)", subtitle: "项目目录",
                                  icon: "folder", weight: 95, action: .openProject(String(i)))
        }
        let index = QuickSearchIndex(rows)
        let start = ContinuousClock.now
        let results = index.search("项", kind: nil, usage: [:])
        print("UtilityReview 5000 indexed rows:", start.duration(to: .now))
        #expect(results.count == 36)
        #expect(index.search("xm", kind: .chatOS, usage: [:]).count == 36)
        #expect(index.search("xm", kind: .action, usage: [:]).isEmpty)
    }

    @Test func calculatorAndRedaction() {
        #expect(QuickCalculation.evaluate(" = (10 + 5) × -2.5 ") == "-37.5")
        #expect(QuickCalculation.evaluate("2+3*4") == "14")
        for invalid in ["10/0", "9-1x", "(3+1", "1 2+3", "exec()", "2026"] {
            #expect(QuickCalculation.evaluate(invalid) == nil)
        }
        #expect(ScreenshotRecognition.needsMask("user@example.com"))
        #expect(ScreenshotRecognition.needsMask("138 0000 0000"))
        #expect(!ScreenshotRecognition.needsMask("Meeting at 10:30"))
    }
}
