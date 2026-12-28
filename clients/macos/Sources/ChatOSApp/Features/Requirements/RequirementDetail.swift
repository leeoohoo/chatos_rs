import ChatOSConnector
import SwiftUI

extension RequirementSummary {
    @MainActor
    func label(_ model: AppModel) -> String {
        let revision = revision ?? 0
        let pair: (String, String) = switch phase {
        case "answer": ("待补充", "Needs answers")
        case "collect": ("待填写 · 仅收集", "Collect answers only")
        case "review": ("第 \(revision) 版待确认", "Review version \(revision)")
        case "confirmed": resumed ? ("第 \(revision) 版已确认 · 原流程已恢复", "Version \(revision) confirmed · resumed")
            : ("第 \(revision) 版已确认", "Version \(revision) confirmed")
        case "revising": ("正在修订", "Revising")
        case "collected": ("已收集", "Collected")
        case "processing": ("已提交，正在整理", "Submitted · processing")
        case "submitted": ("已提交 · 暂无正式方案", "Submitted · no proposal")
        case "attention": ("请查看原任务", "Check the original task")
        case "failed": ("处理失败", "Processing failed")
        case "expired": ("已失效", "Expired")
        case "cancelled": ("已取消", "Cancelled")
        default: ("历史版本", "History")
        }
        return model.localized(pair.0, english: pair.1)
    }
}

/// Compare the smallest changed line range in linear time, even for long plans.
struct RequirementChange {
    let before: String
    let after: String

    init(_ previous: String, _ current: String) {
        let old = previous.components(separatedBy: .newlines)
        let new = current.components(separatedBy: .newlines)
        var start = 0
        while start < min(old.count, new.count), old[start] == new[start] { start += 1 }
        var end = 0
        while end < min(old.count, new.count) - start, old[old.count - end - 1] == new[new.count - end - 1] {
            end += 1
        }
        before = old[start..<(old.count - end)].joined(separator: "\n")
        after = new[start..<(new.count - end)].joined(separator: "\n")
    }
}

struct RequirementDetail: View {
    @EnvironmentObject private var model: AppModel
    let owner: String
    let id: String
    let client: NativeLocalAgentRequirementSurveyClient
    let reload: Int
    let close: () -> Void
    @State private var item: RequirementSummary?
    @State private var survey: LocalAgentHostRequirementSurvey?
    @State private var plan: LocalAgentHostRequirementPlan?
    @State private var older: LocalAgentHostRequirementPlan?
    @State private var reply: String?
    @State private var evidence: [LocalAgentHostRequirementSurvey] = []
    @State private var answers: [String: LocalAgentJSONValue] = [:]
    @State private var instruction = ""
    @State private var failed = false
    @State private var message: String?
    @State private var busy = false
    @State private var generation = UUID()

    private func tr(_ zh: String, _ en: String) -> String { model.localized(zh, english: en) }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                if let message { Text(message).foregroundStyle(.orange) }
                if failed {
                    RequirementReadError { Task { await read() } }
                } else if let item, let survey {
                    Text(item.title).font(.title2.bold()).textSelection(.enabled)
                    Text(item.label(model)).foregroundStyle(Color.accentColor)
                    if item.phase == "answer" || item.phase == "collect" {
                        form(item, survey)
                    } else {
                        if let plan {
                            proposal(item, survey, plan)
                        } else if let reply {
                            MarkdownDocumentView(markdown: reply)
                            Button(tr("将历史回复保存为待审方案", "Save reply for review")) {
                                write { _ = try await client.planClient.saveSourceReply(ownerUserID: owner, survey: survey, markdown: reply) }
                            }
                        }
                        ForEach(evidence) { entry in
                            DisclosureGroup(entry.title) {
                                RequirementQuestions(survey: entry, answers: .constant(entry.answers ?? [:])).disabled(true)
                            }
                        }
                    }
                    Divider()
                    Button(tr("返回来源", "Open source")) { navigate(item) }
                } else { ProgressView() }
            }
            .frame(maxWidth: .infinity, alignment: .leading).padding(18)
            .disabled(busy)
        }
        .task(id: reload) { if !busy { await read() } }
    }

    @ViewBuilder
    private func form(_ item: RequirementSummary, _ survey: LocalAgentHostRequirementSurvey) -> some View {
        if let description = survey.description { Text(description) }
        let required = survey.questions.filter(\.required)
        let key = RequirementDrafts.Key(owner: owner, id: id, version: survey.version)
        let questions = RequirementQuestions(survey: survey, answers: Binding(
            get: { answers },
            set: { value in
                guard owner == model.localProjectOwnerUserID else { return }
                answers = value
                model.requirementDrafts[key] = value
            }
        ))
        let progress = "\(required.filter { questions.hasValidAnswer($0) }.count)/\(required.count)"
        Text(tr("必填 \(progress)", "Required \(progress)")).font(.caption)
        questions
        Button(item.phase == "collect" ? tr("提交回答", "Submit answers") : tr("提交并继续规划", "Submit and continue planning")) {
            write {
                _ = try await client.resolve(ownerUserID: owner, surveyID: id, expectedVersion: survey.version, answers: answers)
                model.requirementDrafts.discard(owner: owner, id: id)
            }
        }.buttonStyle(.borderedProminent).disabled(!questions.canSubmit)
    }

    @ViewBuilder
    private func proposal(_ item: RequirementSummary, _ survey: LocalAgentHostRequirementSurvey,
                          _ plan: LocalAgentHostRequirementPlan) -> some View {
        MarkdownDocumentView(markdown: plan.markdown)
        if plan.revision > 1 {
            Menu(tr("对比历史版本", "Compare versions")) {
                ForEach((1..<plan.revision).reversed(), id: \.self) { version in
                    Button("v\(version)") {
                        Task {
                            do {
                                let past = try await client.planClient.get(ownerUserID: owner, survey: survey, revision: version)
                                if self.plan == plan, past?.planID == plan.planID { older = past }
                            } catch { message = tr("无法读取历史版本。", "Could not load version.") }
                        }
                    }
                }
            }
            if let older {
                DisclosureGroup("v\(older.revision) → v\(plan.revision)", isExpanded: Binding(
                    get: { true }, set: { if !$0 { self.older = nil } }
                )) {
                    let delta = RequirementChange(older.markdown, plan.markdown)
                    VStack(alignment: .leading, spacing: 10) {
                        if !delta.before.isEmpty {
                            Text("− v\(older.revision)").foregroundStyle(.red)
                            Text(delta.before).textSelection(.enabled)
                        }
                        if !delta.after.isEmpty {
                            Text("+ v\(plan.revision)").foregroundStyle(.green)
                            Text(delta.after).textSelection(.enabled)
                        }
                        if delta.before.isEmpty && delta.after.isEmpty {
                            Text(tr("正文相同", "No text changes"))
                        }
                        DisclosureGroup(tr("查看旧版全文", "Read earlier version")) {
                            MarkdownDocumentView(markdown: older.markdown)
                        }
                        if older.confirmedAtUnixMs != nil && item.team_id == nil {
                            Button(tr("引用第 \(older.revision) 版", "Cite version \(older.revision)")) {
                                navigate(item, reference: older)
                            }
                        }
                    }
                }
            }
        }
        if item.phase == "review" {
            reviewActions(item, survey, plan)
        }
        if plan.confirmedAtUnixMs != nil && item.team_id == nil {
            Button(tr("引用此版到原对话", "Add reference to original draft")) { navigate(item, reference: plan) }
        }
        if !item.tasks.isEmpty {
            Text(tr("引用此方案的任务", "Tasks using this plan")).fontWeight(.semibold)
            ForEach(item.tasks, id: \.task_id) { task in
                Text("\(task.title) · v\(task.revision) · \(task.status)").textSelection(.enabled)
            }
        }
    }

    @ViewBuilder
    private func reviewActions(_ item: RequirementSummary, _ survey: LocalAgentHostRequirementSurvey,
                               _ plan: LocalAgentHostRequirementPlan) -> some View {
        let version = plan.revision
        let text = switch item.confirmation_effect {
        case "deliver_plan": tr("只保存本版，暂不开发。", "Save this version without implementation.")
        case "execute_plan": tr("确认后将按原授权继续任务。", "Continue the task within the original authorization.")
        case "continue": tr("确认后原流程可按已有授权继续。", "The original workflow can resume under its existing authorization.")
        default: tr("请先核对原对话，待当前轮次结束后刷新。", "Check the source and refresh after the active turn finishes.")
        }
        Text(text)
        Button(item.confirmation_effect == "execute_plan" ? tr("确认并继续原任务", "Confirm and continue task")
               : tr("确认第 \(version) 版", "Confirm version \(version)")) {
            write {
                _ = try await client.planClient.confirmReconciled(ownerUserID: owner, survey: survey, plan: plan, item: item)
            }
        }.buttonStyle(.borderedProminent)
            .disabled(!["deliver_plan", "execute_plan", "continue"].contains(item.confirmation_effect ?? ""))
        if item.can_revise {
            DisclosureGroup(tr("提出修改", "Request changes")) {
                TextField(tr("写下修改意见", "Describe your changes"), text: $instruction, axis: .vertical)
                    .lineLimit(3...10)
                Button(tr("提交修改意见", "Request a revision")) {
                    write {
                        try await client.revise(owner: owner, survey: survey, plan: plan, item: item, instruction: instruction)
                        instruction = ""
                    }
                }
                .disabled(instruction.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || instruction.utf8.count > 1000)
                if instruction.utf8.count > 1000 { Text(tr("请缩短修改意见。", "Shorten your feedback.")) }
            }
        }
    }

    private func navigate(_ item: RequirementSummary, reference: LocalAgentHostRequirementPlan? = nil) {
        guard owner == model.localProjectOwnerUserID else { return }
        if let room = item.team_id, let todo = item.source_task_id {
            model.requestedAgentTeamNavigation = .init(roomID: room, todoID: todo)
            model.selection = .agentGroupChat
        } else {
            let conversation = reference?.sourceConversationID ?? item.source_conversation_id
            guard model.openConversation(conversation) else {
                message = tr("原对话已不可用。", "Source unavailable.")
                return
            }
            if let reference {
                let session = model.conversation(for: conversation)
                session.draft += (session.draft.isEmpty ? "" : "\n") + "[Plan v\(reference.revision) · \(reference.planID)] "
            }
        }
        close()
    }

    private func write(_ action: @escaping @MainActor () async throws -> Void) {
        guard !busy, owner == model.localProjectOwnerUserID else { return }
        busy = true
        generation = UUID()
        message = nil
        Task {
            do { try await action() }
            catch { message = tr("操作未能核实，已重新读取，请核对最新状态。", "Could not verify the action. Check the refreshed status.") }
            await read()
            busy = false
        }
    }

    private func read() async {
        guard owner == model.localProjectOwnerUserID else { return }
        let token = UUID()
        generation = token
        do {
            guard let next = try await client.inbox(owner: owner, survey: id, limit: 1).items.first else {
                throw URLError(.cannotParseResponse)
            }
            if next == item && !failed && !busy { return }
            let source = try await client.get(ownerUserID: owner, surveyID: id)
            guard source.projectResourceID == next.project_resource_id, source.sourceConversationID == next.source_conversation_id,
                  source.status == .open ? ["answer", "collect", "expired"].contains(next.phase) : !["answer","collect"].contains(next.phase)
            else { throw URLError(.cannotParseResponse) }
            var current: LocalAgentHostRequirementPlan?
            var history = [LocalAgentHostRequirementSurvey]()
            var response: String?
            if let revision = next.revision {
                current = try await client.planClient.get(ownerUserID: owner, survey: source, revision: revision)
                guard let current, next.matches(current), (current.confirmedAtUnixMs != nil) == (next.phase == "confirmed")
                else { throw URLError(.cannotParseResponse) }
            } else if next.phase == "submitted", case let .completed(content) = try await client.followUp(ownerUserID: owner, survey: source) {
                response = content
            }
            for key in next.evidence_ids.isEmpty ? [id] : next.evidence_ids {
                let entry = key == id ? source : try await client.get(ownerUserID: owner, surveyID: key)
                if entry.projectResourceID == next.project_resource_id && !entry.questions.isEmpty { history.append(entry) }
            }
            guard token == generation, model.localProjectOwnerUserID == owner, !Task.isCancelled else { return }
            let open = next.phase == "answer" || next.phase == "collect"
            model.requirementDrafts.discard(owner: owner, id: id, keeping: open ? source.version : nil)
            answers = model.requirementDrafts[.init(owner: owner, id: id, version: source.version)]
            if current?.revision != plan?.revision { older = nil; instruction = "" }
            survey = source
            item = next
            plan = current
            evidence = history
            reply = response
            failed = false
        } catch {
            if token == generation && !Task.isCancelled { failed = true }
        }
    }
}
