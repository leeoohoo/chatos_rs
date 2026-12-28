import ChatOSConnector
import SwiftUI

struct RequirementPanelTarget: Identifiable {
    enum Scope: Equatable {
        case pending, project(String), conversation(String), task(String), survey(String)
    }
    let id = UUID()
    let owner: String
    let scope: Scope
    var compact = false
    weak var returnFocus: NSView?
}

@MainActor
extension AppModel {
    func showRequirements(_ scope: RequirementPanelTarget.Scope) {
        guard let owner = localProjectOwnerUserID else { return }
        let window = NSApp.keyWindow
        requirementPanel = .init(owner: owner, scope: scope, compact: (window?.frame.width ?? 1200) < 930,
                                 returnFocus: window?.firstResponder as? NSView)
    }
}

@MainActor
final class RequirementDrafts {
    struct Key: Hashable {
        let owner: String
        let id: String
        let version: UInt64
    }
    private var values: [Key: [String: LocalAgentJSONValue]] = [:]

    subscript(key: Key) -> [String: LocalAgentJSONValue] {
        get { values[key] ?? [:] }
        set { values[key] = newValue }
    }

    func discard(owner: String, id: String, keeping: UInt64? = nil) {
        values = values.filter { $0.key.owner != owner || $0.key.id != id || $0.key.version == keeping }
    }
    func removeAll() { values.removeAll() }
}

// Subscribe before reading. Coalesce bursts without starving a refresh on a busy host.
private struct RequirementMonitor: ViewModifier {
    @EnvironmentObject private var model: AppModel
    @State private var refresh: Task<Void, Never>?
    let load: @MainActor () async -> Void

    func body(content: Content) -> some View {
        let owner = model.localProjectOwnerUserID
        let ready = model.localAgentRuntimeState.isReady(for: owner)
        content.task(id: ready ? owner : nil) {
            guard let owner, ready else { return }
            let stream = await model.localAgentEventHub?.updates()
            guard !Task.isCancelled else { return }
            await load()
            let timer = Task {
                while !Task.isCancelled {
                    do { try await Task.sleep(for: RequirementSurveyMonitoringPolicy.consistencyCheckInterval) }
                    catch { return }
                    await load()
                }
            }
            defer { timer.cancel() }
            guard let stream else { return }
            for await change in stream {
                guard !Task.isCancelled else { break }
                guard change.ownerUserID == owner, refresh == nil else { continue }
                if case let .events(events) = change.kind,
                   !RequirementSurveyMonitoringPolicy.shouldRefresh(for: events) { continue }
                refresh = Task {
                    do { try await Task.sleep(for: RequirementSurveyMonitoringPolicy.eventDebounce) }
                    catch { return }
                    refresh = nil
                    if model.localProjectOwnerUserID == owner { await load() }
                }
            }
        }
        .onDisappear { refresh?.cancel(); refresh = nil }
    }
}

struct RequirementPendingButton: View {
    @EnvironmentObject private var model: AppModel
    @State private var result: (String, Int)?

    var body: some View {
        let title = model.localized("待我处理", english: "Needs me")
        let count = result?.0 == model.localProjectOwnerUserID ? (result?.1 ?? 0) : 0
        Button { model.showRequirements(.pending) } label: {
            RequirementPendingLabel(title: title, count: count, isOpen: model.requirementPanel?.scope == .pending)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
        .accessibilityValue(count > 0 ? String(count) : "")
        .help(model.localized("需求与方案", english: "Requirements & plans"))
        .modifier(RequirementMonitor {
            guard let owner = model.localProjectOwnerUserID, let client = model.requirementSurveyClient,
                  let page = try? await client.inbox(owner: owner, pending: true, limit: 1),
                  !Task.isCancelled, owner == model.localProjectOwnerUserID else { return }
            result = (owner, page.pending_count)
        })
    }
}

struct RequirementPendingLabel: View {
    let title: String
    let count: Int
    let isOpen: Bool
    @State private var isHovering = false

    var body: some View {
        HStack(spacing: 9) {
            Image(systemName: count > 0 ? "tray.full" : "tray")
                .foregroundStyle(count > 0 || isOpen ? Color.accentColor : .secondary)
                .frame(width: 18)
            Text(title).lineLimit(1)
            Spacer(minLength: 4)
            if count > 0 {
                Text(count > 99 ? "99+" : String(count))
                    .appFont(.caption2.weight(.semibold).monospacedDigit())
                    .foregroundStyle(.white)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .frame(minWidth: 19, minHeight: 18)
                    .background(Color.accentColor, in: Capsule())
                    .fixedSize()
            }
        }
        .appFont(.callout.weight(.medium))
        .padding(.horizontal, 8)
        .frame(minHeight: 32)
        .background(isOpen ? AppPalette.selection : Color.primary.opacity(isHovering ? 0.06 : 0),
                    in: RoundedRectangle(cornerRadius: 7))
        .contentShape(Rectangle())
        .onHover { isHovering = $0 }
    }
}

struct ConversationRequirementButton: View {
    @EnvironmentObject private var model: AppModel
    let conversation: String
    @State private var found = false

    var body: some View {
        Group {
            if found {
                Button(model.localized("需求与方案", english: "Requirements & plans"), systemImage: "doc.on.doc") {
                    model.showRequirements(.conversation(conversation))
                }.controlSize(.small)
            } else { Color.clear.frame(width: 0, height: 0) }
        }
        .modifier(RequirementMonitor {
            guard let owner = model.localProjectOwnerUserID, let client = model.requirementSurveyClient,
                  let page = try? await client.inbox(owner: owner, conversation: conversation, limit: 1),
                  !Task.isCancelled, owner == model.localProjectOwnerUserID else { return }
            found = !page.items.isEmpty
        })
    }
}

struct RequirementTaskButton: View {
    @EnvironmentObject private var model: AppModel
    let taskID: String
    var surveyID: String? = nil
    @State private var target: RequirementPanelTarget?
    var body: some View {
        Button(model.localized("需求与方案", english: "Requirements & plans"), systemImage: "doc.on.doc") {
            if let owner = model.localProjectOwnerUserID { target = .init(owner: owner, scope: surveyID.map(RequirementPanelTarget.Scope.survey) ?? .task(taskID)) }
        }
        .sheet(item: $target) { request in
            if model.localProjectOwnerUserID == request.owner {
                RequirementPanel(target: request) { target = nil }
                    .frame(minWidth: 460, idealWidth: 620, minHeight: 460, idealHeight: 680)
            }
        }
    }
}

struct RequirementPanel: View {
    @EnvironmentObject private var model: AppModel
    let target: RequirementPanelTarget
    let close: () -> Void
    @State private var items: [RequirementSummary] = []
    @State private var cursor: RequirementPageCursor?
    @State private var all = false
    @State private var selected: String?
    @State private var request = UUID()
    @State private var failed = false
    @State private var loading = true
    @State private var reload = 0
    @State private var position: String?

    private var detailID: String? {
        if case let .survey(id) = target.scope { return id }
        return selected
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                if selected != nil {
                    Button { selected = nil; Task { await load() } } label: { Image(systemName: "chevron.backward") }
                }
                Text(model.localized("需求与方案", english: "Requirements & plans")).fontWeight(.semibold)
                Spacer()
                Button { Task { await load() } } label: { Image(systemName: "arrow.clockwise") }
                Button(action: close) { Image(systemName: "xmark") }
                    .keyboardShortcut(.cancelAction)
            }
            .buttonStyle(.borderless).padding()
            Divider()
            if !model.localAgentRuntimeState.isReady(for: target.owner) || model.requirementSurveyClient == nil {
                Text(model.localized("任务服务尚未就绪。连接后会自动刷新。", english: "Waiting for the task service to reconnect."))
                    .padding().foregroundStyle(.secondary)
            } else if let id = detailID, let client = model.requirementSurveyClient {
                RequirementDetail(owner: target.owner, id: id, client: client, reload: reload, close: close).id(id)
            } else {
                if target.scope == .pending {
                    Picker("", selection: $all) {
                        Text(model.localized("待我处理", english: "Needs me")).tag(false)
                        Text(model.localized("全部记录", english: "All records")).tag(true)
                    }
                    .pickerStyle(.segmented).labelsHidden().padding()
                    .onChange(of: all) { _, _ in position = nil; items = []; cursor = nil; Task { await load() } }
                }
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 12) {
                        if failed { RequirementReadError { Task { await load() } } }
                        if items.isEmpty && !loading && !failed {
                            Text(model.localized("暂无记录", english: "No items here")).foregroundStyle(.secondary)
                        }
                        ForEach(items) { item in
                            Button { selected = item.id } label: {
                                VStack(alignment: .leading, spacing: 6) {
                                    Text(item.title).fontWeight(.medium).multilineTextAlignment(.leading)
                                    Text(item.label(model)).foregroundStyle(item.pending ? Color.accentColor : .secondary)
                                    let heading = RequirementSurveyNavigationPolicy.destinationHeading(
                                        projectResourceID: item.project_resource_id, fallbackSurveyTitle: nil,
                                        projects: model.projects, contacts: model.contacts)
                                    HStack {
                                        Text(heading ?? model.localized("历史来源", english: "Archived source")).lineLimit(1)
                                        Spacer()
                                        Text(Date(timeIntervalSince1970: Double(item.updated_at_unix_ms) / 1000), style: .date)
                                    }.font(.caption).foregroundStyle(.secondary)
                                }
                                .padding(12).background(AppPalette.inputSurface, in: RoundedRectangle(cornerRadius: 10))
                                .contentShape(Rectangle())
                            }.buttonStyle(.plain)
                        }
                        if loading { ProgressView().controlSize(.small) }
                        else if let cursor {
                            Button(model.localized("加载更多", english: "Load more")) { Task { await load(after: cursor) } }
                        }
                    }.scrollTargetLayout().padding()
                }
                .scrollPosition(id: $position, anchor: .top)
            }
        }
        .modifier(RequirementMonitor { await load() })
        .onDisappear {
            guard model.requirementPanel == nil, model.localProjectOwnerUserID == target.owner,
                  let focus = target.returnFocus, let window = focus.window, window.isKeyWindow else { return }
            window.makeFirstResponder(focus)
        }
    }

    private func load(after: RequirementPageCursor? = nil) async {
        guard target.owner == model.localProjectOwnerUserID, let client = model.requirementSurveyClient else { return }
        if detailID != nil { reload += 1; return }
        let token = UUID()
        request = token
        loading = true
        var project, conversation, task: String?
        switch target.scope {
        case let .project(id): project = id
        case let .conversation(id): conversation = id
        case let .task(id): task = id
        default: break
        }
        do {
            var next = after
            let first = items.isEmpty && after == nil
            var rows = after == nil ? [] : items
            let loadedCount = items.count
            repeat {
                let page = try await client.inbox(owner: target.owner, project: project, conversation: conversation,
                                                  task: task, pending: target.scope == .pending && !all,
                                                  includeRemoved: all, cursor: next)
                guard request == token, !Task.isCancelled, model.localProjectOwnerUserID == target.owner else { return }
                rows += page.items
                next = page.next_cursor
            } while next != nil && rows.count < loadedCount
            var seen = Set<String>()
            items = rows.filter { seen.insert($0.id).inserted }
            cursor = next
            if first, task != nil, items.count == 1 { selected = items.first?.id }
            failed = false
        } catch {
            guard request == token else { return }
            failed = true
        }
        loading = false
    }
}

struct RequirementReadError: View {
    @EnvironmentObject private var model: AppModel
    let retry: () -> Void
    var body: some View {
        VStack(alignment: .leading) {
            Text(model.localized("暂时无法读取，请检查任务服务版本或重试。", english: "Could not load. Check the host version or retry."))
            Button(model.localized("重试", english: "Retry"), action: retry)
            Button(model.localized("打开旧版列表", english: "Open legacy list")) {
                model.requirementPanel = nil
                model.selection = .requirementSurveys
            }
        }
    }
}
