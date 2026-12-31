import AppKit
import ChatOSAPI
import ChatOSCore
import ChatOSMediaWorkerClient
import ChatOSNetworking
import SwiftUI
import UniformTypeIdentifiers

struct ProjectFileEditorView: View {
    @EnvironmentObject private var model: AppModel
    @ObservedObject var viewModel: ProjectDirectoryViewModel

    var body: some View {
        VStack(spacing: 0) {
            if let file = viewModel.selectedFile {
                header(file)
                    .background(AppPalette.surface)
                    .zIndex(1)
                Divider()
                if shouldShowCodeNavigation(for: file) {
                    codeNavigationPanel
                    Divider()
                }
                content(file)
                    .clipped()
            } else {
                ContentUnavailableView(
                    model.localized("选择一个文件", english: "Select a file"),
                    systemImage: "doc.text.magnifyingglass",
                    description: Text(model.localized(
                        "从左侧项目目录中选择文件以预览或编辑。",
                        english: "Select a file from the project directory to preview or edit it."
                    ))
                )
                    .workspaceFill()
            }
        }
        .workspaceFill()
    }

    private func shouldShowCodeNavigation(for file: ProjectFileContent) -> Bool {
        guard !file.isBinary else { return false }
        return viewModel.selectedSymbol != nil
            || viewModel.navigationResult != nil
            || viewModel.navigationError != nil
    }

    private var codeNavigationPanel: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                if let symbol = viewModel.selectedSymbol {
                    Label(symbol.token, systemImage: "scope")
                        .appFont(.caption.monospaced().weight(.semibold))
                        .padding(.horizontal, 9)
                        .padding(.vertical, 5)
                        .background(Color.accentColor.opacity(0.1), in: Capsule())
                }

                Button(model.localized("转到定义", english: "Go to Definition"), systemImage: "arrow.turn.down.right") {
                    Task { await viewModel.requestNavigation(.definition) }
                }
                .disabled(viewModel.selectedSymbol == nil || viewModel.isNavigating)

                Button(model.localized("查找引用", english: "Find References"), systemImage: "point.3.connected.trianglepath.dotted") {
                    Task { await viewModel.requestNavigation(.references) }
                }
                .disabled(viewModel.selectedSymbol == nil || viewModel.isNavigating)

                backButton

                if viewModel.isNavigating { ProgressView().controlSize(.small) }
                Spacer()

                if let result = viewModel.navigationResult,
                   let kind = viewModel.navigationRequestKind {
                    Text("\(kind.rawValue) · \(result.locations.count) 处 · \(localizedMode(result.mode))")
                        .appFont(.caption)
                        .foregroundStyle(.secondary)
                }

                Button {
                    viewModel.clearNavigationResults()
                } label: {
                    Image(systemName: "xmark.circle.fill")
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
                .help(model.localized("关闭代码导航", english: "Close code navigation"))
            }

            if let error = viewModel.navigationError {
                Text(error)
                    .appFont(.caption)
                    .foregroundStyle(.secondary)
            }

            if let locations = viewModel.navigationResult?.locations, !locations.isEmpty {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(locations) { location in
                            Button {
                                Task { await viewModel.openNavigationLocation(location) }
                            } label: {
                                HStack(alignment: .top, spacing: 10) {
                                    Image(systemName: "arrow.right.circle")
                                        .foregroundStyle(Color.accentColor)
                                        .padding(.top, 1)
                                    VStack(alignment: .leading, spacing: 3) {
                                        Text(model.localized(
                                            "\(location.relativePath) · 第 \(location.line) 行",
                                            english: "\(location.relativePath) · Line \(location.line)"
                                        ))
                                            .appFont(.caption.weight(.semibold))
                                        Text(location.preview.trimmingCharacters(in: .whitespaces))
                                            .appFont(.caption.monospaced())
                                            .foregroundStyle(.secondary)
                                            .lineLimit(2)
                                            .frame(maxWidth: .infinity, alignment: .leading)
                                    }
                                }
                                .padding(.horizontal, 10)
                                .padding(.vertical, 7)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            if location.id != locations.last?.id { Divider() }
                        }
                    }
                }
                .frame(maxHeight: 180)
                .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 8))
                .overlay { RoundedRectangle(cornerRadius: 8).stroke(.separator) }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
        .background(AppPalette.surfaceSubtle)
    }

    private func localizedMode(_ mode: String) -> String {
        switch mode {
        case "heuristic": model.localized("智能定位", english: "Smart location")
        case "text-search": model.localized("全文符号搜索", english: "Full-text symbol search")
        default: mode
        }
    }

    private var backButton: some View {
        Button(model.localized("返回", english: "Back"), systemImage: "chevron.backward") {
            Task { await viewModel.navigateBack() }
        }
        .keyboardShortcut("[", modifiers: .command)
        .disabled(!viewModel.canNavigateBack || viewModel.isNavigating || viewModel.isEditing)
        .help(model.localized("返回上一个位置（⌘[）", english: "Return to the previous location (⌘[)"))
    }

    private func header(_ file: ProjectFileContent) -> some View {
        HStack(spacing: 12) {
            if viewModel.canNavigateBack && !viewModel.isEditing && !shouldShowCodeNavigation(for: file) {
                backButton.labelStyle(.iconOnly)
            }
            VStack(alignment: .leading, spacing: 3) {
                Text(file.name).appFont(.headline)
                Text(file.displayPath ?? file.name)
                    .appFont(.caption.monospaced())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .help(file.displayPath ?? file.name)
            }
            Spacer()
            if viewModel.isEditing {
                Button(model.localized("取消", english: "Cancel")) { viewModel.cancelEditing() }
                Button(
                    viewModel.isSaving
                        ? model.localized("保存中…", english: "Saving…")
                        : model.localized("保存", english: "Save"),
                    systemImage: "square.and.arrow.down"
                ) {
                    Task { await viewModel.save() }
                }
                .buttonStyle(.borderedProminent)
                .disabled(viewModel.isSaving)
            } else {
                Button(
                    model.localized("宠物中打开", english: "Open in Pet"),
                    systemImage: "pawprint.fill"
                ) {
                    model.openPetFile(
                        path: file.path,
                        targetLine: viewModel.selectedLine
                    )
                }
                Button(model.localized("复制", english: "Copy"), systemImage: "doc.on.doc") {
                    Task { await copyToPasteboard(file) }
                }
                Menu {
                    Button(model.localized("在 Finder 中显示", english: "Show in Finder"), systemImage: "folder") { Task { await viewModel.openSelected(mode: .reveal) } }
                    Button(model.localized("使用默认应用打开", english: "Open with Default App"), systemImage: "arrow.up.forward.app") { Task { await viewModel.openSelected(mode: .default) } }
                    Divider()
                    Button(model.localized("删除", english: "Delete"), systemImage: "trash", role: .destructive) { Task { await viewModel.deleteSelected() } }
                        .disabled(viewModel.isMutating)
                } label: { Image(systemName: "ellipsis.circle") }
                if file.isWritable && !file.isBinary {
                    Button(model.localized("编辑", english: "Edit"), systemImage: "pencil") { viewModel.beginEditing() }
                        .buttonStyle(.borderedProminent)
                        .disabled(viewModel.isMutating)
                }
            }
        }
        .padding(14)
    }

    @ViewBuilder
    private func content(_ file: ProjectFileContent) -> some View {
        if viewModel.isEditing {
            CodeEditorView(
                text: $viewModel.draft,
                fileName: file.name,
                targetLine: viewModel.selectedLine,
                onSymbolSelection: viewModel.selectSymbol
            )
            .id(file.path)
            .clipped()
        } else if file.supportsImagePreview {
            ProjectImagePreview(file: file)
        } else if file.isBinary {
            ContentUnavailableView(
                model.localized("二进制文件", english: "Binary File"),
                systemImage: "doc.zipper",
                description: Text(model.localized(
                    "此文件不能在文本编辑器中显示。",
                    english: "This file cannot be displayed in the text editor."
                ))
            )
                .workspaceFill()
        } else {
            if ["md", "markdown"].contains(URL(fileURLWithPath: file.name).pathExtension.lowercased()),
               viewModel.selectedLine == nil {
                MarkdownReaderView(markdown: file.content)
                    .id(file.path)
                    .environment(\.projectMarkdownImages, viewModel.markdownImages(
                        for: file.path, ownerUserID: model.authenticatedUserID
                    ))
                    .environment(\.openURL, OpenURLAction { url in
                        if ["https", "http", "mailto"].contains(url.scheme?.lowercased() ?? "") {
                            return .systemAction
                        }
                        guard url.scheme == nil, !url.path.isEmpty else { return .discarded }
                        Task { await viewModel.openDocumentLink(url, from: file.path) }
                        return .handled
                    })
                    .padding(24)
            } else {
                CodePreviewView(
                    content: file.content,
                    fileName: file.name,
                    targetLine: viewModel.selectedLine,
                    onSymbolSelection: viewModel.selectSymbol
                )
                .id(file.path)
                .clipped()
            }
        }
    }

    private func copyToPasteboard(_ file: ProjectFileContent) async {
        let imageData: Data? = if file.supportsImagePreview {
            await file.loadImagePreviewData()
        } else {
            nil
        }
        guard !Task.isCancelled else { return }
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        if file.supportsImagePreview,
           let data = imageData,
           let type = file.imagePasteboardType {
            pasteboard.setData(data, forType: type)
        } else {
            pasteboard.setString(file.content, forType: .string)
        }
    }
}

struct ProjectMarkdownImageLoader: Sendable {
    struct Scope: Equatable, Sendable {
        let root: String
        let document: String
        let ownerUserID: String
    }

    let scope: Scope
    let service: any ProjectFilesystemServicing
    var mediaWorker: any MediaWorkerImageNormalizing = MediaWorkerProcessClient.shared

    static func relativeURL(from rawValue: String) -> URL? {
        guard let url = URL(string: rawValue), url.scheme == nil, url.host == nil, url.query == nil,
              !url.path(percentEncoded: false).hasPrefix("/"),
              ProjectFileContent.previewableImageExtensions.contains(url.pathExtension.lowercased())
        else { return nil }
        return url
    }

    @MainActor
    func load(_ link: URL) async -> NSImage? {
        // The connector resolves logical project paths and checks the project boundary after symlinks.
        guard let file = try? await service.readLinkedFile(link, from: scope.document, within: scope.root),
              !Task.isCancelled, file.supportsImagePreview else { return nil }
        if file.isSVGPreview {
            return MarkdownInlineSVGRenderer.image(from: file.content)
        }
        guard let source = file.sourceFileURL,
              let thumbnail = try? await AppImageThumbnailLoader.loadLocalFileUsingWorker(
                source, ownerUserID: scope.ownerUserID,
                maximumBytes: MarkdownImageLoader.maximumBytes,
                maximumSourcePixelCount: MarkdownImageLoader.maximumPixelCount,
                maximumDisplayPixelSize: Int(MarkdownImageLoader.maximumDocumentDisplaySize.width * 2),
                mediaWorker: mediaWorker
              ), !Task.isCancelled else { return nil }
        let image = thumbnail.makeNSImage()
        guard let size = MarkdownImageLoader.boundedDisplaySize(image.size) else { return nil }
        image.size = size
        return image
    }
}

enum ProjectImagePreviewLoader {
    static let maximumSourceBytes = 20 * 1_024 * 1_024
    private static let maximumSourcePixelCount = 64_000_000
    private static let maximumDisplayPixelSize = 4_096

    @MainActor
    static func decodeSVG(content: String) -> NSImage? {
        MarkdownInlineSVGRenderer.image(
            from: content,
            maximumSourceBytes: maximumSourceBytes,
            maximumDisplaySize: NSSize(
                width: maximumDisplayPixelSize,
                height: maximumDisplayPixelSize
            )
        )
    }

    static func decode(
        content: String,
        isBinary: Bool,
        sourceFileURL: URL? = nil,
        ownerUserID: String,
        temporaryDirectory: URL = FileManager.default.temporaryDirectory,
        availableCapacityOverride: Int64? = nil,
        mediaWorker: any MediaWorkerImageNormalizing = MediaWorkerProcessClient.shared
    ) async throws -> AppDecodedThumbnail? {
        guard !ownerUserID.isEmpty else { return nil }
        try Task.checkCancellation()
        let source: GeneratedMediaFile?
        let sourceURL: URL
        if let sourceFileURL {
            guard sourceFileURL.isFileURL else {
                throw CocoaError(.fileReadInvalidFileName)
            }
            source = nil
            sourceURL = sourceFileURL
        } else {
            let materialized = try await materializeSource(
                content: content,
                isBinary: isBinary,
                temporaryDirectory: temporaryDirectory,
                availableCapacityOverride: availableCapacityOverride
            )
            source = materialized
            sourceURL = materialized.url
        }
        defer { withExtendedLifetime(source) {} }
        return try await AppImageThumbnailLoader.loadLocalFileUsingWorker(
            sourceURL,
            ownerUserID: ownerUserID,
            maximumBytes: maximumSourceBytes,
            maximumSourcePixelCount: maximumSourcePixelCount,
            maximumDisplayPixelSize: maximumDisplayPixelSize,
            temporaryDirectory: temporaryDirectory,
            availableCapacityOverride: availableCapacityOverride,
            mediaWorker: mediaWorker
        )
    }

    private static func materializeSource(
        content: String,
        isBinary: Bool,
        temporaryDirectory: URL,
        availableCapacityOverride: Int64?
    ) async throws -> GeneratedMediaFile {
        let data: Data
        if isBinary {
            guard content.utf8.count <= 28 * 1_024 * 1_024,
                  let decoded = Data(
                    base64Encoded: content,
                    options: .ignoreUnknownCharacters
                  ),
                  !decoded.isEmpty,
                  decoded.count <= maximumSourceBytes else { throw CocoaError(.fileReadCorruptFile) }
            data = decoded
        } else {
            guard content.utf8.count > 0,
                  content.utf8.count <= maximumSourceBytes else {
                throw CocoaError(.fileReadCorruptFile)
            }
            data = Data(content.utf8)
        }
        try Task.checkCancellation()
        let body = AsyncThrowingStream<Data, Error> { continuation in
            continuation.yield(data)
            continuation.finish()
        }
        return try await ChatOSMediaArtifactFileWriter.writeDownloadedImage(
            body,
            maximumBytes: maximumSourceBytes,
            expectedBytes: data.count,
            temporaryDirectory: temporaryDirectory,
            availableCapacityOverride: availableCapacityOverride
        )
    }
}

private struct ProjectImagePreview: View {
    @EnvironmentObject private var model: AppModel
    let file: ProjectFileContent
    @State private var image: NSImage?
    @State private var loadFailed = false

    var body: some View {
        Group {
            if let image {
                GeometryReader { geometry in
                    ZStack {
                        CheckerboardBackground()
                        Image(nsImage: image)
                            .resizable()
                            .interpolation(.high)
                            .aspectRatio(contentMode: .fit)
                            .frame(
                                maxWidth: max(geometry.size.width - 48, 1),
                                maxHeight: max(geometry.size.height - 48, 1)
                            )
                            .padding(24)
                    }
                }
                .workspaceFill()
            } else if loadFailed {
                ContentUnavailableView(
                    model.localized("无法预览图片", english: "Unable to preview image"),
                    systemImage: "photo.badge.exclamationmark",
                    description: Text(model.localized(
                        "图片数据无效，或系统暂不支持此图片格式。",
                        english: "The image data is invalid or this format is not currently supported."
                    ))
                )
                    .workspaceFill()
            } else {
                ProgressView().workspaceFill()
            }
        }
        .task(id: "\(model.authenticatedUserID ?? "signed-out")|\(file.path)|\(file.size)|\(file.modifiedAt?.timeIntervalSince1970 ?? 0)") {
            image = nil
            loadFailed = false
            guard let ownerUserID = model.authenticatedUserID else {
                loadFailed = true
                return
            }
            let content = file.content
            let isBinary = file.isBinary
            if file.isSVGPreview {
                guard let decoded = ProjectImagePreviewLoader.decodeSVG(content: content) else {
                    loadFailed = true
                    return
                }
                image = decoded
                return
            }
            let decoded: AppDecodedThumbnail?
            do {
                decoded = try await ProjectImagePreviewLoader.decode(
                    content: content,
                    isBinary: isBinary,
                    sourceFileURL: file.sourceFileURL,
                    ownerUserID: ownerUserID
                )
            } catch is CancellationError {
                return
            } catch {
                loadFailed = true
                return
            }
            guard !Task.isCancelled else { return }
            guard model.authenticatedUserID == ownerUserID else { return }
            guard let decoded else {
                loadFailed = true
                return
            }
            image = decoded.makeNSImage()
        }
    }
}

private struct CheckerboardBackground: View {
    private let tileSize: CGFloat = 12

    var body: some View {
        Canvas { context, size in
            context.fill(Path(CGRect(origin: .zero, size: size)), with: .color(Color(nsColor: .textBackgroundColor)))
            let columns = Int(ceil(size.width / tileSize))
            let rows = Int(ceil(size.height / tileSize))
            for row in 0..<rows {
                for column in 0..<columns where (row + column).isMultiple(of: 2) {
                    let rect = CGRect(
                        x: CGFloat(column) * tileSize,
                        y: CGFloat(row) * tileSize,
                        width: tileSize,
                        height: tileSize
                    )
                    context.fill(Path(rect), with: .color(Color.secondary.opacity(0.055)))
                }
            }
        }
        .accessibilityHidden(true)
    }
}

private extension ProjectFileContent {
    static let previewableImageExtensions: Set<String> = [
        "avif", "bmp", "gif", "heic", "heif", "ico", "jpeg", "jpg",
        "png", "svg", "tif", "tiff", "webp",
    ]

    var supportsImagePreview: Bool {
        if contentType?.lowercased().hasPrefix("image/") == true { return true }
        if Self.previewableImageExtensions.contains(
            URL(fileURLWithPath: name).pathExtension.lowercased()
        ) {
            return true
        }
        return false
    }

    var isSVGPreview: Bool {
        URL(fileURLWithPath: name).pathExtension.lowercased() == "svg"
    }

    func loadImagePreviewData() async -> Data? {
        if let sourceFileURL {
            return try? await AppCancellableDetachedWork.run {
                try AppBoundedFileReader.read(
                    sourceFileURL,
                    maximumBytes: ProjectImagePreviewLoader.maximumSourceBytes
                )
            }
        }
        if isBinary { return Data(base64Encoded: content, options: .ignoreUnknownCharacters) }
        return Data(content.utf8)
    }

    var imagePasteboardType: NSPasteboard.PasteboardType? {
        let type = contentType.flatMap { UTType(mimeType: $0) }
            ?? UTType(filenameExtension: URL(fileURLWithPath: name).pathExtension)
        guard let type, type.conforms(to: .image) else { return nil }
        return NSPasteboard.PasteboardType(type.identifier)
    }
}
