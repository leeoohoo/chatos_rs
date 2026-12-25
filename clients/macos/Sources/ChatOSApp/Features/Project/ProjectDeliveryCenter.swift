import ChatOSConnector
import ChatOSCore
import SwiftUI

struct ProjectDeliveryCenter: View {
    @EnvironmentObject private var model: AppModel
    let owner: String
    let projectID: String
    var openTodo: ((String) -> Void)?
    var draftRequest: ((String) -> Void)?
    var closeProjectSheet: (() -> Void)?
    @Environment(\.chatLanguage) private var language
    @State private var pageSize = 40
    @State private var operationID = UUID().uuidString.lowercased()
    @State private var original: String?
    @State private var appending: ProjectDelivery?
    @State private var recipients: [DeliveryRecipient] = []
    @State private var partial = false
    @State private var hiddenChange: String?
    @State private var items: [ProjectDelivery] = []
    @State private var filter: ProjectDelivery.Stage?
    @State private var focus: String?
    @State private var message: String?
    @State private var busy = false
    @State private var pendingRevisions = Set<String>()
    @State private var editing: ProjectDelivery?
    @State private var approving = false
    @State private var note = ""
    @State private var saveError: String?

    private var total: Int { items.count(where: { $0.matches(nil) }) }
    private var filtered: [ProjectDelivery] { items.filter { $0.matches(filter) } }
    private var visible: [ProjectDelivery] { Array(filtered.prefix(pageSize)) }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label("项目交付中心", systemImage: "checklist.checked").font(.headline)
                Spacer()
                if busy { ProgressView().controlSize(.small) }
                Picker("状态", selection: $filter) {
                    Text(!partial ? "全项目（\(total)）" : "部分数据（\(total)）").tag(ProjectDelivery.Stage?.none)
                    ForEach(ProjectDelivery.Stage.allCases, id: \.self) { stage in
                        Text("\(stage.rawValue)（\(items.filter { $0.matches(stage) }.count)）").tag(Optional(stage))
                    }
                }.frame(width: 184).onChange(of: filter) { _, _ in
                    pageSize = max(40, (filtered.firstIndex(where: { $0.id == focus }) ?? 0) + 1)
                }
                Button("刷新", systemImage: "arrow.clockwise") { Task { await refresh() } }.disabled(busy)
            }
            if let message { Text(message).font(.callout).foregroundStyle(.orange) }
            if let id = hiddenChange {
                Button(language.localized("有新变更，查看", english: "View new change")) {
                    filter = nil
                    focus = id
                    pageSize = max(pageSize, (items.firstIndex(where: { $0.id == id }) ?? 0) + 1)
                    hiddenChange = nil
                }
            }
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
                    if filtered.count > visible.count {
                        Button("加载更多（\(visible.count)/\(filtered.count)）") { pageSize += 40 }
                    }
                }.frame(minWidth: 200, idealWidth: 260, maxWidth: 360)
                if let item = visible.first(where: { $0.id == focus }) ?? visible.first {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 14) {
                            Text(item.title).font(.title2.bold())
                            Text([item.origin.rawValue, item.assignee, "执行 " + item.execution.rawValue,
                                  "要求 v" + String(item.requirementVersion), item.stage.rawValue].joined(separator: "  ·  "))
                                .font(.subheadline).foregroundStyle(.secondary)
                            if let request = item.requestID {
                                Text("委托 \(request.prefix(12)) · 成果 \(item.version.prefix(12))").font(.caption)
                            }
                            if let parent = item.parentID, let version = item.parentRequirement,
                               let source = items.first(where: { $0.id == parent && $0.requestID == item.requestID }) {
                                Button(language.localized("查看上项工作", english: "View parent task") + " · v\(version) · " + source.title) {
                                    filter = source.successorID == nil ? nil : .history
                                    focus = parent
                                    pageSize = max(pageSize, (items.firstIndex(where: { $0.id == parent }) ?? 0) + 1)
                                }
                            }
                            if ProjectDelivery.changesEnabled, !recipients.isEmpty, item.requestID != nil, item.execution != .cancelled,
                               item.successorID == nil, [.team, .direct, .conversation].contains(item.origin) {
                                Button(language.localized("为此委托追加工作", english: "Add work to this request"),
                                       systemImage: "plus") { appending = item }.disabled(busy)
                            }
                            if item.sourceMessageID != nil && [.conversation, .direct].contains(item.origin) {
                                Button(language.localized("查看原消息", english: "View original message")) {
                                    Task { await showOrigin(item) }
                                }
                            }
                            if item.origin == .voice { Text("语音委托 · 请在原私聊核对记录").font(.caption) }
                            if let status = item.changeState {
                                Text(["recorded": "已记录，等待处理", "queued": "已排队", "applied": "已按新要求开始执行"][status] ?? status)
                            }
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
                            section("新增资料，可能影响本项", item.possibleAssets)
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
                                if let todoID = item.todoID {
                                    Button("任务详情") { Task { await goToTodo(item, id: todoID) } }
                                }
                                if let successor = item.successorID {
                                    Button("查看返工任务") { Task { await goToTodo(item, id: successor) } }
                                } else if ProjectDelivery.changesEnabled, item.execution != .cancelled, item.origin == .team || item.origin == .conversation {
                                    Button("变更要求") { edit(item, approve: false) }
                                }
                                if item.canDispatch {
                                    Button("交给原负责人处理") { Task { await dispatch(item) } }
                                }
                                if item.canApprove {
                                    Button(item.stage == .review ? "复核后沿用当前成果" : "验收交付") { edit(item, approve: true) }
                                        .buttonStyle(.borderedProminent)
                                }
                            }.disabled(busy)
                            if ProjectDelivery.changesEnabled, let draftRequest, item.stage == .review, item.origin == .team {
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
        .sheet(isPresented: Binding(get: { original != nil }, set: { if !$0 { original = nil } })) {
            VStack(alignment: .leading, spacing: 12) {
                Text("原始委托").font(.headline)
                ScrollView { Text(original ?? "").textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading) }
                Button("关闭") { original = nil }.keyboardShortcut(.cancelAction)
            }.padding().frame(width: 520, height: 360)
        }
        .sheet(item: $appending) { item in
            AppendDeliveryWorkSheet(owner: owner, project: projectID, source: item, recipients: recipients) { id in
                appending = nil
                focus = "todo:" + id
                filter = nil
                Task { await refresh() }
            }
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
                    Button(approving ? "确认验收" : "仅记录变更") { Task { await save(item) } }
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
        operationID = UUID().uuidString.lowercased()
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
                if !approving, item.sourceMessageID != nil {
                    try await service.changeDelivery(item, operationID: operationID, note: note, dispatch: false)
                    busy = false
                    editing = nil
                    await refresh()
                    return
                }
                updated = try await service.reviewTaskDelivery(item, approve: approving, note: note)
            } else {
                let store = try await model.agentGroupChatService.store()
                updated = try await store.reviewDelivery(
                    ownerUserID: owner, projectID: projectID, item: item, approve: approving, note: note, operationID: operationID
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

    private func goToTodo(_ item: ProjectDelivery, id: String) async {
        do {
            let store = try await model.agentGroupChatService.store()
            let actual = try await store.teamDelivery(owner: owner, project: projectID, item: item)
            guard model.localProjectOwnerUserID == owner, let room = actual.roomID, actual.todoID == id || actual.successorID == id
            else { throw AgentGroupChatError.conflict }
            if let openTodo { openTodo(id) }
            else {
                closeProjectSheet?()
                model.requestedAgentTeamNavigation = .init(roomID: room, todoID: id)
                model.selection = .agentGroupChat
            }
        } catch { message = "来源不可用，请核对项目权限。" }
    }

    private func showOrigin(_ item: ProjectDelivery) async {
        do {
            let value: String
            if item.origin == .direct {
                let store = try await model.agentGroupChatService.store()
                value = try await store.directDeliverySource(owner: owner, project: projectID, item: item)
            } else {
                guard let service = model.messageTaskGraphService else { throw AgentGroupChatError.notFound }
                value = try await service.deliverySource(item)
            }
            guard model.localProjectOwnerUserID == owner, model.projects.contains(where: { $0.id == projectID }) else { return }
            original = value
        } catch { message = "原始消息无法访问，请检查来源和项目权限。" }
    }

    private func dispatch(_ item: ProjectDelivery) async {
        guard !busy, model.localProjectOwnerUserID == owner else { return }
        busy = true
        do {
            if item.origin == .team {
                let store = try await model.agentGroupChatService.store()
                guard let roomID = item.roomID else { throw AgentGroupChatError.notFound }
                let id = try await store.dispatchTeamRevision(owner: owner, project: projectID, item: item)
                focus = "todo:" + id
                await model.agentGroupChatService.publishChange(.init(ownerUserID: owner, roomID: roomID, kind: .roomUpdated))
            } else {
                guard let service = model.messageTaskGraphService else { throw AgentGroupChatError.notFound }
                try await service.changeDelivery(item, operationID: UUID().uuidString.lowercased(), note: "apply", dispatch: true)
            }
            busy = false
            filter = nil
            await refresh()
        } catch {
            busy = false
            message = "未派发。请检查原负责人、当前版本、任务依赖及待核验的操作。"
        }
    }

    private enum Load { case initial, revisions }

    private func refresh(_ load: Load = .initial) async {
        guard !busy, model.localProjectOwnerUserID == owner else { return }
        busy = true
        let pending = pendingRevisions
        pendingRevisions.removeAll()
        var failures: [String] = []
        defer {
            busy = false
            let more = !pendingRevisions.isEmpty
            if !failures.isEmpty { pendingRevisions.formUnion(pending) }
            if more && editing == nil { Task { await refresh(.revisions) } }
        }
        do {
            let store = try await model.agentGroupChatService.store()
            let members = try? await store.deliveryRecipients(owner: owner, project: projectID)
            var loaded: [ProjectDelivery] = []
            do {
                guard let service = model.messageTaskGraphService else { throw AgentGroupChatError.notFound }
                loaded += try await service.projectDeliveries(owner: owner, project: projectID, store: store)
            } catch { failures.append("会话任务暂时不可用或已更新，请刷新。") }
            do {
                loaded += try await store.projectTeamDeliveries(owner: owner, project: projectID)
            } catch { failures.append("团队任务暂时无法读取，请刷新。") }
            guard !Task.isCancelled, model.localProjectOwnerUserID == owner else { return }
            recipients = members ?? []
            partial = !failures.isEmpty
            items = loaded.sorted { a,b in
                if a.decisionOrder != b.decisionOrder { return a.decisionOrder < b.decisionOrder }
                return (a.activityTime, a.id) > (b.activityTime, b.id)
            }
            message = failures.isEmpty ? nil : failures.joined()
            if let focus, let index = filtered.firstIndex(where: { $0.id == focus }) {
                pageSize = max(pageSize, index + 1)
            }
            if let changed = items.first(where: { pending.contains($0.id) }), !changed.matches(filter) {
                hiddenChange = changed.id
            }
        } catch {
            partial = true
            failures.append("交付数据暂不可用。")
            message = failures.joined()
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
