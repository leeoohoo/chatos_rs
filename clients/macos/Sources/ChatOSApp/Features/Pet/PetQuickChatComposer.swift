import ChatOSCore
import SwiftUI
import UniformTypeIdentifiers

struct PetQuickChatComposer: View {
    @ObservedObject var conversation: ConversationSessionViewModel
    @ObservedObject private var composerState: ConversationComposerState
    @Environment(\.chatLanguage) private var language
    @State private var showsFileImporter = false
    @State private var previewedAttachment: ConversationAttachmentDraft?
    @State private var isDropTargeted = false

    init(conversation: ConversationSessionViewModel) {
        self.conversation = conversation
        _composerState = ObservedObject(wrappedValue: conversation.composerState)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            if !composerState.attachments.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 7) {
                        ForEach(composerState.attachments) { attachment in
                            ComposerAttachmentChip(
                                attachment: attachment,
                                onPreview: { previewedAttachment = attachment },
                                onRemove: { conversation.removeAttachment(id: attachment.id) }
                            )
                        }
                    }
                }
            }
            if let error = composerState.attachmentError ?? conversation.sendError {
                Text(error)
                    .font(.system(size: 10))
                    .foregroundStyle(.red)
                    .lineLimit(2)
            }
            HStack(alignment: .bottom, spacing: 8) {
                Button {
                    showsFileImporter = true
                } label: {
                    Image(systemName: "paperclip")
                        .frame(width: 28, height: 28)
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .help(language.localized("添加附件", english: "Add Attachment"))

                ComposerPasteTextEditor(
                    text: $composerState.draft,
                    placeholder: language.localized(
                        "发送消息，或粘贴图片和文件…",
                        english: "Send a message, or paste images and files…"
                    ),
                    onSubmit: conversation.sendDraft,
                    onPasteContent: handlePasteContent
                )

                Button(action: conversation.sendDraft) {
                    Group {
                        if conversation.isSending {
                            ProgressView().controlSize(.small)
                        } else {
                            Image(systemName: "arrow.up")
                                .font(.system(size: 12, weight: .bold))
                        }
                    }
                    .frame(width: 30, height: 30)
                    .foregroundStyle(conversation.canSendDraft ? Color.white : Color.secondary)
                    .background(
                        conversation.canSendDraft
                            ? Color.accentColor
                            : Color.secondary.opacity(0.14),
                        in: Circle()
                    )
                }
                .buttonStyle(.plain)
                .disabled(!conversation.canSendDraft)
                .help(language.localized("发送", english: "Send"))
            }
            .padding(.leading, 7)
            .padding(.trailing, 5)
            .padding(.vertical, 4)
            .background(AppPalette.inputSurface, in: RoundedRectangle(cornerRadius: 12))
            .overlay {
                RoundedRectangle(cornerRadius: 12)
                    .stroke(Color(nsColor: .separatorColor).opacity(0.72), lineWidth: 1)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .overlay {
            if isDropTargeted {
                RoundedRectangle(cornerRadius: 12)
                    .stroke(Color.accentColor, style: StrokeStyle(lineWidth: 2, dash: [7, 5]))
                    .allowsHitTesting(false)
            }
        }
        .dropDestination(for: URL.self) { urls, _ in
            conversation.addAttachmentFiles(urls)
            return !urls.isEmpty
        } isTargeted: { isDropTargeted = $0 }
        .fileImporter(
            isPresented: $showsFileImporter,
            allowedContentTypes: [.item],
            allowsMultipleSelection: true
        ) { result in
            switch result {
            case let .success(urls):
                conversation.addAttachmentFiles(urls)
            case let .failure(error):
                composerState.attachmentError = error.localizedDescription
            }
        }
        .sheet(item: $previewedAttachment) { attachment in
            ComposerAttachmentPreview(attachment: attachment)
        }
    }

    private func handlePasteContent(_ content: ComposerPasteContent) {
        switch content {
        case let .files(urls):
            conversation.addAttachmentFiles(urls)
        case let .image(data, mimeType, suggestedName):
            conversation.addPastedImage(
                data: data,
                mimeType: mimeType,
                suggestedName: suggestedName
            )
        case let .document(data, mimeType, suggestedName):
            conversation.addPastedDocument(
                data: data,
                mimeType: mimeType,
                suggestedName: suggestedName
            )
        case let .longText(text):
            conversation.addLongPastedText(text)
        }
    }
}
