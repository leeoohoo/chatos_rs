import ChatOSAgentRuntime
import ChatOSCore
import SwiftUI

enum AgentRunPresentation {
    static func detail(_ event: AgentRunEvent, language: ChatOSLanguage) -> String {
        // Old checkpoints used business acceptance language for a runtime event.
        // Translate just those exact diagnostics, preserving the audit record.
        switch (event.kind, event.detail) {
        case ("completion_detected", "业务数据已通过本地完整性校验，无需再次调用模型"),
             ("completion_detected", "已收到本轮处理结果，无需再次调用模型"):
            language.localized("已收到本轮处理结果，无需再次调用模型", english: "Turn result received. No further model call needed.")
        case ("completed", "业务完成条件已确认"), ("completed", "本轮运行已结束"):
            language.localized("本轮运行已结束", english: "Run ended")
        default: event.detail
        }
    }

    static func state(_ report: AgentRequestReport?, language: ChatOSLanguage) -> String {
        switch report?.state {
        case .inProgress: language.localized("进行中", english: "In progress")
        case .delivered: language.localized("已交付", english: "Delivered")
        case .blocked: language.localized("遇到阻碍", english: "Blocked")
        case .needsInput: language.localized("等待补充信息", english: "Awaiting input")
        case nil: language.localized("本轮未报告委托进度", english: "No request update this turn")
        }
    }

    static func origin(_ origin: AgentRequestReport.Origin, language: ChatOSLanguage) -> String {
        switch origin {
        case .request: language.localized("原始委托", english: "Original request")
        case .project: language.localized("项目要求", english: "Project requirements")
        case .environment: language.localized("执行环境", english: "Environment")
        case .agentChoice: language.localized("Agent 自选方案", english: "Agent’s chosen method")
        case .unknown: language.localized("尚未确认", english: "Unconfirmed")
        }
    }
}

struct AgentRequestReportView: View {
    let report: AgentRequestReport?
    let language: ChatOSLanguage

    var body: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 6) {
                Text(verbatim: AgentRunPresentation.state(report, language: language))
                    .font(.callout.weight(.medium))
                line(language.localized("依据", english: "Evidence"), report?.evidence)
                if let origin = report?.constraintOrigin {
                    line(language.localized("限制来源", english: "Constraint source"),
                         AgentRunPresentation.origin(origin, language: language))
                }
                line(language.localized("阻碍", english: "Obstacle"), report?.constraint)
                if let previous = report?.priorConstraints, !previous.isEmpty {
                    Text(verbatim: language.localized("此前报告，尚未确认解除", english: "Earlier reports without a resolution"))
                        .font(.caption).foregroundStyle(.secondary)
                    ForEach(previous, id: \.ref) { item in
                        DisclosureGroup {
                            line(language.localized("当时依据", english: "Earlier evidence"), item.evidence)
                        } label: {
                            line(AgentRunPresentation.origin(item.origin, language: language), item.constraint)
                        }
                    }
                    if let count = report?.omittedConstraints {
                        Text(verbatim: language.localized("另有 \(count) 项历史记录", english: "\(count) more observations"))
                            .font(.caption)
                    }
                }
                line(language.localized("替代方案", english: "Alternative"), report?.alternative)
                line(language.localized("下一步", english: "Next step"), report?.nextStep)
                if let evidence = report?.priorEvidence, !evidence.isEmpty {
                    DisclosureGroup {
                        ForEach(evidence, id: \.self) { entry in
                            Text(verbatim: entry).font(.callout).textSelection(.enabled)
                        }
                        if let count = report?.omittedEvidence {
                            Text(verbatim: language.localized("中间省略 \(count) 条", english: "\(count) entries omitted"))
                                .font(.caption)
                        }
                    } label: {
                        Text(verbatim: language.localized("此前各轮的核验记录", english: "Earlier checks"))
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .textSelection(.enabled)
        } label: {
            Text(verbatim: language.localized("委托进度（Agent 报告）", english: "Request progress reported by the Agent"))
        }
    }

    @ViewBuilder
    private func line(_ title: String, _ text: String?) -> some View {
        if let text {
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                Text(verbatim: title).foregroundStyle(.secondary)
                Text(verbatim: text)
            }
            .font(.callout)
        }
    }
}
