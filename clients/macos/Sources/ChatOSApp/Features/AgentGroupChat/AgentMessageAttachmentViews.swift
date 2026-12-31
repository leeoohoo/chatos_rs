import AppKit
import ChatOSConnector
import ChatOSCore
import SwiftUI
import UniformTypeIdentifiers

struct AgentMessageAttachmentChips: View {
    let ownerUserID: String
    let roomID: String
    let messageID: String
    let creatorName: String
    let isAgent: Bool
    let attachments: [ProjectAgentMessageAttachment]
    let thumbnailsByID: [String: AgentMessageAttachmentThumbnail]
    var historyThumbnails: AgentHistoryThumbnailCache? = nil
    let service: NativeAgentGroupChatService
    @State private var visibleThumbnails: [String: AgentMessageAttachmentThumbnail] = [:]
    @State private var previewedImage: AgentImagePreviewItem?
    @State private var previewedDocument: AgentMarkdownPreviewItem?
    @State private var loadingAttachmentIDs: Set<String> = []
    @State private var retryingAttachmentIDs: Set<String> = []
    @State private var operationError: String?

    private func historyKey(_ attachment: ProjectAgentMessageAttachment) -> AgentHistoryThumbnailCache.Key {
        .init(owner: ownerUserID, room: roomID, message: messageID,
              identity: AgentMessageAttachmentThumbnail.identity(for: attachment))
    }

    private func thumbnail(_ attachment: ProjectAgentMessageAttachment) -> AgentMessageAttachmentThumbnail? {
        let key = historyKey(attachment)
        if let recent = thumbnailsByID[attachment.id], recent.identity == key.identity { return recent }
        if let visible = visibleThumbnails[attachment.id], visible.identity == key.identity { return visible }
        return historyThumbnails?.thumbnail(for: key)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            ForEach(attachments, id: \.id) { attachment in
                if isAgent, attachment.kind == .file,
                   let format = AgentChatMediaFormat(rawValue: attachment.mimeType), format.attachmentKind == .file {
                    AgentChatInlineMedia(
                        attachment: attachment, format: format,
                        load: { try await attachmentPayload(attachment) },
                        save: { saveAttachment(attachment) }
                    )
                } else if attachment.kind == .image, let thumbnail = thumbnail(attachment) {
                    Button {
                        loadImagePreview(attachment)
                    } label: {
                        Image(decorative: thumbnail.decoded.image, scale: 1)
                            .resizable()
                            .scaledToFit()
                            .frame(maxWidth: isAgent ? 620 : 360, maxHeight: isAgent ? 380 : 220)
                            .clipShape(RoundedRectangle(cornerRadius: 10))
                            .overlay {
                                RoundedRectangle(cornerRadius: 10)
                                    .stroke(AppPalette.border, lineWidth: 1)
                            }
                    }
                    .buttonStyle(.plain)
                    .disabled(loadingAttachmentIDs.contains(attachment.id))
                    .accessibilityLabel(attachment.name)
                    .contextMenu {
                        Button("另存为", systemImage: "square.and.arrow.down") { saveAttachment(attachment) }
                    }
                } else if attachment.kind == .image {
                    Button {
                        loadImagePreview(attachment)
                    } label: {
                        HStack(spacing: 9) {
                            Image(systemName: "photo")
                                .foregroundStyle(AppPalette.ai)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(attachment.name)
                                    .lineLimit(1)
                                    .appFont(.caption.weight(.medium))
                                Text("\(formattedSize(attachment.size)) · 点按加载预览")
                                    .lineLimit(1)
                                    .appFont(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer(minLength: 6)
                            if loadingAttachmentIDs.contains(attachment.id) {
                                ProgressView().controlSize(.small)
                            }
                        }
                        .padding(.horizontal, 9)
                        .padding(.vertical, 7)
                        .background(AppPalette.inputSurface, in: RoundedRectangle(cornerRadius: 8))
                        .overlay {
                            RoundedRectangle(cornerRadius: 8)
                                .stroke(AppPalette.border, lineWidth: 1)
                        }
                    }
                    .buttonStyle(.plain)
                    .disabled(loadingAttachmentIDs.contains(attachment.id))
                    .task(id: historyKey(attachment)) {
                        // Only a cache miss needs delayed disk I/O and decoding.
                        guard isAgent else { return }
                        do {
                            try await Task.sleep(for: .milliseconds(400))
                            let key = historyKey(attachment)
                            if let cached = historyThumbnails?.thumbnail(for: key) {
                                visibleThumbnails[attachment.id] = cached
                                return
                            }
                            let payload = try await attachmentPayload(attachment)
                            try Task.checkCancellation()
                            guard historyKey(payload.attachment) == key else { return }
                            let decoded = try await AgentMessageAttachmentImageLoader.load(
                                payload, ownerUserID: ownerUserID,
                                maximumDisplayPixelSize: AgentMessageAttachmentThumbnailLoader.maximumDisplayPixelSize
                            )
                            try Task.checkCancellation()
                            let image = AgentMessageAttachmentThumbnail(attachment: attachment, decoded: decoded)
                            historyThumbnails?.insert(image, for: key)
                            visibleThumbnails[attachment.id] = image
                        } catch {
                            // Preserve the manual retry button for a missing or damaged file.
                        }
                    }
                } else {
                    HStack(spacing: 9) {
                        Button {
                            if isMarkdown(attachment) {
                                loadMarkdownPreview(attachment)
                            } else {
                                saveAttachment(attachment)
                            }
                        } label: {
                            HStack(spacing: 7) {
                                Image(systemName: icon(attachment))
                                    .foregroundStyle(AppPalette.ai)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(attachment.name)
                                        .lineLimit(1)
                                        .appFont(.caption.weight(.medium))
                                    Text("\(formattedSize(attachment.size)) · \(creatorName)")
                                        .lineLimit(1)
                                        .appFont(.caption2)
                                        .foregroundStyle(.secondary)
                                    Label(
                                        syncStatusText(attachment),
                                        systemImage: syncStatusIcon(attachment)
                                    )
                                    .appFont(.caption2)
                                    .foregroundStyle(syncStatusColor(attachment))
                                }
                            }
                        }
                        .buttonStyle(.plain)
                        .disabled(loadingAttachmentIDs.contains(attachment.id))
                        Spacer(minLength: 6)
                        if loadingAttachmentIDs.contains(attachment.id) {
                            ProgressView().controlSize(.small)
                        }
                        if attachment.syncStatus == .failed {
                            Button("重试", systemImage: "arrow.clockwise") {
                                retryUpload(attachment)
                            }
                            .labelStyle(.iconOnly)
                            .help(attachment.uploadError ?? "重新保存到本地文档库")
                            .disabled(retryingAttachmentIDs.contains(attachment.id))
                        }
                        Button("另存为", systemImage: "square.and.arrow.down") {
                            saveAttachment(attachment)
                        }
                        .labelStyle(.iconOnly)
                        .help("另存为…")
                    }
                    .padding(.horizontal, 9)
                    .padding(.vertical, 7)
                    .background(AppPalette.inputSurface, in: RoundedRectangle(cornerRadius: 8))
                    .overlay {
                        RoundedRectangle(cornerRadius: 8)
                            .stroke(AppPalette.border, lineWidth: 1)
                    }
                }
            }
        }
        .onDisappear {
            if !visibleThumbnails.isEmpty { visibleThumbnails.removeAll() }
        }
        .sheet(item: $previewedImage) { item in
            AgentLocalImagePreview(
                name: item.attachment.name,
                decoded: item.decoded
            )
        }
        .sheet(item: $previewedDocument) { item in
            AgentMarkdownAttachmentPreview(item: item)
        }
        .alert("附件操作失败", isPresented: Binding(
            get: { operationError != nil },
            set: { if !$0 { operationError = nil } }
        )) {
            Button("好", role: .cancel) { operationError = nil }
        } message: {
            Text(operationError ?? "")
        }
    }

    private func loadImagePreview(_ attachment: ProjectAgentMessageAttachment) {
        guard loadingAttachmentIDs.insert(attachment.id).inserted else { return }
        Task {
            defer { loadingAttachmentIDs.remove(attachment.id) }
            do {
                let payload = try await attachmentPayload(attachment)
                let decoded = try await AgentMessageAttachmentImageLoader.load(
                    payload,
                    ownerUserID: ownerUserID
                )
                guard !Task.isCancelled else { return }
                previewedImage = .init(
                    attachment: attachment,
                    decoded: decoded
                )
            } catch is CancellationError {
                // The row disappeared while its on-demand preview was loading.
            } catch {
                operationError = error.localizedDescription
            }
        }
    }

    private func loadMarkdownPreview(_ attachment: ProjectAgentMessageAttachment) {
        guard loadingAttachmentIDs.insert(attachment.id).inserted else { return }
        Task {
            defer { loadingAttachmentIDs.remove(attachment.id) }
            let startedAt = ContinuousClock.now
            do {
                let data = try await attachmentData(attachment)
                guard let markdown = String(data: data, encoding: .utf8) else {
                    throw AgentAttachmentPresentationError.invalidUTF8
                }
                previewedDocument = .init(
                    id: attachment.id,
                    name: attachment.name,
                    size: attachment.size,
                    markdown: markdown
                )
                await recordPreview(outcome: .succeeded, startedAt: startedAt)
            } catch {
                await recordPreview(outcome: .failed, startedAt: startedAt)
                operationError = error.localizedDescription
            }
        }
    }

    private func recordPreview(
        outcome: AgentDocumentPreviewMetricOutcome,
        startedAt: ContinuousClock.Instant
    ) async {
        let duration = startedAt.duration(to: .now)
        let milliseconds = max(
            0,
            Int64(duration.components.seconds) * 1_000
                + Int64(duration.components.attoseconds / 1_000_000_000_000_000)
        )
        guard let store = try? await service.store() else { return }
        try? await store.recordAgentDocumentPreview(
            ownerUserID: ownerUserID,
            outcome: outcome,
            durationMilliseconds: milliseconds,
            nowUnixMs: Int64(Date().timeIntervalSince1970 * 1_000)
        )
    }

    private func saveAttachment(_ attachment: ProjectAgentMessageAttachment) {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = attachment.name
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK, let destinationURL = panel.url else { return }
        guard loadingAttachmentIDs.insert(attachment.id).inserted else { return }
        Task {
            defer { loadingAttachmentIDs.remove(attachment.id) }
            do {
                let payload = try await attachmentPayload(attachment)
                try await AgentMessageAttachmentFileExporter.export(
                    payload,
                    to: destinationURL
                )
            } catch {
                operationError = error.localizedDescription
            }
        }
    }

    private func retryUpload(_ attachment: ProjectAgentMessageAttachment) {
        guard retryingAttachmentIDs.insert(attachment.id).inserted else { return }
        Task {
            defer { retryingAttachmentIDs.remove(attachment.id) }
            do {
                try await service.retryAgentArtifactStorage(
                    ownerUserID: ownerUserID,
                    roomID: roomID,
                    attachmentID: attachment.id
                )
            } catch {
                operationError = error.localizedDescription
            }
        }
    }

    private func attachmentPayload(
        _ attachment: ProjectAgentMessageAttachment
    ) async throws -> ProjectAgentMessageAttachmentPayload {
        let store = try await service.store()
        guard let payload = try await store.messageAttachment(
            ownerUserID: ownerUserID,
            roomID: roomID,
            messageID: messageID,
            attachmentID: attachment.id
        ) else { throw AgentAttachmentPresentationError.notFound }
        return payload
    }

    private func attachmentData(_ attachment: ProjectAgentMessageAttachment) async throws -> Data {
        try await AgentMessageAttachmentDataLoader.load(attachmentPayload(attachment))
    }

    private func isMarkdown(_ attachment: ProjectAgentMessageAttachment) -> Bool {
        attachment.mimeType.lowercased().hasPrefix("text/markdown")
            || attachment.name.lowercased().hasSuffix(".md")
    }

    private func icon(_ attachment: ProjectAgentMessageAttachment) -> String {
        if attachment.kind == .audio { return "waveform" }
        if attachment.mimeType == "application/pdf" { return "doc.richtext" }
        if attachment.mimeType.hasPrefix("text/") { return "doc.text" }
        return "doc"
    }

    private func formattedSize(_ bytes: Int) -> String {
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        return formatter.string(fromByteCount: Int64(bytes))
    }

    private func syncStatusText(_ attachment: ProjectAgentMessageAttachment) -> String {
        switch attachment.syncStatus {
        case .localOnly: "本机可用"
        case .queued: "等待本地归档"
        case .uploading: "正在本地归档"
        case .synced: "本地已归档"
        case .failed: attachment.uploadError ?? "本地归档失败"
        }
    }

    private func syncStatusIcon(_ attachment: ProjectAgentMessageAttachment) -> String {
        switch attachment.syncStatus {
        case .localOnly: "desktopcomputer"
        case .queued: "clock"
        case .uploading: "arrow.triangle.2.circlepath"
        case .synced: "checkmark.circle"
        case .failed: "exclamationmark.triangle"
        }
    }

    private func syncStatusColor(_ attachment: ProjectAgentMessageAttachment) -> Color {
        switch attachment.syncStatus {
        case .failed: .orange
        case .synced: .green
        default: .secondary
        }
    }
}

private struct AgentImagePreviewItem: Identifiable {
    let attachment: ProjectAgentMessageAttachment
    let decoded: AppDecodedThumbnail

    var id: String { attachment.id }
}

enum AgentMessageAttachmentDataLoader {
    static let maximumBytes = AgentChatMediaFormat.maximumMessageBytes

    static func load(_ payload: ProjectAgentMessageAttachmentPayload) async throws -> Data {
        let expectedBytes = payload.attachment.size
        guard expectedBytes > 0, expectedBytes <= maximumBytes else {
            throw AgentAttachmentPresentationError.invalidSize
        }
        let fileURL = payload.localFileURL
        return try await AppCancellableDetachedWork.run {
            let data = try AppBoundedFileReader.read(
                fileURL,
                maximumBytes: expectedBytes
            )
            guard data.count == expectedBytes else {
                throw AgentAttachmentPresentationError.invalidSize
            }
            return data
        }
    }
}

enum AgentAttachmentPresentationError: LocalizedError {
    case invalidUTF8
    case invalidSize
    case notFound

    var errorDescription: String? {
        switch self {
        case .invalidUTF8: "Markdown 附件不是有效的 UTF-8 文本。"
        case .invalidSize: "附件文件大小与记录不一致。"
        case .notFound: "附件不存在或当前消息无权访问。"
        }
    }
}

struct AgentMarkdownPreviewItem: Identifiable {
    let id: String
    let name: String
    let size: Int
    let markdown: String
}

struct AgentMarkdownAttachmentPreview: View {
    let item: AgentMarkdownPreviewItem
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""
    @State private var matchCount = 0

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(item.name).appFont(.headline)
                    Text(formattedSize(item.size))
                        .appFont(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                TextField("搜索文档", text: $query)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 220)
                if !query.isEmpty {
                    Text("\(matchCount) 处")
                        .appFont(.caption)
                        .foregroundStyle(.secondary)
                }
                Button("复制", systemImage: "doc.on.doc") { copyMarkdown() }
                Button("另存为", systemImage: "square.and.arrow.down") { saveMarkdown() }
                Button("关闭", action: dismiss.callAsFunction)
                    .keyboardShortcut(.cancelAction)
            }
            .padding(16)
            Divider()
            MarkdownReaderView(markdown: item.markdown)
                .padding(24)
        }
        .frame(minWidth: 760, idealWidth: 960, minHeight: 560, idealHeight: 740)
        .task(id: query) {
            let source = item.markdown
            let needle = query
            matchCount = (try? await AppCancellableDetachedWork.run(priority: .utility) {
                MarkdownOccurrenceCounter.count(in: source, query: needle)
            }) ?? 0
        }
    }

    private func copyMarkdown() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(item.markdown, forType: .string)
    }

    private func saveMarkdown() {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = item.name
        panel.allowedContentTypes = [UTType(filenameExtension: "md") ?? .plainText]
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK, let url = panel.url else { return }
        try? Data(item.markdown.utf8).write(to: url, options: .atomic)
    }

    private func formattedSize(_ bytes: Int) -> String {
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        return formatter.string(fromByteCount: Int64(bytes))
    }
}

enum MarkdownOccurrenceCounter {
    static func count(in source: String, query: String) -> Int {
        guard !query.isEmpty, !source.isEmpty, !Task.isCancelled else { return 0 }
        var count = 0
        var searchStart = source.startIndex
        while searchStart < source.endIndex {
            guard !Task.isCancelled,
                  let match = source.range(
                    of: query,
                    options: [.caseInsensitive],
                    range: searchStart..<source.endIndex
                  ) else {
                break
            }
            count += 1
            guard match.upperBound > searchStart else { break }
            searchStart = match.upperBound
        }
        return count
    }
}

private struct AgentLocalImagePreview: View {
    let name: String
    let decoded: AppDecodedThumbnail
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text(name).appFont(.headline)
                Spacer()
                Button("关闭", action: dismiss.callAsFunction)
                    .keyboardShortcut(.cancelAction)
            }
            .padding(16)
            Divider()
            ScrollView([.horizontal, .vertical]) {
                Image(decorative: decoded.image, scale: 1)
                    .resizable()
                    .scaledToFit()
                    .padding(20)
            }
        }
        .frame(minWidth: 760, idealWidth: 920, minHeight: 560, idealHeight: 720)
    }
}
