import ChatOSConnector
import ChatOSCore
import SwiftUI

struct AppendDeliveryWorkSheet: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.chatLanguage) private var language
    @Environment(\.dismiss) private var dismiss
    let owner, project: String
    let source: ProjectDelivery
    let recipients: [DeliveryRecipient]
    let added: (String) -> Void
    @State private var recipientID = ""
    @State private var text = ""
    @State private var preview = false
    @State private var sending = false
    @State private var error = false
    @State private var operation = UUID().uuidString.lowercased()
    @FocusState private var editing: Bool

    private var bodyText: String { text.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(language.localized("为此委托追加工作", english: "Add work to this request")).font(.headline)
            Text(source.title + " · v\(source.requirementVersion)").lineLimit(2)
            Picker(language.localized("同项目负责人", english: "Project team member"), selection: $recipientID) {
                Text(language.localized("选择成员", english: "Select a member")).tag("")
                ForEach(recipients) { member in
                    Text(member.name + " · " + member.role).tag(member.id)
                }
            }.disabled(preview)
            Text(language.localized("只发送下方内容。请写明需要共享的成果引用，原消息和附件保留在原处。",
                                    english: "Only the text below will be sent. Include any references you wish to share. Messages and files stay private."))
                .foregroundStyle(.secondary)
            if preview {
                ScrollView { Text(bodyText).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading) }
                    .frame(height: 144)
            } else {
                TextEditor(text: $text).focused($editing).frame(height: 144).border(.quaternary)
                    .accessibilityLabel(language.localized("追加要求", english: "Additional requirements"))
            }
            if error {
                Text(language.localized("未确认派单，请检查成员、项目权限和版本。重试将核对同一次请求。",
                                        english: "Delivery unconfirmed. Check membership, access and version before retrying."))
                    .foregroundStyle(.orange)
            }
            HStack {
                Button(language.localized("取消", english: "Cancel")) { dismiss() }.keyboardShortcut(.cancelAction)
                Spacer()
                if preview {
                    Button(language.localized("编辑", english: "Edit")) { preview = false }
                    Button(language.localized("确认派单", english: "Assign task")) { Task { await submit() } }
                        .keyboardShortcut(.defaultAction)
                } else {
                    Button(language.localized("预览", english: "Preview")) { preview = true }
                        .disabled(recipientID.isEmpty || bodyText.isEmpty || bodyText.count > 4000)
                }
            }.disabled(sending)
        }
        .onAppear { editing = true }
        .padding(22).frame(width: 480).interactiveDismissDisabled(sending)
    }

    private func submit() async {
        guard !sending, let recipient = recipients.first(where: { $0.id == recipientID }),
              model.localProjectOwnerUserID == owner, model.projects.contains(where: { $0.id == project }),
              let service = model.messageTaskGraphService else { error = true; return }
        sending = true
        defer { sending = false }
        do {
            let store = try await model.agentGroupChatService.store()
            let id = try await service.appendDeliveryWork(owner: owner, project: project, source: source,
                recipient: recipient, text: bodyText, operation: operation, store: store)
            guard model.localProjectOwnerUserID == owner else { return }
            await model.agentGroupChatService.publishChange(.init(ownerUserID: owner, roomID: recipient.roomID, kind: .roomUpdated))
            added(id)
        } catch { self.error = true }
    }
}
