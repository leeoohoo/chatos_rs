import ChatOSAPI
import ChatOSCore
import Combine
import Foundation

extension MediaStudioViewModel {
    func loadHistoryIfNeeded() {
        guard let userID = ownerID, !hasLoadedHistory else { return }
        hasLoadedHistory = true
        isLoadingHistory = true
        let token = historyLoadState.begin(
            ownerUserID: userID,
            accountSessionID: sessionID,
            kind: .initial
        )
        let useCase = historyUseCase
        historyLoadTask = Task { [weak self] in
            let result: Result<MediaStudioHistoryPage, Error>
            do {
                result = .success(try await useCase.loadInitial(owner: userID))
            } catch {
                result = .failure(error)
            }
            guard !Task.isCancelled else { return }
            self?.finishHistoryLoad(result, token: token)
        }
    }

    func loadMoreHistory() {
        guard let ownerID, let cursor = historyCursor,
              !isLoadingHistory, !isLoadingMoreHistory else { return }
        let token = historyLoadState.begin(
            ownerUserID: ownerID,
            accountSessionID: sessionID,
            kind: .next(cursor)
        )
        let useCase = historyUseCase
        isLoadingMoreHistory = true
        historyLoadTask = Task { [weak self] in
            let result: Result<MediaStudioHistoryPage, Error>
            do {
                result = .success(try await useCase.loadNext(owner: ownerID, after: cursor))
            } catch {
                result = .failure(error)
            }
            guard !Task.isCancelled else { return }
            self?.finishHistoryLoad(result, token: token)
        }
    }

    private func finishHistoryLoad(
        _ result: Result<MediaStudioHistoryPage, Error>,
        token: MediaStudioHistoryLoadToken
    ) {
        guard historyLoadState.accepts(
            token,
            ownerUserID: ownerID,
            accountSessionID: sessionID
        ) else { return }
        switch result {
        case let .success(page):
            let collection: MediaStudioHistoryCollection
            switch token.kind {
            case .initial:
                collection = historyUseCase.replacing(with: page)
            case .next:
                collection = historyUseCase.merging(page, into: currentHistoryCollection())
            }
            applyHistoryCollection(collection)
        case let .failure(error):
            switch token.kind {
            case .initial:
                historyErrorMessage = "读取创作记录失败：\(error.localizedDescription)"
            case .next:
                historyErrorMessage = "读取更多创作记录失败：\(error.localizedDescription)"
            }
        }
        guard historyLoadState.finish(token) else { return }
        switch token.kind {
        case .initial:
            isLoadingHistory = false
            recoverVideoJobIfNeeded()
        case .next: isLoadingMoreHistory = false
        }
        historyLoadTask = nil
    }

    private func currentHistoryCollection() -> MediaStudioHistoryCollection {
        MediaStudioHistoryCollection(
            images: history,
            videos: videoHistory,
            unreadableCount: unreadableHistoryCount,
            nextCursor: historyCursor
        )
    }

    private func applyHistoryCollection(_ collection: MediaStudioHistoryCollection) {
        history = collection.images.filter { historyTrashItems[$0.id] == nil }
        videoHistory = collection.videos.filter { historyTrashItems[$0.id] == nil }
        historyCursor = collection.nextCursor
        hasMoreHistory = collection.nextCursor != nil
        unreadableHistoryCount = collection.unreadableCount
        updateHistoryReadError()
    }

    private func updateHistoryReadError() {
        historyErrorMessage = unreadableHistoryCount > 0
            ? "有 \(unreadableHistoryCount) 条记录无法读取，原文件已保留。"
            : nil
    }

    func loadHistoryTrashIfNeeded() {
        guard let ownerID, !hasLoadedHistoryTrash, historyTrashLoadTask == nil else { return }
        let session = sessionID
        historyTrashFailedCount = 0
        isLoadingHistoryTrash = true
        historyTrashLoadTask = Task { [weak self, historyStore] in
            let result: Result<MediaStudioHistoryTrash, Error>
            do {
                result = .success(try await historyStore.loadTrash(owner: ownerID))
            } catch {
                result = .failure(error)
            }
            guard let self, self.sessionID == session else { return }
            self.historyTrashLoadTask = nil
            self.isLoadingHistoryTrash = false
            switch result {
            case .success(let trash):
                self.hasLoadedHistoryTrash = true
                self.applyHistoryTrash(trash)
            case .failure:
                self.historyTrashFailedCount = 1
            }
        }
    }

    func moveHistoryItemToTrash(_ item: MediaStudioHistoryTrashItem) async -> Bool {
        guard let ownerID, canUpdateHistoryTrash else { return false }
        let session = sessionID
        isUpdatingHistoryTrash = true
        historyTrashFailedCount = 0
        defer { if sessionID == session { isUpdatingHistoryTrash = false } }
        do {
            let trash = try await historyStore.moveToTrash(item, owner: ownerID)
            guard sessionID == session else { return false }
            applyHistoryTrash(trash)
            return true
        } catch {
            if sessionID == session { historyTrashFailedCount = 1 }
            return false
        }
    }

    func restoreHistoryItem(_ id: String) async {
        guard let ownerID, canUpdateHistoryTrash else { return }
        let session = sessionID
        isUpdatingHistoryTrash = true
        historyTrashFailedCount = 0
        defer { if sessionID == session { isUpdatingHistoryTrash = false } }
        do {
            let result = try await historyStore.restoreFromTrash(id: id, owner: ownerID)
            guard sessionID == session else { return }
            applyHistoryTrash(result.trash)
            var page = result.page
            page.nextCursor = historyCursor
            applyHistoryCollection(historyUseCase.merging(page, into: currentHistoryCollection()))
        } catch {
            if sessionID == session { historyTrashFailedCount = 1 }
        }
    }

    func purgeHistoryTrash(_ ids: [String]) async {
        guard let ownerID, canPurgeHistoryTrash else { return }
        let session = sessionID
        isUpdatingHistoryTrash = true
        historyTrashFailedCount = 0
        defer { if sessionID == session { isUpdatingHistoryTrash = false } }
        do {
            let result = try await historyStore.permanentlyDelete(ids: ids, owner: ownerID, jobs: videoJobMaintenance.jobs)
            guard sessionID == session else { return }
            applyHistoryTrash(result.trash)
            historyTrashFailedCount = result.failedCount
        } catch {
            guard sessionID == session else { return }
            historyTrashFailedCount = 1
            if let trash = try? await historyStore.loadTrash(owner: ownerID), sessionID == session {
                applyHistoryTrash(trash)
            }
        }
    }

    func historyTrashPreview(id: String) async -> MediaStudioHistoryTrashPreview? {
        guard let ownerID, let item = historyTrashItems[id] else { return nil }
        let session = sessionID
        let preview = try? await historyStore.trashPreview(for: item, owner: ownerID)
        guard sessionID == session, historyTrashItems[id] == item else { return nil }
        return preview
    }

    private func applyHistoryTrash(_ trash: MediaStudioHistoryTrash) {
        historyTrashItems = trash.items
        history.removeAll { trash.items[$0.id] != nil }
        videoHistory.removeAll { trash.items[$0.id] != nil || trash.purgedVideoIDs.contains($0.id) }
    }
}
