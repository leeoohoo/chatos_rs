import ChatOSConnector
import ChatOSCore
import SwiftUI

struct ProjectDeliveryCenter: View {
    @EnvironmentObject private var model: AppModel
    let owner: String
    let projectID: String
    var openTodo: ((String) -> Void)?
    var draftRequest: ((String) -> Void)?
    @State private var teamCursor: PostgresAgentGroupChatStore.TeamDeliveryCursor?
    @State private var items: [ProjectDelivery] = []
    @State private var filter: ProjectDelivery.Stage?
    @State private var focus: String?
    @State private var cursor: NativeLocalAgentMessageTaskGraphService.DeliveryPage?
    @State private var message: String?
    @State private var busy = false
    @State private var pendingRevisions = Set<String>()
    @State private var editing: ProjectDelivery?
    @State private var approving = false
    @State private var note = ""
    @State private var saveError: String?

    private var visible: [ProjectDelivery] { items.filter { filter == nil || $0.stage == filter } }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label("项目交付中心", systemImage: "checklist.checked").font(.headline)
                Spacer()
                if busy { ProgressView().controlSize(.small) }
                Picker("状态", selection: $filter) {
                    Text("已加载（\(items.count)）").tag(ProjectDelivery.Stage?.none)
                    ForEach(ProjectDelivery.Stage.allCases, id: \.self) { stage in
                        Text("\(stage.rawValue)（\(items.filter { $0.stage == stage }.count)）").tag(Optional(stage))
                    }
                }.frame(width: 184)
                Button("刷新", systemImage: "arrow.clockwise") { Task { await refresh() } }.disabled(busy)
            }
            if let message { Text(message).font(.callout).foregroundStyle(.orange) }
            HSplitView {
                VStack(spacing: 6) {
                    List(visible, selection: $focus) { item in
                        VStack(alignment: .leading, spacing: 5) {
                            Text(item.title).lineLimit(2)
                            HStack {
                                Text(item.stage.rawValue).fontWeight(.medium)
                                Text(item.assignee).lineLimit(1).foregroundStyle(.secondary)
                            }.font(.caption)
                        }.padding(.vertical, 4).tag(item.id)
                    }
                    if teamCursor != nil {
                        Button("加载更早的团队任务") { Task { await refresh(.moreTeam) } }.disabled(busy)
                    }
                    if cursor?.beforeID != nil {
                        Button("加载更早的会话任务") { Task { await refresh(.moreTasks) } }.disabled(busy)
                    }
                }.frame(minWidth: 200, idealWidth: 260, maxWidth: 360)
                if let item = visible.first(where: { $0.id == focus }) ?? visible.first {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 14) {
                            Text(item.title).font(.title2.bold())
                            Text([item.stage.rawValue, item.assignee, item.todoID == nil ? "项目会话 · v" + item.version : "团队任务"].joined(separator: "  ·  "))
                                .font(.subheadline).foregroundStyle(.secondary)
                            if item.stage == .review {
                                Label("要求或成果已更新，请按最新内容重新核验。执行状态为\(item.execution.rawValue)。", systemImage: "arrow.triangle.2.circlepath")
                                    .foregroundStyle(.orange)
                            }
                            section("任务目标", [item.objective])
                            section("阻塞原因", [item.blocker])
                            if !item.assetVersions.isEmpty {
                                DisclosureGroup("执行时的资料版本") {
                                    Text(item.assetVersions.joined(separator: "\n"))
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                }
                            }
                            section("团队资料变更", item.changedAssets)
                            section("预期交付", item.outputs)
                            let paths = DeliveryFileLinks.paths(item.outputs + item.evidence + [item.result])
                            if !paths.isEmpty {
                                VStack(alignment: .leading, spacing: 6) {
                                    ForEach(paths, id: \.self) { path in
                                        if let url = URL(string: path) {
                                            Link(destination: url) { Label(path, systemImage: "doc.text.magnifyingglass") }
                                        }
                                    }
                                }.projectFileLinks(projectIDs: [projectID])
                            }
                            section("验收标准", item.criteria.enumerated().map { "#\($0.offset + 1)  \($0.element)" })
                            section("核验证据", item.evidence)
                            section("执行结果", [item.result])
                            if item.todoID == nil { DeliveryTaskEvidence(item: item).id(item.id + item.version) }
                            ForEach(item.reviews.reversed(), id: \.sequence) { review in
                                section("\(review.approved ? "人工验收" : "要求变更") · #\(review.sequence) · \(Date(timeIntervalSince1970: Double(review.timestamp)/1000).formatted())", [review.note])
                            }
                            Divider()
                            HStack {
                                if let todoID = item.todoID, let openTodo {
                                    Button("任务详情") { openTodo(todoID) }
                                }
                                if item.todoID == nil, item.execution != .cancelled {
                                    Button("变更要求") { edit(item, approve: false) }
                                }
                                if item.todoID == nil, item.canApprove {
                                    Button(item.stage == .review ? "重新验收" : "验收交付") { edit(item, approve: true) }
                                        .buttonStyle(.borderedProminent)
                                }
                            }.disabled(busy)
                            if let draftRequest, item.stage == .review {
                                Button("起草团队重验请求", systemImage: "bubble.left") {
                                    let change = item.reviews.last(where: { !$0.approved })?.note ?? ""
                                    draftRequest(["请复核「\(item.title)」并按最新要求更新受影响的成果，逐项报告证据。",
                                                  change, item.changedAssets.joined(separator: "、")].filter { !$0.isEmpty }.joined(separator: "\n"))
                                }
                            }
                        }
                        .textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading).padding()
                    }.id(item.id).frame(minWidth: 300)
                } else {
                    ContentUnavailableView("暂无交付项", systemImage: "tray", description: Text("这里汇总本项目的会话任务和团队任务。"))
                }
            }
        }
        .padding().task(id: projectID) { await refresh() }
        .onReceive(NotificationCenter.default.publisher(for: ProjectDelivery.revisionReceived)
            .receive(on: RunLoop.main)) { notification in
            guard notification.userInfo?["owner"] as? String == owner,
                  notification.userInfo?["project"] as? String == projectID,
                  let id = notification.userInfo?["item"] as? String else { return }
            pendingRevisions.insert(id)
            if editing?.id == id { saveError = "微信端已有新要求。请关闭窗口，核对更新后再验收。" }
            if !busy && editing == nil { Task { await refresh(.revisions) } }
        }
        .sheet(item: $editing, onDismiss: {
            if !pendingRevisions.isEmpty { Task { await refresh(.revisions) } }
        }) { item in
            VStack(alignment: .leading, spacing: 14) {
                Text(approving ? "确认交付" : "变更要求并标记待重验").font(.headline)
                Text(item.title).lineLimit(2)
                Text(approving ? "请填写核验过的文件、测试结果或其他验收依据。" : "记录本项变更。原始执行记录会保留，保存后可向团队发送重验请求。")
                    .foregroundStyle(.secondary)
                TextEditor(text: $note).font(.body).frame(height: 120).border(.quaternary)
                if let saveError { Text(saveError).foregroundStyle(.red) }
                HStack {
                    Spacer()
                    Button("取消") { editing = nil }.disabled(busy)
                    Button("保存") { Task { await save(item) } }
                        .disabled(busy || note.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || note.count > 4000)
                        .buttonStyle(.borderedProminent)
                }
            }.padding(24).frame(width: 480).interactiveDismissDisabled(busy)
        }
    }

    @ViewBuilder private func section(_ title: String, _ lines: [String]) -> some View {
        let values = lines.filter { !$0.isEmpty }
        if !values.isEmpty {
            VStack(alignment: .leading, spacing: 5) {
                Text(title).font(.subheadline.bold())
                ForEach(values.indices, id: \.self) { Text(values[$0]).fixedSize(horizontal: false, vertical: true) }
            }
        }
    }

    private func edit(_ item: ProjectDelivery, approve: Bool) {
        approving = approve
        note = ""
        saveError = nil
        editing = item
    }

    private func save(_ item: ProjectDelivery) async {
        guard !busy, model.localProjectOwnerUserID == owner else { return }
        busy = true
        do {
            let updated: ProjectDelivery
            if item.todoID == nil {
                guard let service = model.messageTaskGraphService else { throw AgentGroupChatError.notFound }
                updated = try await service.reviewTaskDelivery(item, approve: approving, note: note)
            } else {
                let store = try await model.agentGroupChatService.store()
                updated = try await store.reviewDelivery(
                    ownerUserID: owner, projectID: projectID, item: item, approve: approving, note: note
                )
            }
            if let index = items.firstIndex(where: { $0.id == item.id }) { items[index] = updated }
            filter = nil
            busy = false
            editing = nil
        } catch {
            saveError = "无法保存，请刷新后核对最新状态。\(error.localizedDescription)"
            busy = false
        }
    }

    private enum Load { case initial, moreTeam, moreTasks, revisions }

    private func refresh(_ load: Load = .initial) async {
        guard !busy, model.localProjectOwnerUserID == owner else { return }
        busy = true
        defer {
            busy = false
            if !pendingRevisions.isEmpty && editing == nil { Task { await refresh(.revisions) } }
        }
        if load == .initial { message = nil }
        do {
            if load == .revisions {
                let ids = pendingRevisions
                pendingRevisions.removeAll()
                let changed = items.filter { ids.contains($0.id) && $0.todoID == nil }
                guard !changed.isEmpty else { return }
                guard let service = model.messageTaskGraphService else { throw AgentGroupChatError.notFound }
                let revised = try await service.applyingTaskReviews(owner: owner, project: projectID, items: changed)
                guard !Task.isCancelled, model.localProjectOwnerUserID == owner else { return }
                let updates = Dictionary(uniqueKeysWithValues: revised.map { ($0.id, $0) })
                items = items.map { updates[$0.id] ?? $0 }
                if filter == .delivered, let focus, let item = updates[focus], item.stage != .delivered {
                    filter = nil
                }
                return
            }
            let store = try await model.agentGroupChatService.store()
            var loaded = load == .initial ? [] : items
            if load != .moreTeam {
                do {
                    guard let service = model.messageTaskGraphService else { throw AgentGroupChatError.notFound }
                    let page = try await service.deliveryPage(
                        ownerUserID: owner, projectID: projectID,
                        beforeTimestamp: load == .moreTasks ? cursor?.beforeTimestamp : nil,
                        beforeID: load == .moreTasks ? cursor?.beforeID : nil
                    )
                    let legacy = try await store.legacyTaskReviews(owner: owner, project: projectID, tasks: page.items)
                    loaded += try await service.applyingTaskReviews(owner: owner, project: projectID, items: legacy)
                    cursor = page
                } catch {
                    if load == .initial { cursor = nil }
                    message = "会话任务暂时无法加载，请检查本机服务后刷新。"
                }
            }
            if load != .moreTasks {
                do {
                    let page = try await store.teamDeliveryPage(
                        owner: owner, project: projectID, before: load == .moreTeam ? teamCursor : nil
                    )
                    loaded += page.items
                    teamCursor = page.next
                } catch {
                    if load == .initial { teamCursor = nil }
                    message = [message, "团队任务暂时无法加载，请刷新。"].compactMap { $0 }.joined()
                }
            }
            guard !Task.isCancelled, model.localProjectOwnerUserID == owner else { return }
            var seen = Set<String>()
            items = loaded.filter { seen.insert($0.id).inserted }.sorted { ($0.updated, $0.id) > ($1.updated, $1.id) }
        } catch {
            message = "无法更新交付记录，请刷新。\(error.localizedDescription)"
        }
    }
}

private struct DeliveryTaskEvidence: View {
    @EnvironmentObject private var model: AppModel
    let item: ProjectDelivery
    @State private var evidence = ""
    var body: some View {
        DisclosureGroup("查看运行报告和核验证据") {
            Text(evidence.isEmpty ? "正在读取…" : evidence).frame(maxWidth: .infinity, alignment: .leading)
                .task {
                    do {
                        guard let service = model.messageTaskGraphService else { throw AgentGroupChatError.notFound }
                        let task = try await service.currentDeliveryTask(item)
                        let checks = task.lastRun?.acceptanceReport?.checks ?? task.acceptanceProgress
                        let lines = checks.map(ProjectDelivery.evidenceLine)
                        let report = ([task.lastRun?.reportContent, task.lastRun?.errorMessage].compactMap { $0 } + lines).joined(separator: "\n")
                        evidence = report.isEmpty ? "此任务暂无独立运行报告。" : report
                    } catch { evidence = "无法核对当前版本，请刷新。\(error.localizedDescription)" }
                }
        }
    }
}

enum DeliveryFileLinks {
    /// Offer previews only for local filenames. The project reader enforces the
    /// authorized root and rejects symlinks when opening the file.
    static func paths(_ lines: [String]) -> [String] {
        var result: [String] = []
        let separators = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "`|()[]{}<>，。；、：,;"))
        for line in lines {
            for path in line.components(separatedBy: separators) {
                guard !path.isEmpty, path.count <= 1024, !path.contains(":"),
                      !path.hasPrefix("//"), !path.contains("\\"),
                      let url = URL(string: path), url.scheme == nil, url.host == nil,
                      !url.path.split(separator: "/").contains(".."),
                      !url.pathExtension.isEmpty, url.pathExtension.first?.isLetter == true,
                      !result.contains(path) else { continue }
                result.append(path)
                if result.count == 20 { return result }
            }
        }
        return result
    }
}
