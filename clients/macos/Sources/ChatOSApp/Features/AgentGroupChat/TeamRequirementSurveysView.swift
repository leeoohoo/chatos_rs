import ChatOSConnector
import SwiftUI

struct RequirementSurveyRow: View {
    let survey: LocalAgentHostRequirementSurvey
    let isRemoving: Bool
    let onOpen: () -> Void
    let onRemove: () -> Void
    @State private var isHovering = false
    private var isPlanReview: Bool { survey.status == .resolved && survey.questions.isEmpty }
    private var statusTitle: LocalizedStringKey {
        switch survey.status {
        case .open: "待填写"
        case .resolved: isPlanReview ? "方案评审" : "已提交"
        case .expired: "已失效"
        }
    }

    private var statusIcon: String {
        switch survey.status {
        case .open: "square.and.pencil"
        case .resolved: isPlanReview ? "doc.text.magnifyingglass" : "checkmark.seal.fill"
        case .expired: "clock.badge.xmark"
        }
    }

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Button(action: onOpen) { cardContent }
                .buttonStyle(.plain)
            Button(role: .destructive, action: onRemove) {
                Image(systemName: "trash")
                    .frame(width: 24, height: 24)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .disabled(isRemoving)
            .help("从需求调研列表删除")
            .accessibilityLabel("从需求调研列表删除「\(survey.title)」")
        }
        .padding(16)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14))
        .overlay { RoundedRectangle(cornerRadius: 14).stroke(statusColor.opacity(isHovering ? 0.35 : 0.14)) }
        .shadow(color: .black.opacity(isHovering ? 0.07 : 0.035), radius: isHovering ? 10 : 5, y: 3)
        .scaleEffect(isHovering ? 1.004 : 1)
        .animation(.easeOut(duration: 0.16), value: isHovering)
        .onHover { isHovering = $0 }
    }

    private var cardContent: some View {
        HStack(alignment: .top, spacing: 14) {
            Image(systemName: statusIcon)
                .font(.title3)
                .foregroundStyle(statusColor)
                .frame(width: 34, height: 34)
                .background(statusColor.opacity(0.1), in: RoundedRectangle(cornerRadius: 9))
            VStack(alignment: .leading, spacing: 6) {
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    Text(survey.title).appFont(.headline).lineLimit(1)
                    Spacer(minLength: 8)
                    Text(statusTitle)
                        .appFont(.caption)
                        .foregroundStyle(statusColor)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(statusColor.opacity(0.1), in: Capsule())
                }
                if let description = survey.description, !description.isEmpty {
                    Text(description).appFont(.body).foregroundStyle(.secondary).lineLimit(2)
                }
                HStack(spacing: 12) {
                    if !isPlanReview {
                        Label("\(survey.questions.count) 个问题", systemImage: "list.number")
                    }
                    Label(createdAt, systemImage: "clock")
                    Label(survey.sourceTaskID == nil ? "主聊天" : "任务", systemImage: survey.sourceTaskID == nil ? "bubble.left" : "checklist")
                }
                .appFont(.caption2)
                .foregroundStyle(.tertiary)
                Label(isPlanReview ? "查看方案" : "查看完整调研", systemImage: "arrow.right")
                    .appFont(.caption.weight(.semibold))
                    .foregroundStyle(statusColor)
            }
        }
        .contentShape(Rectangle())
    }

    private var statusColor: Color {
        switch survey.status {
        case .open: AppPalette.ai
        case .resolved: isPlanReview ? AppPalette.ai : .green
        case .expired: .secondary
        }
    }
    private var createdAt: String {
        Date(timeIntervalSince1970: TimeInterval(survey.createdAtUnixMs) / 1_000)
            .formatted(date: .abbreviated, time: .shortened)
    }
}

struct RequirementSurveyDetailView: View {
    let survey: LocalAgentHostRequirementSurvey
    let isSubmitting: Bool
    let followUpClient: NativeLocalAgentRequirementSurveyClient?
    let eventHub: NativeLocalAgentEventHub?
    let onBack: () -> Void
    let onSubmit: (
        LocalAgentHostRequirementSurvey,
        [String: LocalAgentJSONValue]
    ) async -> Bool

    @State private var answers: [String: LocalAgentJSONValue]

    init(
        survey: LocalAgentHostRequirementSurvey,
        isSubmitting: Bool,
        followUpClient: NativeLocalAgentRequirementSurveyClient? = nil,
        eventHub: NativeLocalAgentEventHub? = nil,
        onBack: @escaping () -> Void,
        onSubmit: @escaping (
            LocalAgentHostRequirementSurvey,
            [String: LocalAgentJSONValue]
        ) async -> Bool
    ) {
        self.survey = survey
        self.isSubmitting = isSubmitting
        self.followUpClient = followUpClient
        self.eventHub = eventHub
        self.onBack = onBack
        self.onSubmit = onSubmit
        _answers = State(initialValue: survey.answers ?? [:])
    }

    var body: some View {
        ZStack {
            Color(nsColor: .windowBackgroundColor).ignoresSafeArea()
            LinearGradient(
                colors: [AppPalette.ai.opacity(0.075), AppPalette.ai.opacity(0.025)],
                startPoint: .top,
                endPoint: .bottom
            )
            .ignoresSafeArea()
            ScrollView {
                VStack(alignment: .leading, spacing: 30) {
                    header
                    ForEach(Array(survey.questions.enumerated()), id: \.element.id) { index, question in
                        questionView(question, index: index)
                    }
                    if survey.status == .open {
                        HStack {
                            if !canSubmit {
                                Label("请完成所有必填题", systemImage: "asterisk")
                                    .appFont(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            Button {
                                Task { _ = await onSubmit(survey, answers) }
                            } label: {
                                if isSubmitting {
                                    ProgressView().controlSize(.small)
                                } else {
                                    Label("提交并继续", systemImage: "play.fill")
                                }
                            }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.large)
                            .tint(AppPalette.ai)
                            .disabled(isSubmitting || !canSubmit)
                        }
                    } else if survey.status == .expired {
                        Label("原对话或任务已结束，这份调研无法提交。你可以回到原对话继续说明需求。", systemImage: "info.circle")
                            .appFont(.body)
                            .foregroundStyle(.secondary)
                    } else {
                        if !survey.questions.isEmpty {
                            Label("你的回答已提交。下方可查看方案或后续回复。", systemImage: "checkmark.seal.fill")
                                .appFont(.body.weight(.medium))
                                .foregroundStyle(.green)
                                .padding(14)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .background(Color.green.opacity(0.08), in: RoundedRectangle(cornerRadius: 10))
                        }
                        if let followUpClient {
                            RequirementSurveyFollowUpView(survey: survey, client: followUpClient, eventHub: eventHub)
                        }
                    }
                }
                .padding(.horizontal, 32)
                .padding(.vertical, 30)
                .frame(maxWidth: 820)
                .frame(maxWidth: .infinity)
            }
            .safeAreaInset(edge: .top, spacing: 0) {
                HStack {
                    Button(action: onBack) { Label("返回调研列表", systemImage: "chevron.left") }
                        .buttonStyle(.plain)
                        .foregroundStyle(.secondary)
                    Spacer()
                }
                .padding(.horizontal, 32)
                .padding(.vertical, 14)
                .frame(maxWidth: 820)
                .frame(maxWidth: .infinity)
                .background(.ultraThinMaterial)
                .overlay(alignment: .bottom) { Divider().opacity(0.45) }
            }
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 13) {
            HStack {
                Label(survey.sourceTaskID == nil ? "主聊天需求调研" : "任务需求调研", systemImage: "list.clipboard")
                    .appFont(.caption.weight(.semibold))
                    .foregroundStyle(AppPalette.ai)
                if !survey.questions.isEmpty {
                    Text(detailStatusTitle)
                        .appFont(.caption.weight(.medium))
                        .foregroundStyle(survey.status == .open ? AppPalette.ai : (survey.status == .resolved ? .green : .secondary))
                }
            }
            Text(survey.title).appFont(.title2.weight(.bold))
            if let description = survey.description, !description.isEmpty {
                Text(description).appFont(.body).foregroundStyle(.secondary)
            }
        }
    }

    private var detailStatusTitle: LocalizedStringKey {
        switch survey.status {
        case .open: "等待你的输入"
        case .resolved: "已提交"
        case .expired: "已失效"
        }
    }

    @ViewBuilder
    private func questionView(
        _ question: LocalAgentHostRequirementSurveyQuestion,
        index: Int
    ) -> some View {
        VStack(alignment: .leading, spacing: 13) {
            HStack(alignment: .firstTextBaseline, spacing: 5) {
                Text("\(index + 1).")
                Text(question.prompt).fontWeight(.medium)
                if question.required { Text("*").foregroundStyle(.red) }
            }
            .appFont(.title3)

            switch question.responseKind {
            case .text:
                textAnswer(question)
            case .boolean:
                booleanAnswer(question)
            case .singleChoice, .multipleChoice:
                VStack(alignment: .leading, spacing: 10) {
                    ForEach(Array(question.options.enumerated()), id: \.offset) { optionIndex, option in
                        choiceButton(option, optionIndex: optionIndex, question: question)
                    }
                }
            }
        }
    }

    private func textAnswer(_ question: LocalAgentHostRequirementSurveyQuestion) -> some View {
        TextEditor(text: Binding(
            get: {
                guard case let .string(value) = answers[question.id] else { return "" }
                return value
            },
            set: { value in
                if value.isEmpty && !question.required { answers.removeValue(forKey: question.id) }
                else { answers[question.id] = .string(value) }
            }
        ))
        .scrollContentBackground(.hidden)
        .frame(minHeight: 112)
        .padding(10)
        .background(AppPalette.inputSurface, in: RoundedRectangle(cornerRadius: 9))
        .overlay { RoundedRectangle(cornerRadius: 9).stroke(AppPalette.border) }
        .disabled(survey.status != .open)
    }

    private func booleanAnswer(_ question: LocalAgentHostRequirementSurveyQuestion) -> some View {
        HStack(spacing: 10) {
            booleanButton("是", value: true, question: question)
            booleanButton("否", value: false, question: question)
        }
    }

    private func booleanButton(
        _ title: String,
        value: Bool,
        question: LocalAgentHostRequirementSurveyQuestion
    ) -> some View {
        let selected: Bool = if case let .bool(current) = answers[question.id] { current == value } else { false }
        return Button {
            guard survey.status == .open else { return }
            answers[question.id] = .bool(value)
        } label: {
            Label(title, systemImage: selected ? "checkmark.circle.fill" : "circle")
                .padding(.horizontal, 14)
                .padding(.vertical, 9)
                .background(selected ? AppPalette.ai.opacity(0.1) : AppPalette.inputSurface, in: RoundedRectangle(cornerRadius: 9))
                .overlay { RoundedRectangle(cornerRadius: 9).stroke(selected ? AppPalette.ai : AppPalette.border) }
        }
        .buttonStyle(.plain)
        .disabled(survey.status != .open)
    }

    private func choiceButton(
        _ option: String,
        optionIndex: Int,
        question: LocalAgentHostRequirementSurveyQuestion
    ) -> some View {
        let selected = selectedOptions(for: question).contains(option)
        return Button {
            guard survey.status == .open else { return }
            if question.responseKind == .singleChoice {
                answers[question.id] = .string(option)
            } else {
                var values = selectedOptions(for: question)
                if selected { values.removeAll { $0 == option } }
                else { values.append(option) }
                if values.isEmpty && !question.required { answers.removeValue(forKey: question.id) }
                else { answers[question.id] = .array(values.map(LocalAgentJSONValue.string)) }
            }
        } label: {
            HStack(spacing: 10) {
                Image(systemName: selected
                    ? (question.responseKind == .multipleChoice ? "checkmark.square.fill" : "record.circle.fill")
                    : (question.responseKind == .multipleChoice ? "square" : "circle"))
                    .foregroundStyle(selected ? AppPalette.ai : .secondary)
                Text(option).appFont(.body).foregroundStyle(.primary)
                Spacer()
                Text(optionLetter(optionIndex)).appFont(.caption2).foregroundStyle(.tertiary)
            }
            .padding(10)
            .background(AppPalette.inputSurface, in: RoundedRectangle(cornerRadius: 9))
            .overlay { RoundedRectangle(cornerRadius: 9).stroke(selected ? AppPalette.ai : AppPalette.border) }
        }
        .buttonStyle(.plain)
        .disabled(survey.status != .open)
    }

    private func selectedOptions(
        for question: LocalAgentHostRequirementSurveyQuestion
    ) -> [String] {
        switch answers[question.id] {
        case let .string(value): [value]
        case let .array(values): values.compactMap {
            guard case let .string(value) = $0 else { return nil }
            return value
        }
        default: []
        }
    }

    private var canSubmit: Bool {
        survey.questions.allSatisfy { question in
            guard question.required else { return isValidOptionalAnswer(question) }
            return hasValidAnswer(question)
        }
    }

    private func isValidOptionalAnswer(_ question: LocalAgentHostRequirementSurveyQuestion) -> Bool {
        answers[question.id] == nil || hasValidAnswer(question)
    }

    private func hasValidAnswer(_ question: LocalAgentHostRequirementSurveyQuestion) -> Bool {
        switch (question.responseKind, answers[question.id]) {
        case let (.text, .string(value)): !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        case (.boolean, .bool): true
        case let (.singleChoice, .string(value)): question.options.contains(value)
        case let (.multipleChoice, .array(values)):
            !values.isEmpty && values.allSatisfy {
                guard case let .string(value) = $0 else { return false }
                return question.options.contains(value)
            }
        default: false
        }
    }

    private func optionLetter(_ index: Int) -> String {
        guard index >= 0, index < 26 else { return "\(index + 1)" }
        return String(UnicodeScalar(65 + index)!)
    }
}
