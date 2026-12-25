import ChatOSAPI
import ChatOSCore
import ChatOSConnector
import ChatOSAgentRuntime
import SwiftUI

struct AgentMemoryReviewSheet: View {
    let tenantID: String
    let agentID: String
    let projectID: String?
    var roomID: String? = nil
    var projects: [ProjectAgentMessageProject] = []
    @State private var selectedProject: String?

    var body: some View {
        let selection = selectedProject.map { id in projects.filter { $0.id == id } } ?? projects
        MemoryReviewContent(tenantID: tenantID, agentID: agentID, projectID: selectedProject ?? projectID,
            roomID: roomID, projects: projects, selection: selection, selectedProject: $selectedProject)
            .id(selectedProject ?? projectID)
    }
}

private struct MemoryReviewContent: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss
    let tenantID: String
    let agentID: String
    let projectID: String?
    let roomID: String?
    let projects: [ProjectAgentMessageProject]
    let selection: [ProjectAgentMessageProject]
    @Binding var selectedProject: String?
    @State private var overview: Overview?
    @State private var organizing = false
    @State private var checkedHistory = false

    private struct Overview: Decodable {
        let enabled, queued, running: Bool
        let pending_turns, batch_turns: Int
        let summaries: [String]
    }
    @State private var selectedScope: MemoryReviewScope = .agent
    @State private var facts: [MemoryReviewFact] = []
    @State private var loading = true
    @State private var errorMessage: String?
    @State private var pendingFact: MemoryReviewFact?
    @State private var replacement = ""
    @State private var forgettingFact: MemoryReviewFact?
    @State private var retryableEdit: Edit?

    private struct Edit {
        let fact: MemoryReviewFact
        let scope: MemoryReviewScope
        let action: MemoryReviewAction
        let operationID = UUID()
    }

    init(tenantID: String, agentID: String, projectID: String?, roomID: String?,
         projects: [ProjectAgentMessageProject], selection: [ProjectAgentMessageProject],
         selectedProject: Binding<String?>) {
        self.roomID = roomID
        self.projects = projects
        self.selection = selection
        _selectedProject = selectedProject
        self.tenantID = tenantID
        self.agentID = agentID
        self.projectID = projectID
        _selectedScope = State(initialValue: roomID != nil ? .thread : projectID == nil ? .agent : .project)
    }

    private var scopes: [MemoryReviewScope] { projectID == nil ? [.agent, .thread] : [.agent, .project, .thread] }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Text("记忆").font(.title2.bold())
                if projects.count > 1 {
                    Picker("项目范围", selection: $selectedProject) {
                        Text("共同讨论").tag(String?.none)
                        ForEach(projects, id: \.id) { item in
                            Text(verbatim: item.name).tag(Optional(item.id))
                        }
                    }.labelsHidden().fixedSize().disabled(loading || organizing)
                } else if let project = projects.first {
                    Text(verbatim: project.name).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer()
                Button("完成") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            Picker("记忆范围", selection: $selectedScope) {
                ForEach(scopes, id: \.self) { scope in
                    Text(scopeTitle(scope)).tag(scope)
                }
            }
            .pickerStyle(.segmented)
            .disabled(loading || organizing)
            if let overview, roomID != nil {
                HStack {
                    if organizing || overview.running { ProgressView().controlSize(.small) }
                    Text(status(overview)).foregroundStyle(.secondary).lineLimit(2)
                    Spacer()
                    Button("整理记忆") { Task { await organize() } }
                        .disabled(!overview.enabled || loading || organizing || overview.running)
                }.font(.callout)
            }
            if let errorMessage {
                Text(errorMessage).foregroundStyle(.red).textSelection(.enabled)
                HStack {
                    if let edit = retryableEdit, edit.scope == selectedScope {
                        Button("重试操作") { Task { await submit(edit) } }.disabled(loading)
                    }
                    Button("重新加载") {
                        retryableEdit = nil
                        Task { await load() }
                    }.disabled(loading)
                }
            }
            if loading && facts.isEmpty {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if facts.isEmpty && summaries.isEmpty && errorMessage == nil {
                ContentUnavailableView {
                    Label(emptyLabel, systemImage: "tray")
                } description: {
                    if selection.count > 1 {
                        Text("这里只显示共同讨论的内容，可在上方切换到单个项目。")
                    }
                }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List {
                    if !summaries.isEmpty {
                        Section("近期会话摘要") {
                            ForEach(summaries.indices, id: \.self) { index in
                                Text(verbatim: summaries[index]).textSelection(.enabled).padding(.vertical, 6)
                            }
                        }
                    }
                    ForEach(facts) { fact in
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text(fact.text).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                            Menu {
                                Button("更正") { replacement = fact.text; pendingFact = fact }
                                if fact.corrected {
                                    Button("撤销更正") { Task { await change(fact, action: .clearCorrection) } }
                                }
                                Button(fact.pinned ? "取消固定" : "固定") {
                                    Task { await change(fact, action: fact.pinned ? .unpin : .pin) }
                                }
                                Button(fact.deprioritized ? "恢复召回优先级" : "降低召回优先级") {
                                    Task { await change(fact, action: fact.deprioritized ? .restorePriority : .deprioritize) }
                                }
                                Button("遗忘", role: .destructive) { forgettingFact = fact }
                            } label: {
                                Image(systemName: "ellipsis.circle").accessibilityLabel("记忆操作")
                            }
                            .fixedSize()
                            .disabled(loading)
                        }
                        HStack {
                            if fact.corrected { Text("已更正") }
                            if fact.pinned { Label("已固定", systemImage: "pin.fill") }
                            if fact.deprioritized { Text("降低召回频率") }
                            if fact.state == "superseded" { Text("历史状态") }
                        }
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        if !fact.source_refs.isEmpty {
                            DisclosureGroup("来源") {
                                Text(fact.source_refs.joined(separator: "\n"))
                                    .font(.caption.monospaced()).textSelection(.enabled)
                            }
                        }
                    }
                    .padding(.vertical, 6)
                    }
                }
                .listStyle(.inset)
                .disabled(loading || organizing)
            }
        }
        .padding(20)
        .frame(minWidth: 560, minHeight: 440, alignment: .topLeading)
        .task(id: selectedScope) { await load() }
        .task(id: overview?.queued == true && errorMessage == nil) {
            while overview?.queued == true && overview?.enabled == true && errorMessage == nil {
                do { try await Task.sleep(for: .seconds(4)) } catch { return }
                if !loading && !organizing && retryableEdit == nil && pendingFact == nil && forgettingFact == nil {
                    await load()
                }
            }
        }
        .sheet(item: $pendingFact) { fact in
            VStack(alignment: .leading, spacing: 16) {
                Text("更正记忆").font(.headline)
                TextEditor(text: $replacement).frame(minHeight: 100)
                HStack {
                    Button("取消") { pendingFact = nil }
                    Spacer()
                    Button("保存更正") {
                        let text = replacement
                        pendingFact = nil
                        Task { await change(fact, action: .correct(text)) }
                    }
                    .disabled(replacement.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    .keyboardShortcut(.defaultAction)
                }
            }
            .padding(20).frame(minWidth: 420)
        }
        .alert("遗忘这条记忆？", isPresented: Binding(
            get: { forgettingFact != nil }, set: { if !$0 { forgettingFact = nil } }
        ), presenting: forgettingFact) { fact in
            Button("遗忘", role: .destructive) { Task { await change(fact, action: .forget) } }
            Button("取消", role: .cancel) {}
        } message: { _ in
            Text("这条记忆及其依赖的证据将退出自动召回。原始聊天记录仍可在历史里查看。")
        }
    }

    private var summaries: [String] { selectedScope == .thread ? overview?.summaries ?? [] : [] }

    private var emptyLabel: String {
        switch selectedScope {
        case .agent: model.localized("还没有提炼出稳定偏好", english: "No stable preferences identified yet")
        case .project: model.localized("还没有提炼出项目要点", english: "No project facts identified yet")
        case .thread: model.localized("还没有会话摘要或决定", english: "No chat summaries or decisions yet")
        }
    }

    private func status(_ info: Overview) -> String {
        if !info.enabled { return model.localized("请在模型设置中选择记忆摘要模型", english: "Select a memory summary model in Model Settings") }
        if organizing { return model.localized("正在核对聊天记录…", english: "Checking chat history…") }
        if info.running { return model.localized("正在整理记忆…", english: "Organizing memory…") }
        if info.queued { return model.localized("已排队，待整理 \(info.pending_turns) 轮对话", english: "Queued · \(info.pending_turns) pending turns") }
        if info.pending_turns > 0 { return model.localized("待整理 \(info.pending_turns) 轮对话，满 \(info.batch_turns) 轮自动整理", english: "\(info.pending_turns) pending · Automatic summaries every \(info.batch_turns) turns") }
        return checkedHistory ? model.localized("聊天记录已核对，没有待整理的完整对话", english: "History checked. No complete turns pending.") : model.localized("没有待整理的完整对话", english: "No complete turns pending")
    }

    private func organize() async {
        guard !organizing, !loading, let roomID, let host = model.localAgentHost,
              model.authenticatedUserID == tenantID else { return }
        organizing = true
        defer { organizing = false }
        do {
            let memory = NativeDeviceAgentMemory(host: host, scope: try reviewScope())
            try await memory.restoreDirectHistory(store: model.agentGroupChatService.store(), room: roomID,
                                                  agent: agentID, projects: selection)
            guard model.authenticatedUserID == tenantID else { throw AgentRuntimeError.scopeMismatch }
            try await memory.flushSummary()
            checkedHistory = true
            await load()
        } catch { errorMessage = error.localizedDescription }
    }

    private func scopeTitle(_ scope: MemoryReviewScope) -> String {
        switch scope {
        case .agent: "Agent"
        case .project: model.localized("项目", english: "Project")
        case .thread: model.localized("会话", english: "Chat")
        }
    }

    private func reviewScope() throws -> AgentMemoryScope {
        try AgentMemoryScope(
            tenantID: tenantID, agentID: agentID, projectID: projectID,
            runID: UUID(), runtimeScope: "memory-review"
        )
    }

    private struct LocalResponse<T: Decodable>: Decodable {
        let type, thread_id: String
        let context: T
    }

    private struct Receipt: Decodable {
        let operation_id: UUID
        let revision: Int64
    }

    private func local<T: Decodable>(_ layer: MemoryReviewScope, edit: Edit? = nil, overview: Bool = false) async throws -> T {
        let scope = try reviewScope()
        guard let host = model.localAgentHost, model.authenticatedUserID == tenantID else {
            throw AgentRuntimeError.scopeMismatch
        }
        var operation: [String: Any] = ["kind": "review", "scope": layer.rawValue]
        if overview { operation = ["kind": "overview"] }
        if let edit {
            operation["kind"] = "change"
            operation["fact_id"] = edit.fact.id
            operation["operation_id"] = edit.operationID.uuidString
            operation["expected_revision"] = edit.fact.revision
            operation["action"] = try JSONSerialization.jsonObject(with: edit.action.encodedAction())
        }
        var command: [String: Any] = [
            "type": "device_agent_memory", "tenant_id": tenantID, "source_id": scope.sourceID,
            "thread_id": scope.threadID, "subject_id": scope.subjectID, "operation": operation,
        ]
        command["project_subject_id"] = scope.projectSubjectID
        let data = try await host.request(command: JSONSerialization.data(withJSONObject: command))
        let reply = try JSONDecoder().decode(LocalResponse<T>.self, from: data)
        guard model.authenticatedUserID == tenantID, reply.type == "device_agent_memory",
              reply.thread_id == scope.threadID else { throw AgentRuntimeError.scopeMismatch }
        return reply.context
    }

    private func read(_ layer: MemoryReviewScope) async throws -> [MemoryReviewFact] {
        try await local(layer)
    }

    private func load() async {
        let scope = selectedScope
        loading = true
        errorMessage = nil
        defer { loading = false }
        do {
            let result = try await read(scope)
            let info: Overview? = roomID == nil ? nil : try await local(scope, overview: true)
            if scope == selectedScope { facts = result; overview = info }
        } catch {
            facts = []
            overview = nil
            errorMessage = error.localizedDescription
        }
    }

    private func change(_ fact: MemoryReviewFact, action: MemoryReviewAction) async {
        await submit(Edit(fact: fact, scope: selectedScope, action: action))
    }

    private func submit(_ edit: Edit) async {
        guard edit.scope == selectedScope, !loading else { return }
        loading = true
        errorMessage = nil
        retryableEdit = edit
        defer { loading = false }
        do {
            let receipt: Receipt = try await local(edit.scope, edit: edit)
            guard receipt.operation_id == edit.operationID, receipt.revision > edit.fact.revision else {
                throw ChatOSAPIError.invalidResponse
            }
            retryableEdit = nil
            overview = nil
            await load()
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}
