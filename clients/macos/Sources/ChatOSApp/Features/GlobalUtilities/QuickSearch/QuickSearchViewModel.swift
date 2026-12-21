import AppKit
import ChatOSCore
import Foundation
import SwiftUI

struct QuickSearchApplicationRecord: Sendable, Hashable {
    let name: String
    let bundleIdentifier: String?
    let url: URL
}

struct QuickSearchUsageRecord: Codable, Sendable, Equatable {
    var lastUsedAt: TimeInterval
    var count: Int
}

@MainActor
final class QuickSearchViewModel: ObservableObject {
    nonisolated static let maximumUsageRecordCount = 512
    @Published var query = ""
    @Published private(set) var results: [QuickSearchResult] = []
    @Published private(set) var isSearchingFiles = false
    @Published private(set) var selectedIndex = 0
    @Published private(set) var diagnostic: String?

    var onExecute: ((QuickSearchAction) -> Void)?
    var onPreview: ((URL?) -> Void)?
    private var isPresented = false
    private var indexTask: Task<QuickSearchIndex, Never>?
    private var rankingTask: Task<Void, Never>?
    private var memoryResults: [QuickSearchResult] = []
    private var fileResults: [QuickSearchResult] = []
    var onCancel: (() -> Void)?

    private weak var context: (any GlobalUtilityContext)?
    private let fileProvider: any FileSearchProviding
    private var applications: [QuickSearchApplicationRecord] = []
    private var searchTask: Task<Void, Never>?
    private var applicationLoadTask: Task<Void, Never>?
    private var generation = UUID()
    private var usage: [String: QuickSearchUsageRecord]
    private let usageDefaultsKey = "ChatOS.quickSearch.usage"

    init(context: any GlobalUtilityContext, fileProvider: any FileSearchProviding = MetadataFileSearchProvider()) {
        self.fileProvider = fileProvider
        self.context = context
        self.usage = Self.loadUsage(key: usageDefaultsKey)
    }

    private func scanIfNeeded() {
        guard applicationLoadTask == nil else { return }
        applicationLoadTask = Task { [weak self] in
            let scanTask = Task.detached(priority: .utility) {
                Self.scanApplications()
            }
            let records = await withTaskCancellationHandler {
                await scanTask.value
            } onCancel: {
                scanTask.cancel()
            }
            guard !Task.isCancelled, let self else { return }
            applications = records
            rebuildIndex()
        }
    }

    deinit {
        searchTask?.cancel()
        applicationLoadTask?.cancel()
        rankingTask?.cancel()
        indexTask?.cancel()
    }

    func prepareForPresentation() {
        if isPresented { endPresentation() }
        isPresented = true
        scanIfNeeded()
        context?.requestSearchExtras()
        NotificationCenter.default.addObserver(self, selector: #selector(rebuildIndex),
                                               name: .searchContextUpdated, object: nil)
        rebuildIndex()
        updateQuery("")
    }

    func endPresentation() {
        NotificationCenter.default.removeObserver(self, name: .searchContextUpdated, object: nil)
        isPresented = false
        generation = UUID()
        searchTask?.cancel()
        rankingTask?.cancel()
        indexTask?.cancel()
        indexTask = nil
        fileProvider.cancel()
        isSearchingFiles = false
        results = []
        memoryResults = []
        fileResults = []
        onPreview?(nil)
    }

    func preview() {
        guard results.indices.contains(selectedIndex),
              case let .openFile(url) = results[selectedIndex].action else { return }
        onPreview?(url)
    }

    func updateQuery(_ value: String) {
        onPreview?(nil)
        results = []
        memoryResults = []
        fileResults = []
        isSearchingFiles = false
        query = value
        selectedIndex = 0
        diagnostic = nil
        generation = UUID()
        searchTask?.cancel()
        fileProvider.cancel()
        rebuildMemoryResults()

        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count >= 2, QuickCalculation.evaluate(trimmed) == nil, !trimmed.hasPrefix(">"), !trimmed.hasPrefix("@") else {
            isSearchingFiles = false
            return
        }
        let requestGeneration = generation
        searchTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(150))
            guard !Task.isCancelled, let self, generation == requestGeneration, isPresented else { return }
            isSearchingFiles = true
            let files = await fileProvider.search(Self.strippedPrefix(trimmed))
            guard !Task.isCancelled, generation == requestGeneration else { return }
            isSearchingFiles = false
            mergeFileResults(files)
        }
    }

    func moveSelection(_ direction: MoveCommandDirection) {
        onPreview?(nil)
        guard !results.isEmpty else { return }
        switch direction {
        case .up:
            selectedIndex = selectedIndex == 0 ? results.count - 1 : selectedIndex - 1
        case .down:
            selectedIndex = (selectedIndex + 1) % results.count
        default:
            return
        }
    }

    func select(_ index: Int) {
        onPreview?(nil)
        guard results.indices.contains(index) else { return }
        selectedIndex = index
    }

    func executeSelected() {
        guard results.indices.contains(selectedIndex) else { return }
        let result = results[selectedIndex]
        switch result.action {
        case .copyCalculation: break
        default: recordUsage(result.id)
        }
        onExecute?(result.action)
    }

    func execute(_ result: QuickSearchResult) {
        guard let index = results.firstIndex(where: { $0.id == result.id }) else { return }
        selectedIndex = index
        executeSelected()
    }

    func cancel() {
        endPresentation()
        onCancel?()
    }

    @objc private func rebuildIndex() {
        guard isPresented, let context else { return }
        let projects = context.globalUtilityProjects
        let contacts = context.globalUtilityContacts
        let extras = context.searchExtras
        let actions = builtInActions
        let chat = localized("历史会话", "Conversation")
        indexTask?.cancel()
        indexTask = Task.detached(priority: .userInitiated) { [applications] in
            var items: [QuickSearchIndex.Item] = []
            for (values, isProject) in [(projects, true), (contacts, false)] {
                for item in values {
                    let action: QuickSearchAction = isProject ? .openProject(item.id) : .openContact(item.id)
                    let subtitle = item.conversationID == nil ? item.subtitle : [chat, item.subtitle].compactMap { $0 }.joined(separator: " · ")
                    items.append(.init(id: (isProject ? "project:" : "contact:") + item.id, kind: .chatOS,
                                       title: item.title, subtitle: subtitle, icon: isProject ? "folder.fill" : "person.crop.circle.fill",
                                       weight: isProject ? 95 : 88, action: item.conversationID.map(QuickSearchAction.openConversation) ?? action))
                }
            }
            if let extras {
                for agent in extras.agents {
                    items.append(.init(id: "agent:" + agent.id, kind: .chatOS, title: agent.title,
                                       subtitle: agent.subtitle, icon: "person.bubble", weight: 92,
                                       action: .openAgent(owner: extras.owner, id: agent.id)))
                }
                for room in extras.rooms {
                    items.append(.init(id: "room:" + room.id, kind: .chatOS, title: room.title,
                                       subtitle: room.subtitle, icon: "bubble.left.and.bubble.right", weight: 90,
                                       action: .openRoom(owner: extras.owner, id: room.id)))
                }
            }
            for app in applications {
                items.append(.init(id: "app:" + (app.bundleIdentifier ?? app.url.path), kind: .application,
                                   title: app.name, subtitle: app.bundleIdentifier, icon: "app.fill",
                                   weight: 74, action: .openApplication(app.url)))
            }
            for action in actions {
                items.append(.init(id: "action:" + action.action.rawValue, kind: .action, title: action.title,
                                   subtitle: action.subtitle, icon: action.systemImage, weight: 62, action: .builtIn(action.action)))
            }
            return QuickSearchIndex(items)
        }
        rebuildMemoryResults()
    }

    private func rebuildMemoryResults() {
        guard let indexTask else { return }
        rankingTask?.cancel()
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let effective = Self.strippedPrefix(trimmed)
        let kind: QuickSearchResultKind? = switch trimmed.first {
        case ">": .action
        case "@": .chatOS
        case "/": .file
        default: nil
        }
        let hint = localized("回车复制计算结果", "Press Return to copy result")
        rankingTask = Task { [weak self, usage, generation] in
            let index = await indexTask.value
            guard !Task.isCancelled else { return }
            guard var values = try? await AppCancellableDetachedWork.run(operation: {
                index.search(effective, kind: kind, usage: usage)
            }), !Task.isCancelled, let self, self.generation == generation, isPresented else { return }
            if kind == nil, let value = QuickCalculation.evaluate(trimmed) {
                values.insert(.init(id: "calculation", kind: .suggestion, title: value, subtitle: hint,
                                    systemImage: "equal.circle", score: 2000, action: .copyCalculation(value)), at: 0)
            }
            memoryResults = values
            publish()
        }
    }

    private func publish() {
        let selected = results.indices.contains(selectedIndex) ? results[selectedIndex] : nil
        var next = Array(QuickSearchRanking.sorted(memoryResults + fileResults).prefix(50))
        if let selected, !next.contains(where: { $0.id == selected.id }),
           (memoryResults + fileResults).contains(where: { $0.id == selected.id }) {
            next[next.count - 1] = selected
        }
        results = next
        selectedIndex = next.firstIndex { $0.id == selected?.id } ?? 0
        if !results.isEmpty { diagnostic = nil }
    }

    private func mergeFileResults(_ files: [MetadataFileSearchRecord]) {
        let effectiveQuery = Self.strippedPrefix(query.trimmingCharacters(in: .whitespacesAndNewlines))
        fileResults = files.compactMap { file in
            makeResult(
                id: "file:\(file.url.path)",
                kind: .file,
                title: file.displayName,
                subtitle: file.url.deletingLastPathComponent().path,
                systemImage: file.url.hasDirectoryPath ? "folder.fill" : "doc.fill",
                query: effectiveQuery,
                providerWeight: 38,
                action: .openFile(file.url)
            )
        }
        publish()
        if results.isEmpty {
            diagnostic = localized(
                "没有找到结果；如果 Spotlight 索引已关闭，文件结果将不可用。",
                "No results. File results are unavailable when Spotlight indexing is disabled."
            )
        }
    }

    private func makeResult(
        id: String,
        kind: QuickSearchResultKind,
        title: String,
        subtitle: String?,
        systemImage: String,
        query: String,
        providerWeight: Double,
        action: QuickSearchAction
    ) -> QuickSearchResult? {
        let usageBoost = usageBoost(for: id)
        guard let score = QuickSearchRanking.score(
            query: query,
            title: title,
            subtitle: subtitle,
            providerWeight: providerWeight,
            recencyBoost: usageBoost.recency,
            frequencyBoost: usageBoost.frequency
        ) else { return nil }
        return QuickSearchResult(
            id: id,
            kind: kind,
            title: title,
            subtitle: subtitle,
            systemImage: systemImage,
            score: score,
            action: action
        )
    }

    private var builtInActions: [(action: QuickSearchBuiltInAction, title: String, subtitle: String, systemImage: String)] {
        [
            (.screenshot, localized("截屏", "Take Screenshot"), localized("选择区域、标注或长截图", "Capture, annotate, or create a long screenshot"), "viewfinder"),
            (.screenRecording, localized("开始或停止录屏", "Start or Stop Recording"), localized("录制显示器或窗口", "Record a display or window"), "record.circle"),
            (.clipboardHistory, localized("打开剪贴板历史", "Open Clipboard History"), localized("查找并恢复之前复制的内容", "Find and restore copied content"), "clipboard"),
            (.openSettings, localized("打开 ChatOS 设置", "Open ChatOS Settings"), localized("管理账号、全局工具和连接器", "Manage account, global tools, and connector"), "gearshape.fill"),
            (.openRuntimePermissions, localized("打开系统权限", "Open Runtime & Permissions"), localized("检查屏幕录制、辅助功能和磁盘权限", "Inspect screen recording, accessibility, and disk permissions"), "lock.open.display"),
        ]
    }

    private func usageBoost(for id: String) -> (recency: Double, frequency: Double) {
        guard let usage = usage[id] else { return (0, 0) }
        let age = max(0, Date().timeIntervalSince1970 - usage.lastUsedAt)
        let recency = max(0, 70 - age / 86_400 * 8)
        let frequency = min(45, log2(Double(usage.count) + 1) * 12)
        return (recency, frequency)
    }

    private func recordUsage(_ id: String) {
        var record = usage[id] ?? QuickSearchUsageRecord(lastUsedAt: 0, count: 0)
        record.lastUsedAt = Date().timeIntervalSince1970
        record.count += 1
        usage[id] = record
        usage = Self.prunedUsage(usage)
        if let data = try? JSONEncoder().encode(usage) {
            UserDefaults.standard.set(data, forKey: usageDefaultsKey)
        }
    }

    private func localized(_ chinese: String, _ english: String) -> String {
        context?.globalUtilityIsEnglish == true ? english : chinese
    }

    private static func loadUsage(key: String) -> [String: QuickSearchUsageRecord] {
        guard let data = UserDefaults.standard.data(forKey: key) else { return [:] }
        let decoded = (try? JSONDecoder().decode(
            [String: QuickSearchUsageRecord].self,
            from: data
        )) ?? [:]
        return prunedUsage(decoded)
    }

    nonisolated static func prunedUsage(
        _ values: [String: QuickSearchUsageRecord]
    ) -> [String: QuickSearchUsageRecord] {
        guard values.count > maximumUsageRecordCount else { return values }
        return Dictionary(
            uniqueKeysWithValues: values.sorted {
                if $0.value.lastUsedAt != $1.value.lastUsedAt {
                    return $0.value.lastUsedAt > $1.value.lastUsedAt
                }
                return $0.key < $1.key
            }
            .prefix(maximumUsageRecordCount)
            .map { ($0.key, $0.value) }
        )
    }

    nonisolated private static func scanApplications() -> [QuickSearchApplicationRecord] {
        let roots = [
            URL(fileURLWithPath: "/Applications", isDirectory: true),
            URL(fileURLWithPath: "/System/Applications", isDirectory: true),
            FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Applications", isDirectory: true),
        ]
        let keys: [URLResourceKey] = [.isDirectoryKey, .isApplicationKey, .nameKey]
        var seen = Set<String>()
        var records: [QuickSearchApplicationRecord] = []
        for root in roots where FileManager.default.fileExists(atPath: root.path) {
            guard !Task.isCancelled else { return records }
            guard let enumerator = FileManager.default.enumerator(
                at: root,
                includingPropertiesForKeys: keys,
                options: [.skipsHiddenFiles, .skipsPackageDescendants]
            ) else { continue }
            for case let url as URL in enumerator {
                guard !Task.isCancelled else { return records }
                guard url.pathExtension.lowercased() == "app" else { continue }
                enumerator.skipDescendants()
                let bundle = Bundle(url: url)
                let identifier = bundle?.bundleIdentifier
                let identity = identifier ?? url.standardizedFileURL.path
                guard seen.insert(identity).inserted else { continue }
                let name = (bundle?.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String)
                    ?? (bundle?.object(forInfoDictionaryKey: "CFBundleName") as? String)
                    ?? url.deletingPathExtension().lastPathComponent
                records.append(QuickSearchApplicationRecord(
                    name: name,
                    bundleIdentifier: identifier,
                    url: url
                ))
            }
        }
        return records.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    private static func strippedPrefix(_ query: String) -> String {
        guard let first = query.first, [">", "@", "/"].contains(String(first)) else { return query }
        return String(query.dropFirst()).trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
