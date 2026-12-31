import AVKit
import ChatOSCore
import CryptoKit
import SwiftUI

struct AgentChatInlineMedia: View {
    let attachment: ProjectAgentMessageAttachment
    let format: AgentChatMediaFormat
    let load: () async throws -> ProjectAgentMessageAttachmentPayload
    let save: () -> Void
    @Environment(\.chatLanguage) private var language
    @State private var preview: Preview = .loading
    @State private var expanded = false
    @State private var reload = 0

    private enum Preview {
        case loading, failed, page(String), diagram(String), video(AVPlayer)
    }

    private var isVideo: Bool { format == .mp4 || format == .mov }
    private var title: String {
        switch format {
        case .html: language.localized("离线网页", english: "Offline page")
        case .svg: "SVG"
        case .mermaid: "Mermaid"
        default: language.localized("视频", english: "Video")
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: isVideo ? "film" : format == .html ? "macwindow" : "square.on.circle")
                    .foregroundStyle(AppPalette.ai)
                Text(title).font(.caption.weight(.medium))
                Text(attachment.name).font(.caption).foregroundStyle(.secondary)
                    .lineLimit(1).truncationMode(.middle)
                Spacer(minLength: 4)
                if case .page = preview {
                    Button {
                        expanded.toggle()
                    } label: {
                        Image(systemName: expanded ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right")
                    }
                    .help(expanded ? language.localized("收起", english: "Collapse") : language.localized("展开", english: "Expand"))
                }
                Button("另存为", systemImage: "square.and.arrow.down", action: save)
                    .labelStyle(.iconOnly).help("另存为…")
            }
            .buttonStyle(.borderless)
            .padding(.horizontal, 12)
            .padding(.vertical, 9)
            Divider()
            switch preview {
            case .loading:
                ProgressView().controlSize(.small).frame(maxWidth: .infinity).frame(height: previewHeight)
            case .failed:
                VStack(spacing: 8) {
                    Text(language.localized("无法预览此附件", english: "Preview unavailable"))
                        .foregroundStyle(.secondary)
                    Button(language.localized("重新加载", english: "Reload")) { reload += 1 }
                }
                .frame(maxWidth: .infinity).frame(height: 110)
            case .page(let page):
                AgentChatWebPreview(page: page) { preview = .failed }
                    .frame(maxWidth: .infinity).frame(height: previewHeight)
            case .diagram(let markdown):
                MarkdownDocumentView(markdown: markdown, allowsTextSelection: true, widthBehavior: .fitContent)
                    .padding(12)
            case .video(let player):
                VideoPlayer(player: player)
                    .frame(maxWidth: .infinity).frame(height: initialHeight)
                    .onDisappear { player.pause() }
            }
        }
        .frame(maxWidth: expanded ? 880 : 720)
        .background(AppPalette.inputSurface)
        .clipShape(RoundedRectangle(cornerRadius: 10))
        .overlay { RoundedRectangle(cornerRadius: 10).stroke(AppPalette.border, lineWidth: 1) }
        .task(id: reload) { await loadPreview() }
        .onDisappear {
            if case .loading = preview { return }
            if case let .video(player) = preview { player.pause() }
            preview = .loading
        }
    }

    private var previewHeight: CGFloat { expanded ? 680 : initialHeight }

    private var initialHeight: CGFloat {
        switch format {
        case .html: 420
        case .svg: 320
        case .mermaid: 140
        default: 360
        }
    }

    private func loadPreview() async {
        do {
            // Lazy stacks can briefly mount a row while scrolling or positioning
            // a newly opened conversation. Don't start a web view or player then.
            if case .failed = preview {
                preview = .loading
            } else {
                try await Task.sleep(for: .milliseconds(150))
            }
            try Task.checkCancellation()
            let payload = try await load()
            try Task.checkCancellation()
            guard payload.attachment == attachment else { throw AgentAttachmentPresentationError.notFound }
            let next: Preview
            if isVideo {
                let asset = try await AgentChatMediaLoader.video(payload, format: format)
                try Task.checkCancellation()
                next = .video(AVPlayer(playerItem: AVPlayerItem(asset: asset)))
            } else {
                let body = try await AgentChatMediaLoader.document(payload, format: format)
                next = format == .mermaid ? .diagram(body) : .page(body)
            }
            try Task.checkCancellation()
            preview = next
        } catch {
            if !Task.isCancelled { preview = .failed }
        }
    }
}

enum AgentChatMediaLoader {
    private static func verifiedData(
        _ payload: ProjectAgentMessageAttachmentPayload, format: AgentChatMediaFormat
    ) throws -> Data {
        let file = payload.attachment
        guard file.mimeType == format.rawValue, file.kind == .file, file.size > 0,
              file.size <= format.maximumBytes, let expected = file.sha256 else {
            throw AgentAttachmentPresentationError.invalidSize
        }
        let data = try AppBoundedFileReader.read(payload.localFileURL, maximumBytes: file.size)
        guard data.count == file.size, SHA256.hash(data: data).map({ String(format: "%02x", $0) }).joined() == expected
        else { throw AgentAttachmentPresentationError.invalidSize }
        return data
    }

    static func document(
        _ payload: ProjectAgentMessageAttachmentPayload, format: AgentChatMediaFormat
    ) async throws -> String {
        try await AppCancellableDetachedWork.run {
            let data = try verifiedData(payload, format: format)
            if format == .svg { return AgentChatWebPage.svg(data) }
            guard let source = String(data: data, encoding: .utf8) else { throw AgentAttachmentPresentationError.invalidUTF8 }
            if format == .html { return AgentChatWebPage.html(source) }
            guard format == .mermaid, !source.contains("```") else {
                throw AgentAttachmentPresentationError.invalidSize
            }
            return "```mermaid\n" + source + "\n```"
        }
    }

    static func video(
        _ payload: ProjectAgentMessageAttachmentPayload, format: AgentChatMediaFormat
    ) async throws -> AVURLAsset {
        guard format == .mp4 || format == .mov else { throw AgentAttachmentPresentationError.invalidSize }
        try await AppCancellableDetachedWork.run {
            _ = try verifiedData(payload, format: format)
        }
        // Message storage uses extensionless IDs. Only play the local container,
        // never an external track or a playlist referenced by the file.
        let asset = AVURLAsset(url: payload.localFileURL, options: [
            AVURLAssetOverrideMIMETypeKey: format.rawValue,
            AVURLAssetReferenceRestrictionsKey: AVAssetReferenceRestrictions.forbidAll.rawValue
        ])
        guard try await asset.load(.isPlayable), try await !asset.loadTracks(withMediaType: .video).isEmpty else {
            throw AgentAttachmentPresentationError.invalidSize
        }
        return asset
    }
}
