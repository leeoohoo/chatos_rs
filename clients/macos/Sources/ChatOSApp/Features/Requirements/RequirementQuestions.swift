import ChatOSConnector
import ChatOSCore
import SwiftUI

struct RequirementQuestions: View {
    @Environment(\.chatLanguage) private var language
    let survey: LocalAgentHostRequirementSurvey
    @Binding var answers: [String: LocalAgentJSONValue]

    var body: some View {
        ForEach(Array(survey.questions.enumerated()), id: \.element.id) { index, question in
            questionView(question, index: index)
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
            booleanButton(language.localized("是", english: "Yes"), value: true, question: question)
            booleanButton(language.localized("否", english: "No"), value: false, question: question)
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

    var canSubmit: Bool {
        survey.questions.allSatisfy { question in
            guard question.required else { return isValidOptionalAnswer(question) }
            return hasValidAnswer(question)
        }
    }

    private func isValidOptionalAnswer(_ question: LocalAgentHostRequirementSurveyQuestion) -> Bool {
        answers[question.id] == nil || hasValidAnswer(question)
    }

    func hasValidAnswer(_ question: LocalAgentHostRequirementSurveyQuestion) -> Bool {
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
