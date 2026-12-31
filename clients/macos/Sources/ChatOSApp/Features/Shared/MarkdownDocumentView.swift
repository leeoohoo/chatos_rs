import Foundation
import AppKit
import ChatOSCore
import ImageIO
import SwiftUI

struct MarkdownDocumentView: View {
    enum WidthBehavior: Equatable {
        case fill
        case fitContent
    }

    private struct LoadedDocument {
        let source: String
        let blocks: [MarkdownBlock]
    }

    private let markdown: String
    private let allowsTextSelection: Bool
    private let widthBehavior: WidthBehavior
    private let viewport: MarkdownViewport

    @State private var loadedDocument: LoadedDocument?
    @Environment(\.locale) private var locale
    @State private var preview: MarkdownMermaidWindow?

    init(
        markdown: String,
        allowsTextSelection: Bool = true,
        widthBehavior: WidthBehavior = .fill,
        maximumHeight: CGFloat = MarkdownLayoutPolicy.maximumInlineHeight
    ) {
        self.markdown = markdown
        self.allowsTextSelection = allowsTextSelection
        self.widthBehavior = widthBehavior
        viewport = .bounded(maximumHeight: maximumHeight)

        let initialBlocks = MarkdownRenderCache.shared.cachedBlocks(for: markdown)
        _loadedDocument = State(
            initialValue: initialBlocks.map { LoadedDocument(source: markdown, blocks: $0) }
        )
    }

    private init(
        markdown: String,
        allowsTextSelection: Bool = true,
        widthBehavior: WidthBehavior = .fill,
        viewport: MarkdownViewport
    ) {
        self.markdown = markdown
        self.allowsTextSelection = allowsTextSelection
        self.widthBehavior = widthBehavior
        self.viewport = viewport

        let initialBlocks = MarkdownRenderCache.shared.cachedBlocks(for: markdown)
        _loadedDocument = State(
            initialValue: initialBlocks.map { LoadedDocument(source: markdown, blocks: $0) }
        )
    }

    var body: some View {
        Group {
            if let loadedDocument {
                if viewport.fillsAvailableHeight || (viewport != .natural
                    && MarkdownLayoutPolicy.shouldUseBoundedViewport(loadedDocument.source)) {
                    MarkdownNativeScrollView(
                        source: loadedDocument.source,
                        blocks: loadedDocument.blocks,
                        showDiagram: showDiagram,
                        allowsTextSelection: allowsTextSelection,
                        widthBehavior: widthBehavior,
                        viewport: viewport
                    )
                    .frame(
                        maxWidth: widthBehavior == .fill ? .infinity : nil,
                        maxHeight: viewport.fillsAvailableHeight ? .infinity : nil,
                        alignment: .leading
                    )
                } else {
                    MarkdownNativeTextView(
                        source: loadedDocument.source,
                        blocks: loadedDocument.blocks,
                        showDiagram: showDiagram,
                        allowsTextSelection: allowsTextSelection,
                        widthBehavior: widthBehavior,
                        reuseChatLayout: viewport == .natural
                    )
                    .frame(
                        maxWidth: widthBehavior == .fill ? .infinity : nil,
                        alignment: .leading
                    )
                }
            } else {
                markdownLoadingPlaceholder
            }
        }
        .onDisappear { preview?.window?.close() }
        .task(id: markdown) {
            guard loadedDocument?.source != markdown else { return }
            let source = markdown
            if let previousSource = loadedDocument?.source,
               MarkdownLayoutPolicy.shouldDebounceStreamingUpdate(
                   previousSource: previousSource,
                   nextSource: source
               ) {
                do {
                    try await Task.sleep(for: MarkdownLayoutPolicy.streamingUpdateDebounce)
                } catch {
                    return
                }
            }
            let parsed: [MarkdownBlock]
            do {
                parsed = try await AppCancellableDetachedWork.run {
                    let blocks = MarkdownRenderCache.shared.blocks(for: source)
                    guard !Task.isCancelled else { return [] }
                    MarkdownRenderCache.shared.prepareInlineAttributes(for: blocks)
                    return blocks
                }
            } catch {
                return
            }
            guard !Task.isCancelled, source == markdown else { return }
            loadedDocument = LoadedDocument(source: source, blocks: parsed)
        }
    }

    private func showDiagram(_ diagram: MarkdownDiagram) {
        let presenter = preview ?? MarkdownMermaidWindow()
        preview = presenter
        presenter.window(for: diagram, locale: locale).makeKeyAndOrderFront(nil)
    }

    @ViewBuilder
    private var markdownLoadingPlaceholder: some View {
        HStack(spacing: 8) {
            ProgressView().controlSize(.small)
            Text("正在解析 Markdown…")
                .appFont(.caption)
                .foregroundStyle(.secondary)
        }
        .frame(
            maxWidth: .infinity,
            minHeight: viewport.fillsAvailableHeight ? nil : 64,
            maxHeight: viewport.fillsAvailableHeight ? .infinity : nil,
            alignment: .topLeading
        )
    }

    /// The surrounding conversation owns scrolling, including for expanded replies.
    static func chatMessage(_ markdown: String) -> Self {
        Self(markdown: markdown, widthBehavior: .fitContent, viewport: .natural)
    }

    fileprivate static func reader(
        markdown: String,
        allowsTextSelection: Bool
    ) -> Self {
        Self(
            markdown: markdown,
            allowsTextSelection: allowsTextSelection,
            viewport: .reader
        )
    }

    fileprivate static func deferred(
        markdown: String,
        allowsTextSelection: Bool,
        maximumHeight: CGFloat
    ) -> Self {
        Self(
            markdown: markdown,
            allowsTextSelection: allowsTextSelection,
            viewport: .bounded(maximumHeight: maximumHeight)
        )
    }
}

struct DeferredMarkdownDocumentView: View {
    let markdown: String
    var allowsTextSelection = true
    var maximumHeight: CGFloat = MarkdownLayoutPolicy.maximumInlineHeight

    var body: some View {
        MarkdownDocumentView.deferred(
            markdown: markdown,
            allowsTextSelection: allowsTextSelection,
            maximumHeight: maximumHeight
        )
    }
}

/// A full-document reader owns its viewport and scrolling in AppKit. SwiftUI receives a stable
/// rectangle instead of repeatedly measuring the entire document inside a lazy stack.
struct MarkdownReaderView: View {
    let markdown: String
    var allowsTextSelection = true

    var body: some View {
        MarkdownDocumentView.reader(
            markdown: markdown,
            allowsTextSelection: allowsTextSelection
        )
    }
}

/// A single AppKit text layout per Markdown document. SwiftUI's selectable `Text` creates a
/// `SelectionOverlay` for each rendered fragment. On macOS 26, a document containing many
/// fragments (especially a fenced SVG block) can enter an AttributeGraph invalidation loop.
/// NSTextView owns selection and wrapping without involving those overlays.
private struct MarkdownNativeTextView: NSViewRepresentable {
    @Environment(\.openURL) private var openURL
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.chatLanguage) private var language
    let source: String
    let blocks: [MarkdownBlock]
    let showDiagram: (MarkdownDiagram) -> Void
    let allowsTextSelection: Bool
    let widthBehavior: MarkdownDocumentView.WidthBehavior
    let reuseChatLayout: Bool

    func makeNSView(context: Context) -> MarkdownLayoutTextView {
        MarkdownLayoutTextView()
    }

    func updateNSView(_ textView: MarkdownLayoutTextView, context: Context) {
        textView.linkHandler = { openURL($0) }
        textView.showDiagram = showDiagram
        textView.setDocument(
            source: source,
            blocks: blocks,
            allowsTextSelection: allowsTextSelection,
            dark: colorScheme == .dark,
            language: language,
            reuseChatLayout: reuseChatLayout
        )
    }

    func sizeThatFits(
        _ proposal: ProposedViewSize,
        nsView textView: MarkdownLayoutTextView,
        context: Context
    ) -> CGSize? {
        ChatOSPerformanceSignpost.measure(.markdownLayout) {
            guard let proposedWidth = MarkdownLayoutGeometry.finitePositiveWidth(proposal.width) else {
                return nil
            }
            let width = switch widthBehavior {
            case .fill: proposedWidth
            case .fitContent: textView.width(fittingMaxWidth: proposedWidth)
            }
            return CGSize(width: width, height: textView.height(fittingWidth: width))
        }
    }
}

extension EnvironmentValues {
    @Entry var projectMarkdownImages: ProjectMarkdownImageLoader? = nil
}

private struct MarkdownNativeScrollView: NSViewRepresentable {
    @Environment(\.openURL) private var openURL
    @Environment(\.projectMarkdownImages) private var projectImages
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.chatLanguage) private var language
    let source: String
    let blocks: [MarkdownBlock]
    let showDiagram: (MarkdownDiagram) -> Void
    let allowsTextSelection: Bool
    let widthBehavior: MarkdownDocumentView.WidthBehavior
    let viewport: MarkdownViewport

    func makeNSView(context: Context) -> MarkdownScrollContainerView {
        MarkdownScrollContainerView()
    }

    func updateNSView(_ scrollView: MarkdownScrollContainerView, context: Context) {
        scrollView.linkHandler = { openURL($0) }
        scrollView.markdownTextView.showDiagram = showDiagram
        scrollView.setDocument(
            source: source,
            blocks: blocks,
            projectImages: projectImages,
            allowsTextSelection: allowsTextSelection,
            dark: colorScheme == .dark,
            language: language
        )
    }

    func sizeThatFits(
        _ proposal: ProposedViewSize,
        nsView scrollView: MarkdownScrollContainerView,
        context: Context
    ) -> CGSize? {
        ChatOSPerformanceSignpost.measure(.markdownLayout) {
            guard let proposedWidth = MarkdownLayoutGeometry.finitePositiveWidth(proposal.width) else {
                return nil
            }
            let width = switch widthBehavior {
            case .fill: proposedWidth
            case .fitContent: scrollView.textWidth(fittingMaxWidth: proposedWidth)
            }
            let contentHeight = scrollView.textHeight(fittingWidth: width)
            let height = MarkdownLayoutGeometry.resolvedHeight(
                contentHeight: contentHeight,
                proposedHeight: proposal.height,
                viewport: viewport
            )
            return CGSize(width: width, height: height)
        }
    }
}

enum MarkdownLayoutGeometry {
    static func finitePositiveWidth(_ width: CGFloat?) -> CGFloat? {
        guard let width, width.isFinite, width > 0 else { return nil }
        return width
    }

    static func widthCacheKey(fittingWidth width: CGFloat) -> UInt64? {
        guard let width = finitePositiveWidth(width) else { return nil }
        return Double(max(width, 1)).bitPattern
    }

    static func resolvedHeight(
        contentHeight: CGFloat,
        proposedHeight: CGFloat?,
        viewport: MarkdownViewport
    ) -> CGFloat {
        let safeContentHeight = finitePositiveWidth(contentHeight) ?? 1
        switch viewport {
        case .natural:
            return safeContentHeight
        case let .bounded(maximumHeight):
            let safeMaximumHeight = finitePositiveWidth(maximumHeight)
                ?? MarkdownLayoutPolicy.maximumInlineHeight
            return min(safeContentHeight, safeMaximumHeight)
        case .reader:
            return finitePositiveWidth(proposedHeight)
                ?? min(safeContentHeight, MarkdownLayoutPolicy.maximumInlineHeight)
        }
    }
}

@MainActor
private final class MarkdownScrollContainerView: NSScrollView {
    let markdownTextView = MarkdownLayoutTextView()
    var linkHandler: ((URL) -> Void)? {
        get { markdownTextView.linkHandler }
        set { markdownTextView.linkHandler = newValue }
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        drawsBackground = false
        borderType = .noBorder
        hasHorizontalScroller = false
        hasVerticalScroller = true
        autohidesScrollers = true
        scrollerStyle = .overlay
        horizontalScrollElasticity = .none
        verticalScrollElasticity = .automatic
        automaticallyAdjustsContentInsets = false
        contentInsets = NSEdgeInsets(top: 0, left: 0, bottom: 0, right: 0)
        documentView = markdownTextView

        markdownTextView.minSize = .zero
        markdownTextView.maxSize = NSSize(
            width: CGFloat.greatestFiniteMagnitude,
            height: CGFloat.greatestFiniteMagnitude
        )
        markdownTextView.isHorizontallyResizable = false
        markdownTextView.isVerticallyResizable = true
        markdownTextView.autoresizingMask = [.width]
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func layout() {
        super.layout()
        let width = max(contentSize.width, 1)
        let height = max(markdownTextView.height(fittingWidth: width), contentSize.height)
        let nextSize = NSSize(width: width, height: height)
        if abs(markdownTextView.frame.width - nextSize.width) > 0.5
            || abs(markdownTextView.frame.height - nextSize.height) > 0.5 {
            markdownTextView.setFrameSize(nextSize)
        }
    }

    func setDocument(
        source: String,
        blocks: [MarkdownBlock],
        projectImages: ProjectMarkdownImageLoader?,
        allowsTextSelection: Bool,
        dark: Bool,
        language: ChatOSLanguage
    ) {
        markdownTextView.setDocument(
            source: source,
            blocks: blocks,
            projectImages: projectImages,
            allowsTextSelection: allowsTextSelection,
            dark: dark,
            language: language
        )
        needsLayout = true
    }

    func textHeight(fittingWidth width: CGFloat) -> CGFloat {
        markdownTextView.height(fittingWidth: width)
    }

    func textWidth(fittingMaxWidth maxWidth: CGFloat) -> CGFloat {
        markdownTextView.width(fittingMaxWidth: maxWidth)
    }
}

@MainActor
final class MarkdownLayoutTextView: NSTextView {
    var linkHandler: ((URL) -> Void)?
    private static let imageCache: NSCache<NSString, NSImage> = {
        let cache = NSCache<NSString, NSImage>()
        cache.countLimit = 32
        cache.totalCostLimit = 64 * 1_024 * 1_024
        return cache
    }()
    private var source = ""
    private var measurements = MarkdownTextLayout()
    private var imageLoadTask: Task<Void, Never>?
    private var imageScope: ProjectMarkdownImageLoader.Scope?
    private var diagramTask: Task<Void, Never>?
    private var diagramDark = false
    private var diagramLanguage = ChatOSLanguage.simplifiedChinese
    var showDiagram: ((MarkdownDiagram) -> Void)?

    init() {
        let storage = NSTextStorage()
        let layoutManager = NSLayoutManager()
        let container = NSTextContainer(
            containerSize: NSSize(width: 0, height: CGFloat.greatestFiniteMagnitude)
        )
        storage.addLayoutManager(layoutManager)
        layoutManager.addTextContainer(container)
        super.init(frame: .zero, textContainer: container)
        delegate = self

        drawsBackground = false
        isEditable = false
        isSelectable = true
        isRichText = true
        importsGraphics = false
        allowsUndo = false
        textContainerInset = .zero
        container.lineFragmentPadding = 0
        container.widthTracksTextView = true
        container.heightTracksTextView = false
        isHorizontallyResizable = false
        isVerticallyResizable = true
        autoresizingMask = [.width]
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        diagramTask?.cancel()
        imageLoadTask?.cancel()
    }

    func setDocument(
        source nextSource: String,
        blocks: [MarkdownBlock],
        projectImages: ProjectMarkdownImageLoader? = nil,
        allowsTextSelection: Bool,
        dark: Bool = false,
        language: ChatOSLanguage = .simplifiedChinese,
        reuseChatLayout: Bool = false
    ) {
        isSelectable = allowsTextSelection
        guard source != nextSource || imageScope != projectImages?.scope
            || (diagramTask != nil && (diagramDark != dark || diagramLanguage != language))
        else { return }
        diagramTask?.cancel()
        diagramTask = nil
        diagramDark = dark
        diagramLanguage = language
        imageLoadTask?.cancel()
        imageScope = projectImages?.scope
        source = nextSource
        let shared = reuseChatLayout && projectImages == nil
            ? MarkdownRenderCache.shared.chatLayout(for: nextSource, blocks: blocks) : nil
        measurements = shared ?? MarkdownTextLayout()
        textStorage?.setAttributedString(measurements.rendered ?? MarkdownAttributedRenderer.render(blocks))
        needsDisplay = true
        if shared != nil { return }

        var seen = Set<String>()
        let diagrams = blocks.compactMap { block -> String? in
            guard seen.count < MarkdownMermaidRenderer.maximumDiagrams,
                  case .mermaid(let text) = block, seen.insert(text).inserted else { return nil }
            return text
        }
        if !diagrams.isEmpty {
            diagramTask = Task { [weak self] in
                for text in diagrams {
                    guard !Task.isCancelled, self != nil else { return }
                    let output = await MarkdownMermaidRenderer.shared.render(text, dark: dark)
                    guard !Task.isCancelled, let self, source == nextSource else { return }
                    replacePlaceholders(
                        key: MarkdownAttributedRenderer.mermaidSource, value: text,
                        with: MarkdownAttributedRenderer.diagram(output, source: text, dark: dark, language: language)
                    )
                }
            }
        }

        let imageBlocks = MarkdownImageLoader.requests(from: blocks, allowProjectImages: projectImages != nil)
        guard !imageBlocks.isEmpty else { return }
        imageLoadTask = Task { [weak self] in
            for (rawURL, url) in imageBlocks {
                guard !Task.isCancelled, self != nil else { return }
                // Relative paths are document-specific and must never enter the shared URL cache.
                if url.scheme == nil {
                    guard let image = await projectImages?.load(url), !Task.isCancelled else { continue }
                    self?.applyLoadedImage(image, sourceURL: rawURL, documentSource: nextSource, link: url)
                    continue
                }
                if let cached = Self.imageCache.object(forKey: rawURL as NSString) {
                    self?.applyLoadedImage(cached, sourceURL: rawURL, documentSource: nextSource)
                    continue
                }
                guard let data = await MarkdownImageLoader.loadRemote(url),
                      !Task.isCancelled else { continue }
                let decoded = await MarkdownImageLoader.decodeOffMain(data)
                guard !Task.isCancelled, let self,
                      let decoded,
                      source == nextSource else { continue }
                let image = NSImage(cgImage: decoded.image, size: decoded.displaySize)
                Self.imageCache.setObject(
                    image,
                    forKey: rawURL as NSString,
                    cost: decoded.cost
                )
                applyLoadedImage(image, sourceURL: rawURL, documentSource: nextSource)
            }
        }
    }

    func height(fittingWidth width: CGFloat) -> CGFloat {
        guard let safeWidth = MarkdownLayoutGeometry.finitePositiveWidth(width),
              let widthKey = MarkdownLayoutGeometry.widthCacheKey(fittingWidth: safeWidth) else {
            return 1
        }
        if let cached = measurements.heights[widthKey] { return cached }
        // Measurement must be pure. Mutating NSTextContainer from NSViewRepresentable's
        // sizeThatFits invalidates the platform view while SwiftUI is placing a lazy stack,
        // producing an endless size/place cycle for very tall messages.
        let measured = textStorage?.boundingRect(
            with: NSSize(width: safeWidth, height: CGFloat.greatestFiniteMagnitude),
            options: [.usesLineFragmentOrigin, .usesFontLeading]
        ).height ?? 1
        let result = max(ceil(measured), 1)
        if measurements.heights.count >= 8 {
            measurements.heights.removeAll(keepingCapacity: true)
        }
        measurements.heights[widthKey] = result
        return result
    }

    func width(fittingMaxWidth maxWidth: CGFloat) -> CGFloat {
        guard let safeMaxWidth = MarkdownLayoutGeometry.finitePositiveWidth(maxWidth),
              let widthKey = MarkdownLayoutGeometry.widthCacheKey(fittingWidth: safeMaxWidth) else {
            return 1
        }
        if let cached = measurements.widths[widthKey] { return cached }
        let measured = textStorage?.boundingRect(
            with: NSSize(width: safeMaxWidth, height: CGFloat.greatestFiniteMagnitude),
            options: [.usesLineFragmentOrigin, .usesFontLeading]
        ).width ?? 1
        let result = min(max(ceil(measured), 1), safeMaxWidth)
        if measurements.widths.count >= 8 {
            measurements.widths.removeAll(keepingCapacity: true)
        }
        measurements.widths[widthKey] = result
        return result
    }

    private func applyLoadedImage(
        _ image: NSImage,
        sourceURL: String,
        documentSource: String,
        link: URL? = nil
    ) {
        guard source == documentSource else { return }
        replacePlaceholders(
            key: MarkdownAttributedRenderer.imageSourceURLKey, value: sourceURL,
            with: MarkdownAttributedRenderer.imageAttachment(image, link: link)
        )
    }

    private func replacePlaceholders(
        key: NSAttributedString.Key, value: String, with replacement: NSAttributedString
    ) {
        guard let textStorage else { return }
        var matchingRanges: [NSRange] = []
        let fullRange = NSRange(location: 0, length: textStorage.length)
        textStorage.enumerateAttribute(key, in: fullRange) { candidate, range, _ in
            if candidate as? String == value { matchingRanges.append(range) }
        }
        guard !matchingRanges.isEmpty else { return }
        textStorage.beginEditing()
        for range in matchingRanges.reversed() {
            textStorage.replaceCharacters(in: range, with: replacement)
        }
        textStorage.endEditing()
        measurements = MarkdownTextLayout()
        invalidateAfterReplacement()
        enclosingScrollView?.needsLayout = true
    }

    private func invalidateAfterReplacement() {
        needsDisplay = true
        // `updateNSView` runs inside SwiftUI's constraint pass. Invalidating intrinsic size from
        // there recursively asks the top-level NSHostingView to update constraints and AppKit
        // eventually aborts the process. Only asynchronous image replacement needs a new size
        // pass, and that notification belongs on the next run-loop turn.
        DispatchQueue.main.async { [weak self] in
            self?.invalidateIntrinsicContentSize()
        }
    }
}

extension View {
    @ViewBuilder
    func appTextSelection(_ isEnabled: Bool) -> some View {
        if isEnabled {
            textSelection(.enabled)
        } else {
            self
        }
    }
}
