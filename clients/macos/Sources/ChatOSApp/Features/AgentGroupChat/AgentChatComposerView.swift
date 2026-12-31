import AppKit
import ChatOSCore
import SwiftUI
import UniformTypeIdentifiers

struct AgentChatComposerView<LeadingControl: View>: View {
    @Environment(\.chatLanguage) private var language
    @ObservedObject var state: AgentChatComposerState
    let isSending: Bool
    var onRestoreProjects: (Set<String>) -> Void = { _ in }
    var sendDisabled = false
    var isRevising = false
    var onPause: (() -> Void)? = nil
    let placeholder: String
    let mentionCandidates: [AgentChatMentionCandidate]
    let onMentionSelected: (String) -> Void
    let onSend: () -> Void
    @ViewBuilder let leadingControl: () -> LeadingControl

    @State private var showsFileImporter = false
    @State private var previewedAttachment: ConversationAttachmentDraft?
    @State private var isDropTargeted = false
    @State private var highlightedMentionID: String?
    @State private var suppressesMentionSuggestions = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            controls
            if state.unsentCount > 0 {
                HStack {
                    Label(language.localized("未发送的草稿（\(state.unsentCount)）", english: "Unsent drafts (\(state.unsentCount))"),
                          systemImage: "exclamationmark.triangle")
                    if state.reservesEditor {
                        Text(language.localized("暂存草稿已达上限，发送结束后可继续输入", english: "Draft limit reached. Editing resumes after this send."))
                    } else if !state.canRestore {
                        Text(language.localized("发送或清空当前输入后可恢复", english: "Send or clear the current draft to restore"))
                    }
                    Spacer()
                    Button(language.localized("恢复草稿", english: "Restore draft")) {
                        Task {
                            if let projects = await state.restoreAvailable() { onRestoreProjects(projects) }
                        }
                    }
                    .disabled(!state.canRestore || isSending || !state.readyForSubmission || isRevising)
                }
                .font(.callout)
            }
            if state.isImporting {
                HStack {
                    ProgressView().controlSize(.small)
                    Text(language.localized("正在读取附件…", english: "Reading attachments…"))
                }.font(.callout)
            }
            if let warning = state.persistenceError {
                Label(warning, systemImage: "exclamationmark.triangle").font(.callout).foregroundStyle(.orange)
            }
            attachmentStrip
            errorView
            if isRevising, let warning = state.revisionWarning(language) {
                Label(warning, systemImage: "exclamationmark.circle").font(.callout).foregroundStyle(.orange)
            }
            inputWithMentionSuggestions
        }
        .disabled(state.reservesEditor)
        .onDisappear { Task { await state.flush() } }
        .padding(12)
        .background(AppPalette.surfaceSubtle, in: RoundedRectangle(cornerRadius: 13))
        .overlay {
            RoundedRectangle(cornerRadius: 13)
                .stroke(AppPalette.border, lineWidth: 1)
        }
        .shadow(color: .black.opacity(0.05), radius: 8, y: 2)
        .overlay {
            if isDropTargeted {
                RoundedRectangle(cornerRadius: 13)
                    .stroke(AppPalette.ai, style: StrokeStyle(lineWidth: 2, dash: [7, 5]))
                    .background(
                        AppPalette.ai.opacity(0.05),
                        in: RoundedRectangle(cornerRadius: 13)
                    )
                    .allowsHitTesting(false)
            }
        }
        .dropDestination(for: URL.self) { urls, _ in
            guard !state.reservesEditor else { return false }
            state.importFiles(urls)
            return !urls.isEmpty
        } isTargeted: { isDropTargeted = $0 }
        .fileImporter(
            isPresented: $showsFileImporter,
            allowedContentTypes: [.item],
            allowsMultipleSelection: true
        ) { result in
            switch result {
            case let .success(urls): state.importFiles(urls)
            case let .failure(error): state.reportImportError(error.localizedDescription)
            }
        }
        .sheet(item: $previewedAttachment) { attachment in
            ComposerAttachmentPreview(attachment: attachment)
        }
        .onChange(of: state.draftMessage) { _, _ in
            suppressesMentionSuggestions = false
            selectFirstMentionSuggestion()
        }
        .onChange(of: mentionCandidates) { _, _ in
            selectFirstMentionSuggestion()
        }
    }

    private var controls: some View {
        HStack(spacing: 8) {
            leadingControl()
            if !isRevising {
                Button("附件", systemImage: "paperclip") {
                    showsFileImporter = true
                }
                .labelStyle(.iconOnly)
                .help("添加图片、文档或其他文件；也可以直接粘贴或拖入")
                Spacer()
            }
        }
        .controlSize(.small)
    }

    @ViewBuilder
    private var attachmentStrip: some View {
        if !state.attachments.isEmpty {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(state.attachments) { attachment in
                        ComposerAttachmentChip(
                            attachment: attachment,
                            onPreview: { previewedAttachment = attachment },
                            onRemove: {
                                state.attachments.removeAll { $0.id == attachment.id }
                            }
                        )
                    }
                }
                .padding(.horizontal, 1)
            }
        }
    }

    @ViewBuilder
    private var errorView: some View {
        if let attachmentError = state.attachmentError {
            HStack(alignment: .top, spacing: 7) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
                Text(attachmentError)
                    .appFont(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                if !state.failedImports.isEmpty {
                    Button("重试") { state.retryImports() }.disabled(state.isImporting)
                }
                Button("忽略并继续") { state.dismissImportError() }
                .buttonStyle(.plain)
            }
        }
    }

    func submit() {
        guard canSend else { return }
        onSend()
    }

    private var canPause: Bool {
        onPause != nil && !isRevising && !isSending && !sendDisabled && state.readyForSubmission
    }

    var showsPause: Bool { canPause && !state.hasDraft }

    // Return always submits content. Only an explicit button press can pause the room.
    func pauseFromButton() {
        guard showsPause else { return }
        onPause?()
    }

    private var sendOrPauseButton: some View {
        let action: AgentComposerAction = showsPause ? .pause : .send
        return Button {
            if action == .pause { pauseFromButton() } else { submit() }
        } label: {
            Group {
                if isSending { ProgressView().controlSize(.small) }
                else { Image(systemName: action.symbol).appFont(.headline) }
            }
            .frame(width: 30, height: 30)
        }
        .buttonStyle(.borderedProminent)
        .buttonBorderShape(.circle)
        .disabled(action == .send && !canSend)
        .accessibilityLabel(action.title(language))
        .accessibilityIdentifier(action == .pause ? "agent.direct.pause" : "agent.composer.send")
        .help(canPause && action == .send
            ? language.localized("发送，右键可暂停此私聊", english: "Send. Right-click to pause this chat.")
            : action.help(language))
        .contextMenu {
            if canPause, action == .send, let onPause {
                Button(AgentComposerAction.pause.help(language), systemImage: "pause.fill") { onPause() }
            }
        }
    }

    private var input: some View {
        HStack(alignment: .bottom, spacing: 10) {
            ComposerPasteTextEditor(
                text: $state.draftMessage,
                placeholder: placeholder,
                onSubmit: submit,
                onPasteContent: handlePasteContent,
                onCommand: handleTextCommand
            )
            if isRevising {
                Button(language.localized("按新要求继续", english: "Continue with changes"), action: submit)
                    .buttonStyle(.borderedProminent)
                    .buttonBorderShape(.capsule)
                    .frame(height: 38)
                    .fixedSize()
                    .disabled(!canSend)
                    .accessibilityIdentifier("agent.direct.revise")
            } else {
                sendOrPauseButton
            }
        }
        .padding(.leading, 13)
        .padding(.trailing, 7)
        .padding(.vertical, 4)
        .background(AppPalette.inputSurface, in: RoundedRectangle(cornerRadius: 11))
        .overlay {
            RoundedRectangle(cornerRadius: 11)
                .stroke(AppPalette.ai.opacity(0.24), lineWidth: 1)
        }
    }

    private var inputWithMentionSuggestions: some View {
        input
            .overlay(alignment: .topLeading) {
                mentionSuggestions
                    .frame(maxWidth: .infinity, alignment: .leading)
                    // Keep the suggestions above the input without contributing to the
                    // composer's intrinsic height. Otherwise a bare "@" expands the
                    // fixed-size composer and can push the room header outside the window.
                    .alignmentGuide(.top) { dimensions in
                        dimensions[.bottom] + 8
                    }
            }
    }

    @ViewBuilder
    private var mentionSuggestions: some View {
        if !visibleMentionCandidates.isEmpty {
            VStack(alignment: .leading, spacing: 2) {
                ForEach(visibleMentionCandidates.prefix(6)) { candidate in
                    Button {
                        selectMention(candidate)
                    } label: {
                        HStack(spacing: 10) {
                            Image(systemName: "person.crop.circle.fill")
                                .foregroundStyle(.tint)
                            VStack(alignment: .leading, spacing: 2) {
                                Text("@\(candidate.name)")
                                    .appFont(.body)
                                    .foregroundStyle(.primary)
                                if let subtitle = candidate.subtitle, !subtitle.isEmpty {
                                    Text(subtitle)
                                        .appFont(.caption)
                                        .foregroundStyle(.secondary)
                                }
                            }
                            Spacer()
                            if highlightedMentionID == candidate.id {
                                Text("↩")
                                    .appFont(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 7)
                        .contentShape(Rectangle())
                        .background(
                            highlightedMentionID == candidate.id
                                ? Color.accentColor.opacity(0.12)
                                : Color.clear,
                            in: RoundedRectangle(cornerRadius: 8)
                        )
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(6)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 11))
            .overlay {
                RoundedRectangle(cornerRadius: 11)
                    .stroke(AppPalette.border, lineWidth: 1)
            }
            .shadow(color: .black.opacity(0.10), radius: 10, y: 4)
        }
    }

    private var activeMentionQuery: AgentChatMentionQuery? {
        guard !suppressesMentionSuggestions else { return nil }
        return AgentChatMentionSyntax.trailingQuery(in: state.draftMessage)
    }

    private var visibleMentionCandidates: [AgentChatMentionCandidate] {
        guard let query = activeMentionQuery else { return [] }
        let normalized = query.value.trimmingCharacters(in: .whitespacesAndNewlines)
        let matches = mentionCandidates.filter {
            normalized.isEmpty || $0.name.localizedCaseInsensitiveContains(normalized)
        }
        return matches.sorted(by: { lhs, rhs in
            let prefixOptions: String.CompareOptions = [
                .caseInsensitive,
                .diacriticInsensitive,
                .anchored,
            ]
            let leftPrefix = lhs.name.range(of: normalized, options: prefixOptions) != nil
            let rightPrefix = rhs.name.range(of: normalized, options: prefixOptions) != nil
            if leftPrefix != rightPrefix { return leftPrefix }
            return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
        })
    }

    private func selectFirstMentionSuggestion() {
        let visibleIDs = Set(visibleMentionCandidates.prefix(6).map(\.id))
        if let highlightedMentionID, visibleIDs.contains(highlightedMentionID) { return }
        highlightedMentionID = visibleMentionCandidates.first?.id
    }

    private func selectMention(_ candidate: AgentChatMentionCandidate) {
        guard let query = AgentChatMentionSyntax.trailingQuery(in: state.draftMessage) else { return }
        state.draftMessage = AgentChatMentionSyntax.removingTrailingQuery(
            query,
            from: state.draftMessage
        )
        onMentionSelected(candidate.id)
        highlightedMentionID = nil
        suppressesMentionSuggestions = false
    }

    private func handleTextCommand(_ command: ComposerTextCommand) -> Bool {
        let candidates = Array(visibleMentionCandidates.prefix(6))
        guard !candidates.isEmpty else { return false }
        switch command {
        case .moveUp, .moveDown:
            let currentIndex = candidates.firstIndex { $0.id == highlightedMentionID } ?? 0
            let offset = command == .moveDown ? 1 : -1
            highlightedMentionID = candidates[(currentIndex + offset + candidates.count) % candidates.count].id
            return true
        case .escape:
            suppressesMentionSuggestions = true
            return true
        case .submit:
            selectMention(candidates.first { $0.id == highlightedMentionID } ?? candidates[0])
            return true
        }
    }

    var canSend: Bool {
        !sendDisabled && !isSending && state.readyForSubmission && (isRevising ? state.canRevise : state.hasDraft)
    }

    private func handlePasteContent(_ content: ComposerPasteContent) {
        switch content {
        case let .files(urls):
            state.importFiles(urls)
        case let .image(data, mimeType, suggestedName):
            state.append([
                .init(
                    name: suggestedName,
                    mimeType: mimeType,
                    kind: .image,
                    origin: .pastedImage,
                    data: data
                ),
            ])
        case let .document(data, mimeType, suggestedName):
            state.append([
                .init(
                    name: suggestedName,
                    mimeType: mimeType,
                    kind: attachmentKind(mimeType),
                    origin: .pastedDocument,
                    data: data
                ),
            ])
        case let .longText(value):
            guard let data = value.data(using: .utf8), !data.isEmpty else { return }
            state.append([
                .init(
                    name: pastedName(prefix: "粘贴的长文本", extension: "txt"),
                    mimeType: "text/plain",
                    kind: .file,
                    origin: .pastedText,
                    data: data
                ),
            ])
        }
    }

    private func attachmentKind(_ mimeType: String) -> ConversationAttachmentKind {
        agentChatAttachmentKind(mimeType)
    }

    private func pastedName(prefix: String, extension fileExtension: String) -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd HH.mm.ss"
        return "\(prefix) \(formatter.string(from: Date())).\(fileExtension)"
    }
}

private func agentChatAttachmentKind(_ mimeType: String) -> ConversationAttachmentKind {
    if mimeType.hasPrefix("image/") { return .image }
    if mimeType.hasPrefix("audio/") { return .audio }
    return .file
}
