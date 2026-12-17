import ChatOSCore
import SwiftUI

struct AskUserPromptCardView: View {
    @Environment(\.chatLanguage) private var language
    @ObservedObject var conversation: ConversationSessionViewModel
    let prompt: AskUserPrompt

    @State private var formState: AskUserPromptFormState

    init(conversation: ConversationSessionViewModel, prompt: AskUserPrompt) {
        self.conversation = conversation
        self.prompt = prompt
        _formState = State(initialValue: AskUserPromptFormState(prompt: prompt))
    }

    var body: some View {
        Group {
            if prompt.status.isPending {
                pendingCard
            } else {
                resolvedCard
            }
        }
        .onChange(of: prompt.status) {
            guard !prompt.status.isPending else { return }
            formState.clearSecretValues(fields: prompt.fields)
        }
    }

    private var pendingCard: some View {
        VStack(alignment: .leading, spacing: 16) {
            header

            if !prompt.message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                MarkdownDocumentView(
                    markdown: prompt.message,
                    allowsTextSelection: false
                )
                    .foregroundStyle(.secondary)
            }

            if hasUnsupportedSensitiveFields {
                Label(
                    language.localized(
                        "此请求包含密码、令牌或其他凭据。为防止凭据进入 Local Agent IPC 或数据库，客户端不会显示或提交这些字段。请取消请求，在目标页面中自行完成登录后，让任务继续。",
                        english: "This request contains a password, token, or other credential. To keep credentials out of Local Agent IPC and its database, these fields cannot be displayed or submitted. Cancel the request, authenticate directly in the target UI, then continue the task."
                    ),
                    systemImage: "lock.shield.fill"
                )
                .appFont(.caption)
                .foregroundStyle(.orange)
            }

            if !safeFields.isEmpty {
                fieldsForm
            }

            if let choice = prompt.choice {
                choiceForm(choice)
            }

            if let error = conversation.askUserPromptErrors[prompt.id] {
                Label(error, systemImage: "exclamationmark.triangle.fill")
                    .appFont(.caption)
                    .foregroundStyle(.red)
            }

            actions
        }
        .padding(18)
        .frame(maxWidth: 760, alignment: .leading)
        .background(AppPalette.surface, in: RoundedRectangle(cornerRadius: 16))
        .overlay {
            RoundedRectangle(cornerRadius: 16)
                .stroke(AppPalette.ai.opacity(0.30), lineWidth: 1)
        }
        .shadow(color: AppPalette.ai.opacity(0.08), radius: 12, y: 4)
    }

    private var header: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: "questionmark.bubble.fill")
                .appFont(.system(size: 18, weight: .semibold))
                .foregroundStyle(AppPalette.ai)
                .frame(width: 34, height: 34)
                .background(AppPalette.aiSoft, in: RoundedRectangle(cornerRadius: 10))

            VStack(alignment: .leading, spacing: 4) {
                Text(prompt.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                     ? language.localized("需要你的输入", english: "Your input is needed")
                     : prompt.title)
                    .appFont(.headline)
                Text(language.localized("任务正在等待你的答复", english: "The task is waiting for your response"))
                    .appFont(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 12)
            StatusCapsule(title: language.localized("待处理", english: "Pending"), color: AppPalette.ai)
        }
    }

    private var fieldsForm: some View {
        LazyVGrid(
            columns: [GridItem(.adaptive(minimum: 260), spacing: 14, alignment: .top)],
            alignment: .leading,
            spacing: 14
        ) {
            ForEach(safeFields) { field in
                VStack(alignment: .leading, spacing: 7) {
                    HStack(spacing: 3) {
                        Text(field.label).appFont(.subheadline.weight(.medium))
                        if field.isRequired {
                            Text("*").foregroundStyle(.red)
                        }
                    }
                    if let description = field.description {
                        Text(description)
                            .appFont(.caption)
                            .foregroundStyle(.secondary)
                    }
                    fieldControl(field)
                }
            }
        }
    }

    @ViewBuilder
    private func fieldControl(_ field: AskUserField) -> some View {
        if field.isSecret {
            SecureField(field.placeholder ?? "", text: binding(for: field.key))
                .textFieldStyle(.plain)
                .askUserInputStyle()
        } else if field.isMultiline {
            ZStack(alignment: .topLeading) {
                if formState.values[field.key, default: ""].isEmpty,
                   let placeholder = field.placeholder,
                   !placeholder.isEmpty {
                    Text(placeholder)
                        .appFont(.body)
                        .foregroundStyle(.tertiary)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 8)
                }
                TextEditor(text: binding(for: field.key))
                    .scrollContentBackground(.hidden)
                    .appFont(.body)
                    .frame(minHeight: 86)
            }
            .askUserInputStyle()
        } else {
            TextField(field.placeholder ?? "", text: binding(for: field.key))
                .textFieldStyle(.plain)
                .askUserInputStyle()
        }
    }

    private func choiceForm(_ choice: AskUserChoice) -> some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 6) {
                Text(choice.allowsMultiple
                     ? language.localized("请选择（可多选）", english: "Select one or more")
                     : language.localized("请选择", english: "Select one"))
                    .appFont(.subheadline.weight(.medium))
                if choice.minimumSelectionCount > 0 {
                    Text(selectionHint(choice))
                        .appFont(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            LazyVGrid(
                columns: [GridItem(.adaptive(minimum: 240), spacing: 10)],
                alignment: .leading,
                spacing: 10
            ) {
                ForEach(choice.options) { option in
                    choiceButton(option, choice: choice)
                }
            }
        }
    }

    private func choiceButton(_ option: AskUserChoiceOption, choice: AskUserChoice) -> some View {
        let selected = formState.selection.contains(option.value)
        return Button {
            toggle(option.value, in: choice)
        } label: {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: choice.allowsMultiple
                      ? (selected ? "checkmark.square.fill" : "square")
                      : (selected ? "circle.inset.filled" : "circle"))
                    .foregroundStyle(selected ? AppPalette.ai : .secondary)
                    .appFont(.system(size: 16, weight: .medium))
                VStack(alignment: .leading, spacing: 3) {
                    Text(option.label)
                        .appFont(.subheadline.weight(.medium))
                        .foregroundStyle(.primary)
                    if let description = option.description {
                        Text(description)
                            .appFont(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                Spacer(minLength: 0)
            }
            .padding(11)
            .frame(maxWidth: .infinity, minHeight: 48, alignment: .leading)
            .background(
                selected ? AppPalette.ai.opacity(0.08) : AppPalette.inputSurface,
                in: RoundedRectangle(cornerRadius: 11)
            )
            .overlay {
                RoundedRectangle(cornerRadius: 11)
                    .stroke(selected ? AppPalette.ai.opacity(0.55) : AppPalette.border, lineWidth: 1)
            }
        }
        .buttonStyle(.plain)
    }

    private var actions: some View {
        HStack(spacing: 10) {
            if prompt.allowsCancel || hasUnsupportedSensitiveFields {
                Button(language.localized("取消请求", english: "Cancel Request")) {
                    conversation.cancelAskUserPrompt(prompt)
                }
                .buttonStyle(.bordered)
                .disabled(isSubmitting)
            }
            Spacer()
            if !hasUnsupportedSensitiveFields {
                Button {
                    conversation.submitAskUserPrompt(prompt, submission: submission)
                } label: {
                    if isSubmitting {
                        ProgressView().controlSize(.small)
                    } else {
                        Label(language.localized("确认提交", english: "Submit"), systemImage: "checkmark")
                    }
                }
                .buttonStyle(.borderedProminent)
                .tint(AppPalette.ai)
                .disabled(!isValid || isSubmitting)
            }
        }
    }

    private var resolvedCard: some View {
        HStack(spacing: 11) {
            Image(systemName: resolvedIcon)
                .foregroundStyle(resolvedColor)
                .appFont(.system(size: 16, weight: .semibold))
            VStack(alignment: .leading, spacing: 2) {
                Text(prompt.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                     ? language.localized("交互请求", english: "Interactive Request")
                     : prompt.title)
                    .appFont(.subheadline.weight(.medium))
                Text(resolvedTitle)
                    .appFont(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 11)
        .frame(maxWidth: 760, alignment: .leading)
        .background(resolvedColor.opacity(0.06), in: RoundedRectangle(cornerRadius: 12))
        .overlay {
            RoundedRectangle(cornerRadius: 12)
                .stroke(resolvedColor.opacity(0.18), lineWidth: 1)
        }
    }

    private var submission: AskUserSubmission {
        formState.submission(for: prompt)
    }

    private var isValid: Bool {
        formState.isValid(for: prompt)
    }

    private var isSubmitting: Bool {
        conversation.isSubmitting(promptID: prompt.id)
    }

    private var safeFields: [AskUserField] {
        prompt.fields.filter { !$0.isSensitiveCredentialField }
    }

    private var hasUnsupportedSensitiveFields: Bool {
        safeFields.count != prompt.fields.count
    }

    private func binding(for key: String) -> Binding<String> {
        Binding(
            get: { formState.values[key, default: ""] },
            set: { formState.values[key] = $0 }
        )
    }

    private func toggle(_ value: String, in choice: AskUserChoice) {
        formState.toggleSelection(value, in: choice)
    }

    private func selectionHint(_ choice: AskUserChoice) -> String {
        if choice.minimumSelectionCount == choice.maximumSelectionCount {
            return language.localized(
                "选择 \(choice.minimumSelectionCount) 项",
                english: "Select \(choice.minimumSelectionCount)"
            )
        }
        return language.localized(
            "选择 \(choice.minimumSelectionCount)–\(choice.maximumSelectionCount) 项",
            english: "Select \(choice.minimumSelectionCount)–\(choice.maximumSelectionCount)"
        )
    }

    private var resolvedTitle: String {
        switch prompt.status {
        case .ok: language.localized("已提交，任务将继续执行", english: "Submitted. The task will continue.")
        case .canceled: language.localized("已取消", english: "Canceled")
        case .timeout: language.localized("已超时", english: "Timed out")
        case .failed: language.localized("处理失败", english: "Failed")
        case .pending: language.localized("待处理", english: "Pending")
        }
    }

    private var resolvedIcon: String {
        switch prompt.status {
        case .ok: "checkmark.circle.fill"
        case .canceled: "xmark.circle.fill"
        case .timeout: "clock.badge.exclamationmark.fill"
        case .failed: "exclamationmark.triangle.fill"
        case .pending: "questionmark.circle.fill"
        }
    }

    private var resolvedColor: Color {
        switch prompt.status {
        case .ok: .green
        case .canceled, .timeout: .secondary
        case .failed: .red
        case .pending: AppPalette.ai
        }
    }
}

private extension View {
    func askUserInputStyle() -> some View {
        padding(.horizontal, 10)
            .padding(.vertical, 8)
            .background(AppPalette.inputSurface, in: RoundedRectangle(cornerRadius: 10))
            .overlay {
                RoundedRectangle(cornerRadius: 10)
                    .stroke(AppPalette.border, lineWidth: 1)
            }
    }
}
