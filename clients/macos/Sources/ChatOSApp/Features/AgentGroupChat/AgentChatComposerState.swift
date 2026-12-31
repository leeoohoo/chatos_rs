import ChatOSConnector
import ChatOSCore
import SwiftUI

@MainActor
final class AgentChatComposerState: ObservableObject {
    struct Submission: Sendable {
        let text: String
        let attachments: [ConversationAttachmentDraft]
        let mentions: Set<String>
        let projects: Set<String>
        var id = UUID()
        var checkAttachments = false
        var typedTargets: [String: Set<String>] = [:]
        var byteCount: Int { attachments.reduce(text.utf8.count) { $0 + $1.data.count } }
        var causationID: String { "agent-draft-" + id.uuidString.lowercased() }
    }

    // Only live editors and pending writes keep a composer in memory.
    private static let active = NSMapTable<NSURL, AgentChatComposerState>.strongToWeakObjects()
    private var directory: URL?
    private var opening: Task<Void, Never>?
    private var delayedSave: Task<Void, Never>?
    private var saveTask: Task<Void, Never>?
    private var dirty = false
    private var restoring = false
    @Published private(set) var persistenceError: String?
    @Published private(set) var pending: Submission? { didSet { changed() } }
    var projects: Set<String> = [] { didSet { if projects != oldValue { changed() } } }

    static func open(root: URL, owner: String, room: String, projects: Set<String>,
                     store: PostgresAgentGroupChatStore) async -> AgentChatComposerState {
        let path = AgentChatDraftStorage.directory(root: root, owner: owner, room: room)
        if let existing = active.object(forKey: path as NSURL) {
            await existing.opening?.value
            return existing
        }
        let state = AgentChatComposerState()
        state.projects = projects
        state.directory = path
        active.setObject(state, forKey: path as NSURL)
        state.opening = Task {
            defer { state.opening = nil }
            do {
                guard let snapshot = try await AgentChatDraftStorage.shared.read(path) else { return }
                var recovered = snapshot.unsent
                if let pending = snapshot.pending,
                   try await !store.hasPostedDraft(ownerUserID: owner, roomID: room, causationID: pending.causationID) {
                    // A crash interrupted submission. Never automatically resubmit work.
                    recovered.insert(pending, at: 0)
                }
                guard state.directory != nil else { return }
                state.restoring = true
                if let current = snapshot.current {
                    state.restore(current)
                    state.projects = current.projects
                }
                state.unsent = recovered
                state.deferred = snapshot.deferred
                state.releaseSavedAttachments()
                state.restoring = false
                if snapshot.pending != nil { state.changed() }
            } catch {
                state.persistenceError = "无法恢复本地草稿，重新打开聊天可重试。"
                state.directory = nil // Don't overwrite an unreadable draft.
                active.removeObject(forKey: path as NSURL)
            }
        }
        await state.opening?.value
        return state
    }

    static func discard(root: URL, owner: String, room: String) async throws {
        let path = AgentChatDraftStorage.directory(root: root, owner: owner, room: room)
        if let state = active.object(forKey: path as NSURL) {
            state.directory = nil
            state.delayedSave?.cancel()
            await state.saveTask?.value
            active.removeObject(forKey: path as NSURL)
        }
        try await AgentChatDraftStorage.shared.remove(path)
    }

    private func changed() {
        guard directory != nil, !restoring else { return }
        dirty = true
        delayedSave?.cancel()
        delayedSave = Task {
            do { try await Task.sleep(for: .milliseconds(300)) } catch { return }
            await flush()
        }
    }

    static var hasPendingWrites: Bool {
        active.objectEnumerator()?.allObjects.contains {
            guard let state = $0 as? AgentChatComposerState else { return false }
            return state.dirty || state.saveTask != nil || state.isImporting
        } ?? false
    }

    static func flushAll() async {
        let states = active.objectEnumerator()?.allObjects as? [AgentChatComposerState] ?? []
        for state in states {
            for task in state.imports.values { await task.value }
            await state.flush()
        }
    }

    func flush() async {
        delayedSave?.cancel()
        delayedSave = nil
        if let saveTask { await saveTask.value; return }
        guard dirty, directory != nil else { return }
        let task = Task {
            defer { saveTask = nil }
            while dirty, let directory {
                dirty = false
                let current = canRestore && attachmentError == nil ? nil : snapshot(projects: projects)
                let snapshot = AgentChatDraftStorage.Snapshot(current: current, pending: pending, unsent: unsent, deferred: deferred)
                do {
                    try await AgentChatDraftStorage.shared.save(snapshot, to: directory)
                    if !dirty { releaseSavedAttachments() }
                    if persistenceError != nil { persistenceError = nil }
                } catch {
                    persistenceError = "未能保存本地草稿，请检查磁盘空间。"
                    dirty = true
                    return
                }
            }
        }
        saveTask = task
        await task.value
    }

    // Never drop in-memory data until the manifest and its files are durable.
    private func releaseSavedAttachments() {
        var remaining = AgentChatDraftStorage.maximumBytes
        for (index, submission) in unsent.enumerated() {
            guard index < AgentChatDraftStorage.maximumCount, submission.byteCount <= remaining else {
                let wasRestoring = restoring
                restoring = true
                deferred.insert(contentsOf: unsent[index...].map(AgentChatDraftStorage.Record.init), at: 0)
                unsent.removeSubrange(index...)
                restoring = wasRestoring
                return
            }
            remaining -= submission.byteCount
        }
    }

    private func snapshot(projects: Set<String>) -> Submission {
        Submission(text: draftMessage, attachments: attachments,
                   mentions: selectedMentionAgentIDs, projects: projects,
                   checkAttachments: isImporting || attachmentError != nil,
                   typedTargets: boundTargets(in: draftMessage))
    }

    func beginSubmission(projects: Set<String>) -> Submission {
        let submission = takeSubmission(projects: projects)
        pending = submission
        return submission
    }

    func finishSubmission() async {
        pending = nil
        await flush()
    }

    private var storedDraftMessage = ""
    private(set) var textRevision = 0
    @Published private(set) var unsent: [Submission] = [] { didSet { changed() } }

    @Published private var deferred: [AgentChatDraftStorage.Record] = []
    @Published private var loadingDeferred = false
    var unsentCount: Int { unsent.count + deferred.count }

    // At capacity keep the editor reserved for the in-flight submission. If
    // the request fails it can be restored directly without growing the queue.
    var reservesEditor: Bool {
        guard let pending else { return false }
        return !deferred.isEmpty || unsentCount >= AgentChatDraftStorage.maximumCount ||
            unsent.reduce(pending.byteCount) { $0 + $1.byteCount } > AgentChatDraftStorage.maximumBytes
    }

    func restoreAvailable() async -> Set<String>? {
        guard canRestore, readyForSubmission else { return nil }
        if !unsent.isEmpty { return restoreNext() }
        guard let item = deferred.first, let directory else { return nil }
        loadingDeferred = true
        defer { loadingDeferred = false }
        do {
            let next = try await AgentChatDraftStorage.shared.load(item, in: directory)
            guard self.directory == directory, canRestore, attachmentError == nil,
                  deferred.first?.id == item.id else { return nil }
            deferred.removeFirst()
            restore(next)
            changed()
            return next.projects
        } catch {
            persistenceError = "无法读取未发送的草稿，请检查本地文件。"
            return nil
        }
    }

    var canRestore: Bool {
        !isImporting && draftMessage.isEmpty && attachments.isEmpty && selectedMentionAgentIDs.isEmpty
    }

    /// Transfer ownership before the first suspension. Typing the same text again
    /// still creates a new draft, and later file imports belong to that draft.
    func takeSubmission(projects: Set<String>) -> Submission {
        let submission = snapshot(projects: projects)
        draftMessage = ""
        attachments = []
        selectedMentionAgentIDs = []
        attachmentError = nil
        return submission
    }

    func recover(_ submission: Submission, currentProjects: Set<String>) {
        if pending?.id == submission.id { pending = nil }
        guard canRestore, attachmentError == nil, submission.projects == currentProjects else {
            unsent.append(submission)
            return
        }
        restore(submission)
    }

    func restoreNext() -> Set<String>? {
        guard canRestore, !unsent.isEmpty else { return nil }
        let submission = unsent.removeFirst()
        restore(submission)
        return submission.projects
    }

    private func restore(_ submission: Submission) {
        draftMessage = submission.text
        typedTargets = submission.typedTargets
        attachments = submission.attachments
        selectedMentionAgentIDs = submission.mentions
        if submission.checkAttachments {
            attachmentError = "上次有附件未能读取，请重新选择文件或确认忽略。"
        }
    }

    // Freeze identities before the roster changes and when saving a draft.
    private var roster: [String: Set<String>] = [:]
    private(set) var typedTargets: [String: Set<String>] = [:]

    func updateRoster(_ next: [String: Set<String>]) {
        guard next != roster else { return }
        typedTargets = boundTargets(in: draftMessage)
        roster = next
        if draftMessage.contains("@") { changed() }
    }

    private func boundTargets(in text: String) -> [String: Set<String>] {
        guard text.contains("@") else { return [:] }
        let known = roster.merging(typedTargets) { _, original in original }
        let names = AgentChatMentionSyntax.matchedNames(in: text, candidates: Array(known.keys))
        return known.filter { names.contains($0.key) }
    }

    var draftMessage: String {
        get { storedDraftMessage }
        set {
            guard newValue != storedDraftMessage else { return }
            let shouldRefreshPresentation = Self.shouldRefreshPresentation(
                from: storedDraftMessage,
                to: newValue
            )
            if shouldRefreshPresentation {
                objectWillChange.send()
            }
            if !typedTargets.isEmpty { typedTargets = boundTargets(in: newValue) }
            storedDraftMessage = newValue
            textRevision &+= 1
            changed()
        }
    }

    @Published var attachments: [ConversationAttachmentDraft] = [] { didSet { changed() } }
    @Published var attachmentError: String? { didSet { if oldValue != attachmentError { changed() } } }
    @Published var selectedMentionAgentIDs: Set<String> = [] { didSet { changed() } }

    @Published private var imports: [UUID: Task<Void, Never>] = [:]
    @Published private(set) var failedImports: [URL] = []
    var isImporting: Bool { !imports.isEmpty }
    var readyForSubmission: Bool { !loadingDeferred && !isImporting && attachmentError == nil && pending == nil }

    @discardableResult
    func importFiles(_ urls: [URL]) -> Task<Void, Never>? {
        guard !urls.isEmpty else { return nil }
        let id = UUID()
        let task = Task {
            let limit = ConversationSessionViewModel.maximumAttachmentCount
            if urls.count > limit { reportImportError("单次最多添加 \(limit) 个附件") }
            for url in urls.prefix(limit) {
                let result = await ConversationSessionViewModel.loadAttachmentFilesOffMain([url])
                if Task.isCancelled { reportImportError("附件读取已中断"); break }
                if !result.errors.isEmpty {
                    failedImports.append(url)
                    reportImportError(result.errors.joined(separator: "；"))
                } else {
                    append(result.attachments)
                }
            }
            imports[id] = nil
            changed()
            await flush()
        }
        imports[id] = task
        changed()
        return task
    }

    func dismissImportError() {
        failedImports = []
        attachmentError = nil
    }

    @discardableResult
    func retryImports() -> Task<Void, Never>? {
        let urls = failedImports
        dismissImportError()
        return importFiles(urls)
    }

    func reportImportError(_ error: String) {
        attachmentError = [attachmentError, error].compactMap { $0 }.joined(separator: "；")
    }

    func append(_ incoming: [ConversationAttachmentDraft]) {
        let limit = ConversationSessionViewModel.maximumAttachmentBytes
        var size = attachments.reduce(0) { $0 + $1.size }
        for attachment in incoming {
            guard attachments.count < ConversationSessionViewModel.maximumAttachmentCount else {
                reportImportError("单次最多添加 20 个附件")
                break
            }
            guard size + attachment.size <= limit else { reportImportError("附件总大小不能超过 20 MB"); continue }
            attachments.append(attachment)
            size += attachment.size
        }
    }

    var hasText: Bool { !draftMessage.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    var hasDraft: Bool { hasText || !attachments.isEmpty }
    var canRevise: Bool { readyForSubmission && hasText && attachments.isEmpty && !Self.exceedsRevisionLimit(draftMessage) }

    private static func exceedsRevisionLimit(_ text: String) -> Bool {
        text.utf8.count > 4000 && text.unicodeScalars.count > 4000
    }

    func revisionWarning(_ language: ChatOSLanguage) -> String? {
        if !attachments.isEmpty {
            return language.localized("新要求只能包含文字，请先移除附件。", english: "Remove attachments to submit a text-only change.")
        }
        if Self.exceedsRevisionLimit(draftMessage) {
            return language.localized("新要求不能超过 4000 个字符。", english: "Changes are limited to 4,000 characters.")
        }
        return nil
    }

    private static func shouldRefreshPresentation(from oldValue: String, to newValue: String) -> Bool {
        let oldCanSend = !oldValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let newCanSend = !newValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        if oldValue.isEmpty != newValue.isEmpty || oldCanSend != newCanSend || exceedsRevisionLimit(oldValue) != exceedsRevisionLimit(newValue) {
            return true
        }

        // Mention suggestions are the only draft-dependent UI that must follow
        // every keystroke. Ordinary text remains owned by NSTextView and does
        // not need to invalidate the surrounding SwiftUI composer.
        return AgentChatMentionSyntax.trailingQuery(in: oldValue) != nil
            || AgentChatMentionSyntax.trailingQuery(in: newValue) != nil
    }
}
