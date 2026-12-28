import ChatOSConnector
import SwiftUI

enum RequirementPlanConfirmationPresentation {
    static let confirmedTitle = "方案已确认"
    static let confirmedDetail = "当前版本已固定。请在原对话中查看后续进度。"
    static let returnToConversationTitle = "查看原任务进度"
}

/// The answer receipt and the model's follow-up are separate facts. Only show
/// the exact source Run's user-facing final reply; submission alone is not success.
struct RequirementSurveyFollowUpView: View {
    @EnvironmentObject private var model: AppModel
    let survey: LocalAgentHostRequirementSurvey
    let client: NativeLocalAgentRequirementSurveyClient
    let eventHub: NativeLocalAgentEventHub?
    @State private var followUp: RequirementSurveyFollowUp?
    @State private var loadFailed = false
    @State private var plan: LocalAgentHostRequirementPlan?
    @State private var summary: RequirementSummary?
    @State private var planFollowUp: RequirementSurveyFollowUp?
    @State private var sourceTeamRoute: LocalAgentRequirementSurveyTeamRoute?
    @State private var confirming = false
    @State private var refreshing = false
    @State private var confirmationError: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Label("方案与后续回复", systemImage: "doc.text")
                .appFont(.title3.weight(.semibold))
            if loadFailed {
                Text("暂时无法读取后续结果，请重试。")
                Button("重试") { Task { await refresh() } }
            } else if let plan {
                HStack {
                    Text("方案版本")
                    Text(String(plan.revision)).monospacedDigit()
                    Spacer()
                    if plan.confirmedAtUnixMs != nil {
                        Label("方案已确认", systemImage: "checkmark.seal")
                    } else {
                        Label("待你确认", systemImage: "person.crop.circle.badge.questionmark")
                            .fontWeight(.semibold)
                            .foregroundStyle(AppPalette.ai)
                    }
                }
                if plan.confirmedAtUnixMs == nil {
                    VStack(alignment: .leading, spacing: 9) {
                        Text(model.localized(
                            "请审阅下方方案，确认后将固定此版本，原流程可按既有授权继续。",
                            english: "Confirm to lock this version. The original workflow may resume under existing authorization."
                        ))
                        .appFont(.callout.weight(.medium))
                        Button { Task { await confirm(plan) } } label: {
                            if confirming {
                                Label("确认中…", systemImage: "arrow.triangle.2.circlepath")
                            } else {
                                Text(model.localized("确认第 \(plan.revision) 版", english: "Confirm Version \(plan.revision)"))
                            }
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(confirming || refreshing || !planGenerationSucceeded)
                        if !planGenerationSucceeded {
                            Text(model.localized("当前版本已保存，规划任务正在收尾。", english: "This version is saved. The planning task is finishing up."))
                                .foregroundStyle(.secondary)
                        }
                    }
                    .padding(12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(AppPalette.ai.opacity(0.08), in: RoundedRectangle(cornerRadius: 10))
                }
                if let confirmationError {
                    Text(confirmationError)
                        .foregroundStyle(.secondary)
                    Button(refreshing ? "刷新中…" : "刷新") { Task { await refresh() } }
                        .disabled(refreshing || confirming)
                }
                MarkdownDocumentView(markdown: plan.markdown)
                if plan.confirmedAtUnixMs != nil {
                    VStack(alignment: .leading, spacing: 10) {
                        Label(RequirementPlanConfirmationPresentation.confirmedTitle, systemImage: "checkmark.circle")
                            .fontWeight(.medium)
                        Text(RequirementPlanConfirmationPresentation.confirmedDetail)
                            .foregroundStyle(.secondary)
                        Button {
                            if let sourceTeamRoute {
                                model.requestedAgentTeamNavigation = .init(
                                    roomID: sourceTeamRoute.roomID,
                                    todoID: sourceTeamRoute.todoID
                                )
                                model.selection = .agentGroupChat
                            } else {
                                _ = model.openConversation(plan.sourceConversationID)
                            }
                        } label: {
                            Label(RequirementPlanConfirmationPresentation.returnToConversationTitle, systemImage: "bubble.left.and.bubble.right")
                        }
                        .buttonStyle(.borderedProminent)
                    }
                    .padding(12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.green.opacity(0.08), in: RoundedRectangle(cornerRadius: 10))
                }
            } else {
                statusMessage(followUp)
                if case let .completed(markdown) = followUp {
                    Text("可将历史回复保存为方案，审阅后再决定是否确认。")
                        .foregroundStyle(.secondary)
                    Button("保存为待审方案") { Task { await adopt(markdown) } }
                        .disabled(confirming || refreshing)
                    if let confirmationError {
                        Text(confirmationError)
                        Button(refreshing ? "刷新中…" : "刷新") { Task { await refresh() } }
                            .disabled(refreshing || confirming)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(18)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
        .task(id: survey.version) {
            let updates = await eventHub?.updates()
            await refresh()
            if let updates {
                for await update in updates {
                    guard !Task.isCancelled else { return }
                    guard update.ownerUserID == survey.ownerUserID else { continue }
                    switch update.kind {
                    case .reconcile: await refresh()
                    case let .events(events):
                        if events.contains(where: {
                            ($0.runID == survey.sourceRunID || $0.runID == plan?.sourceRunID || $0.eventType.hasPrefix("requirement_plan_"))
                                && RequirementSurveyMonitoringPolicy.shouldRefresh(forEventTypes: [$0.eventType])
                        }) { await refresh() }
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func statusMessage(_ status: RequirementSurveyFollowUp?) -> some View {
                switch status {
                case let .completed(markdown):
                    MarkdownDocumentView(markdown: markdown)
                case .processing:
                    Label("正在根据你的回答整理需求与后续方案…", systemImage: "sparkles")
                case .waitingForInput:
                    Text("还需要补充信息，请查看待填写调研或原对话。")
                case .needsReview:
                    Text("后续处理已暂停，请在原对话中查看需要处理的事项。")
                case .failed:
                    Text("后续处理未完成，请在原对话中查看原因并重试。")
                case .cancelled:
                    Text("后续处理已取消，你提交的回答仍已保留。")
                case .completedWithoutReply:
                    Text("后续处理已结束，暂无方案回复。请在原对话中查看详情。")
                case .awaitingAnswers:
                    Text("请先填写并提交调研。")
                case nil:
                    ProgressView().controlSize(.small)
                }
    }

    private var planGenerationSucceeded: Bool {
        if let summary {
            return summary.phase == "review" && summary.confirmation_effect != "busy"
        }
        return switch planFollowUp {
        case .completed, .completedWithoutReply: true
        default: false
        }
    }

    @MainActor
    private func refresh() async {
        guard !refreshing else { return }
        refreshing = true
        defer { refreshing = false }
        do {
            let result = try await client.followUp(ownerUserID: survey.ownerUserID, survey: survey)
            let teamRoute = try await client.sourceTeamRoute(
                ownerUserID: survey.ownerUserID,
                survey: survey
            )
            let currentPlan = try await client.planClient.get(ownerUserID: survey.ownerUserID, survey: survey)
            let currentItem = try? await client.inbox(owner: survey.ownerUserID, survey: survey.id, limit: 1).items.first
            var currentPlanFollowUp: RequirementSurveyFollowUp?
            if let currentPlan {
                currentPlanFollowUp = try await client.planClient.sourceFollowUp(ownerUserID: survey.ownerUserID, plan: currentPlan)
            }
            guard !Task.isCancelled else { return }
            followUp = result
            sourceTeamRoute = teamRoute
            plan = currentPlan
            summary = currentItem
            planFollowUp = currentPlanFollowUp
            loadFailed = false
            confirmationError = nil
        } catch {
            guard !Task.isCancelled else { return }
            loadFailed = true
        }
    }

    @MainActor
    private func confirm(_ currentPlan: LocalAgentHostRequirementPlan) async {
        guard !confirming else { return }
        confirming = true
        defer { confirming = false }
        do {
            plan = try await client.planClient.confirmReconciled(ownerUserID: survey.ownerUserID, survey: survey, plan: currentPlan, item: summary)
            confirmationError = nil
        } catch {
            await reconcileConfirmationFailure(currentPlan)
        }
    }

    @MainActor
    private func adopt(_ markdown: String) async {
        guard !confirming else { return }
        confirming = true
        defer { confirming = false }
        do {
            let saved = try await client.planClient.saveSourceReply(ownerUserID: survey.ownerUserID, survey: survey, markdown: markdown)
            plan = saved
            planFollowUp = followUp
            await refresh()
            confirmationError = nil
        } catch {
            if let currentPlan = plan {
                await reconcileConfirmationFailure(currentPlan)
            } else {
                confirmationError = "保存尚未完成，请刷新后查看当前方案。"
            }
        }
        await refresh()
    }

    @MainActor
    private func reconcileConfirmationFailure(_ attempted: LocalAgentHostRequirementPlan) async {
        do {
            let current = try await client.planClient.get(ownerUserID: survey.ownerUserID, survey: survey)
            plan = current
            loadFailed = false
            if let current, current.planID == attempted.planID,
               current.revision == attempted.revision,
               current.confirmedAtUnixMs != nil {
                confirmationError = nil
            } else if let current, current.planID != attempted.planID || current.revision != attempted.revision {
                confirmationError = "方案已经更新，请审阅当前版本后再确认。"
            } else {
                confirmationError = "确认尚未完成，可以重试。"
            }
        } catch {
            confirmationError = "暂时无法核对确认结果，请刷新后重试。"
        }
    }
}
