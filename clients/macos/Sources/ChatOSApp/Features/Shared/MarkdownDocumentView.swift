import Foundation
import AppKit
import ImageIO
import SwiftUI

private let markdownImageSourceURLKey = NSAttributedString.Key(
    "ChatOSMarkdownImageSourceURL"
)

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
                if viewport.fillsAvailableHeight
                    || MarkdownLayoutPolicy.shouldUseBoundedViewport(loadedDocument.source) {
                    MarkdownNativeScrollView(
                        source: loadedDocument.source,
                        blocks: loadedDocument.blocks,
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
                        allowsTextSelection: allowsTextSelection,
                        widthBehavior: widthBehavior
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
    let source: String
    let blocks: [MarkdownBlock]
    let allowsTextSelection: Bool
    let widthBehavior: MarkdownDocumentView.WidthBehavior

    func makeNSView(context: Context) -> MarkdownLayoutTextView {
        MarkdownLayoutTextView()
    }

    func updateNSView(_ textView: MarkdownLayoutTextView, context: Context) {
        textView.linkHandler = { openURL($0) }
        textView.setDocument(
            source: source,
            blocks: blocks,
            allowsTextSelection: allowsTextSelection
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

private struct MarkdownNativeScrollView: NSViewRepresentable {
    @Environment(\.openURL) private var openURL
    let source: String
    let blocks: [MarkdownBlock]
    let allowsTextSelection: Bool
    let widthBehavior: MarkdownDocumentView.WidthBehavior
    let viewport: MarkdownViewport

    func makeNSView(context: Context) -> MarkdownScrollContainerView {
        MarkdownScrollContainerView()
    }

    func updateNSView(_ scrollView: MarkdownScrollContainerView, context: Context) {
        scrollView.linkHandler = { openURL($0) }
        scrollView.setDocument(
            source: source,
            blocks: blocks,
            allowsTextSelection: allowsTextSelection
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
    private let markdownTextView = MarkdownLayoutTextView()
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
        allowsTextSelection: Bool
    ) {
        markdownTextView.setDocument(
            source: source,
            blocks: blocks,
            allowsTextSelection: allowsTextSelection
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
    private var measuredHeights: [UInt64: CGFloat] = [:]
    private var measuredWidths: [UInt64: CGFloat] = [:]
    private var imageLoadTask: Task<Void, Never>?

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
        imageLoadTask?.cancel()
    }

    func setDocument(
        source nextSource: String,
        blocks: [MarkdownBlock],
        allowsTextSelection: Bool
    ) {
        isSelectable = allowsTextSelection
        guard source != nextSource else { return }
        imageLoadTask?.cancel()
        source = nextSource
        textStorage?.setAttributedString(MarkdownAttributedRenderer.render(blocks))
        invalidateMeasurements(notifyContainer: false)

        let imageBlocks = MarkdownRemoteImageLoader.requests(from: blocks)
        guard !imageBlocks.isEmpty else { return }
        imageLoadTask = Task { [weak self] in
            guard let self else { return }
            for (rawURL, url) in imageBlocks {
                guard !Task.isCancelled else { return }
                if let cached = Self.imageCache.object(forKey: rawURL as NSString) {
                    applyLoadedImage(cached, sourceURL: rawURL, documentSource: nextSource)
                    continue
                }
                guard let data = await MarkdownRemoteImageLoader.load(url),
                      !Task.isCancelled else { continue }
                let decoded = await MarkdownRemoteImageLoader.decodeOffMain(data)
                guard !Task.isCancelled,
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
        if let cached = measuredHeights[widthKey] { return cached }
        // Measurement must be pure. Mutating NSTextContainer from NSViewRepresentable's
        // sizeThatFits invalidates the platform view while SwiftUI is placing a lazy stack,
        // producing an endless size/place cycle for very tall messages.
        let measured = textStorage?.boundingRect(
            with: NSSize(width: safeWidth, height: CGFloat.greatestFiniteMagnitude),
            options: [.usesLineFragmentOrigin, .usesFontLeading]
        ).height ?? 1
        let result = max(ceil(measured), 1)
        if measuredHeights.count >= 8 {
            measuredHeights.removeAll(keepingCapacity: true)
        }
        measuredHeights[widthKey] = result
        return result
    }

    func width(fittingMaxWidth maxWidth: CGFloat) -> CGFloat {
        guard let safeMaxWidth = MarkdownLayoutGeometry.finitePositiveWidth(maxWidth),
              let widthKey = MarkdownLayoutGeometry.widthCacheKey(fittingWidth: safeMaxWidth) else {
            return 1
        }
        if let cached = measuredWidths[widthKey] { return cached }
        let measured = textStorage?.boundingRect(
            with: NSSize(width: safeMaxWidth, height: CGFloat.greatestFiniteMagnitude),
            options: [.usesLineFragmentOrigin, .usesFontLeading]
        ).width ?? 1
        let result = min(max(ceil(measured), 1), safeMaxWidth)
        if measuredWidths.count >= 8 {
            measuredWidths.removeAll(keepingCapacity: true)
        }
        measuredWidths[widthKey] = result
        return result
    }

    private func applyLoadedImage(
        _ image: NSImage,
        sourceURL: String,
        documentSource: String
    ) {
        guard source == documentSource, let textStorage else { return }
        var matchingRanges: [NSRange] = []
        let fullRange = NSRange(location: 0, length: textStorage.length)
        textStorage.enumerateAttribute(
            markdownImageSourceURLKey,
            in: fullRange
        ) { value, range, _ in
            guard value as? String == sourceURL else { return }
            matchingRanges.append(range)
        }
        guard !matchingRanges.isEmpty else { return }
        let replacement = MarkdownAttributedRenderer.imageAttachment(image)
        textStorage.beginEditing()
        for range in matchingRanges.reversed() {
            textStorage.replaceCharacters(in: range, with: replacement)
        }
        textStorage.endEditing()
        invalidateMeasurements(notifyContainer: true)
        enclosingScrollView?.needsLayout = true
    }

    private func invalidateMeasurements(notifyContainer: Bool) {
        measuredHeights.removeAll(keepingCapacity: true)
        measuredWidths.removeAll(keepingCapacity: true)
        needsDisplay = true
        guard notifyContainer else { return }
        // `updateNSView` runs inside SwiftUI's constraint pass. Invalidating intrinsic size from
        // there recursively asks the top-level NSHostingView to update constraints and AppKit
        // eventually aborts the process. Only asynchronous image replacement needs a new size
        // pass, and that notification belongs on the next run-loop turn.
        DispatchQueue.main.async { [weak self] in
            self?.invalidateIntrinsicContentSize()
        }
    }
}

@MainActor
enum MarkdownAttributedRenderer {
    private static let inlineIntentKey = NSAttributedString.Key("NSInlinePresentationIntent")

    private static let codeBlockBackgroundColor = adaptiveColor(light: 0.965, dark: 0.145)
    private static let inlineCodeBackgroundColor = adaptiveColor(light: 0.93, dark: 0.22)
    static let tableHeaderBackgroundColor = adaptiveColor(light: 0.92, dark: 0.22)
    static let tableAlternateBackgroundColor = adaptiveColor(light: 0.975, dark: 0.17)
    static let subtleBorderColor = adaptiveColor(light: 0.82, dark: 0.34)

    static func render(
        _ blocks: [MarkdownBlock],
        loadedImages: [String: NSImage] = [:]
    ) -> NSAttributedString {
        let result = NSMutableAttributedString()
        var renderedSVGCount = 0
        for (index, block) in blocks.enumerated() {
            if index > 0 { result.append(NSAttributedString(string: "\n\n")) }
            if case let .svg(content) = block {
                renderedSVGCount += 1
                if renderedSVGCount > MarkdownInlineSVGRenderer.maximumImagesPerDocument {
                    append(
                        .code(language: "svg", content: content),
                        loadedImages: loadedImages,
                        to: result
                    )
                    continue
                }
            }
            append(block, loadedImages: loadedImages, to: result)
        }
        return result
    }

    private static func append(
        _ block: MarkdownBlock,
        loadedImages: [String: NSImage],
        to result: NSMutableAttributedString
    ) {
        switch block {
        case let .heading(level, text):
            let size: CGFloat = switch level {
            case 1: 20
            case 2: 17
            case 3: 15
            default: 13
            }
            result.append(inline(text, font: .systemFont(ofSize: size, weight: .bold)))

        case let .paragraph(text):
            result.append(inline(text, font: .systemFont(ofSize: 13)))

        case let .list(items):
            for (index, item) in items.enumerated() {
                if index > 0 { result.append(NSAttributedString(string: "\n")) }
                let indent = String(repeating: "    ", count: item.depth)
                result.append(NSAttributedString(
                    string: "\(indent)\(item.marker) ",
                    attributes: baseAttributes(font: .systemFont(ofSize: 13, weight: .semibold))
                ))
                result.append(inline(item.text, font: .systemFont(ofSize: 13)))
            }

        case let .quote(text):
            result.append(NSAttributedString(
                string: "▎ ",
                attributes: baseAttributes(
                    font: .systemFont(ofSize: 13, weight: .semibold),
                    color: .secondaryLabelColor
                )
            ))
            result.append(inline(
                text,
                font: .systemFont(ofSize: 13),
                color: .secondaryLabelColor
            ))

        case let .image(altText, url):
            if let image = loadedImages[url] {
                result.append(imageAttachment(image))
            } else {
                let label = altText.isEmpty ? "图片" : altText
                let placeholder = NSMutableAttributedString(
                    string: "🖼 \(label)",
                    attributes: baseAttributes(
                        font: .systemFont(ofSize: 13, weight: .medium),
                        color: .secondaryLabelColor
                    )
                )
                if let link = URL(string: url) {
                    placeholder.addAttribute(
                        .link,
                        value: link,
                        range: NSRange(location: 0, length: placeholder.length)
                    )
                }
                placeholder.addAttribute(
                    markdownImageSourceURLKey,
                    value: url,
                    range: NSRange(location: 0, length: placeholder.length)
                )
                result.append(placeholder)
            }

        case let .svg(content):
            if let image = MarkdownInlineSVGRenderer.image(from: content) {
                result.append(imageAttachment(image))
            } else {
                append(
                    .code(language: "svg", content: content),
                    loadedImages: loadedImages,
                    to: result
                )
            }

        case let .code(language, content):
            let table = NSTextTable()
            table.numberOfColumns = 1
            table.layoutAlgorithm = .fixedLayoutAlgorithm
            table.collapsesBorders = true
            table.setContentWidth(100, type: .percentageValueType)
            let block = NSTextTableBlock(
                table: table,
                startingRow: 0,
                rowSpan: 1,
                startingColumn: 0,
                columnSpan: 1
            )
            block.setWidth(10, type: .absoluteValueType, for: .padding)
            block.setWidth(1, type: .absoluteValueType, for: .border)
            block.setBorderColor(subtleBorderColor)
            block.backgroundColor = codeBlockBackgroundColor

            let paragraph = NSMutableParagraphStyle()
            paragraph.textBlocks = [block]
            paragraph.lineSpacing = 3
            paragraph.paragraphSpacing = 0
            let code = NSMutableAttributedString()
            if let language, !language.isEmpty {
                code.append(NSAttributedString(
                    string: language.uppercased() + "\n",
                    attributes: baseAttributes(
                        font: .systemFont(ofSize: 10, weight: .semibold),
                        color: .secondaryLabelColor
                    )
                ))
            }
            code.append(NSAttributedString(
                string: content.hasSuffix("\n") ? content : content + "\n",
                attributes: [
                    .font: NSFont.monospacedSystemFont(ofSize: 12, weight: .regular),
                    .foregroundColor: NSColor.labelColor,
                ]
            ))
            code.addAttribute(
                .paragraphStyle,
                value: paragraph,
                range: NSRange(location: 0, length: code.length)
            )
            result.append(code)

        case .divider:
            result.append(NSAttributedString(
                string: "────────────────────────",
                attributes: baseAttributes(font: .systemFont(ofSize: 10), color: .separatorColor)
            ))

        case let .table(headers, rows):
            appendTable(headers: headers, rows: rows, to: result)
        }
    }

    static func imageAttachment(_ image: NSImage) -> NSAttributedString {
        let attachment = NSTextAttachment()
        attachment.image = image
        attachment.bounds = NSRect(origin: .zero, size: image.size)
        return NSAttributedString(attachment: attachment)
    }

    static func inline(
        _ source: String,
        font: NSFont,
        color: NSColor = .labelColor
    ) -> NSAttributedString {
        let rendered = NSAttributedString(MarkdownRenderCache.shared.attributedInline(for: source))
        let result = NSMutableAttributedString(attributedString: rendered)
        let fullRange = NSRange(location: 0, length: result.length)
        result.addAttributes(baseAttributes(font: font, color: color), range: fullRange)
        rendered.enumerateAttribute(inlineIntentKey, in: fullRange) { value, range, _ in
            guard let rawValue = (value as? NSNumber)?.intValue else { return }
            var resolvedFont = font
            if rawValue & 4 != 0 {
                resolvedFont = .monospacedSystemFont(ofSize: font.pointSize, weight: .regular)
                result.addAttribute(
                    .backgroundColor,
                    value: inlineCodeBackgroundColor,
                    range: range
                )
            } else {
                if rawValue & 2 != 0 {
                    resolvedFont = NSFontManager.shared.convert(resolvedFont, toHaveTrait: .boldFontMask)
                }
                if rawValue & 1 != 0 {
                    resolvedFont = NSFontManager.shared.convert(resolvedFont, toHaveTrait: .italicFontMask)
                }
            }
            result.addAttribute(.font, value: resolvedFont, range: range)
            if rawValue & 8 != 0 {
                result.addAttribute(.strikethroughStyle, value: NSUnderlineStyle.single.rawValue, range: range)
            }
        }
        return result
    }

    private static func baseAttributes(
        font: NSFont,
        color: NSColor = .labelColor
    ) -> [NSAttributedString.Key: Any] {
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = 3
        return [
            .font: font,
            .foregroundColor: color,
            .paragraphStyle: paragraph,
        ]
    }

    private static func adaptiveColor(light: CGFloat, dark: CGFloat) -> NSColor {
        NSColor(name: nil) { appearance in
            let isDark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            return NSColor(calibratedWhite: isDark ? dark : light, alpha: 1)
        }
    }
}

@MainActor
enum MarkdownInlineSVGRenderer {
    static let maximumSourceBytes = 512 * 1_024
    static let maximumImagesPerDocument = 16
    static let maximumDisplaySize = NSSize(width: 720, height: 520)

    private static let cache: NSCache<NSString, NSImage> = {
        let cache = NSCache<NSString, NSImage>()
        cache.countLimit = maximumImagesPerDocument
        cache.totalCostLimit = 8 * 1_024 * 1_024
        return cache
    }()

    static func image(from source: String) -> NSImage? {
        let key = source as NSString
        if let cached = cache.object(forKey: key) { return cached }

        guard let image = image(
            from: source,
            maximumSourceBytes: maximumSourceBytes,
            maximumDisplaySize: maximumDisplaySize
        ) else { return nil }

        cache.setObject(image, forKey: key, cost: max(source.utf8.count, 1))
        return image
    }

    static func image(
        from source: String,
        maximumSourceBytes: Int,
        maximumDisplaySize: NSSize
    ) -> NSImage? {
        guard maximumSourceBytes > 0 else { return nil }

        let trimmed = source.trimmingCharacters(in: .whitespacesAndNewlines)
        let svgStart = trimmed.range(of: "<svg", options: .caseInsensitive)
        let prefix = svgStart.map { trimmed[..<$0.lowerBound].trimmingCharacters(in: .whitespacesAndNewlines) }
        guard !trimmed.isEmpty,
              trimmed.utf8.count <= maximumSourceBytes,
              svgStart != nil,
              prefix?.isEmpty == true || (prefix?.hasPrefix("<?xml") == true && prefix?.hasSuffix("?>") == true),
              trimmed.range(of: "</svg>", options: [.caseInsensitive, .backwards]) != nil,
              isPassiveStandaloneSVG(trimmed),
              let image = NSImage(data: Data(trimmed.utf8)),
              let displaySize = boundedDisplaySize(
                image.size,
                maximumDisplaySize: maximumDisplaySize
              ) else { return nil }

        image.size = displaySize
        return image
    }

    static func boundedDisplaySize(_ sourceSize: NSSize) -> NSSize? {
        boundedDisplaySize(sourceSize, maximumDisplaySize: maximumDisplaySize)
    }

    private static func boundedDisplaySize(
        _ sourceSize: NSSize,
        maximumDisplaySize: NSSize
    ) -> NSSize? {
        guard sourceSize.width.isFinite, sourceSize.height.isFinite,
              sourceSize.width > 0, sourceSize.height > 0,
              maximumDisplaySize.width.isFinite, maximumDisplaySize.height.isFinite,
              maximumDisplaySize.width > 0, maximumDisplaySize.height > 0 else { return nil }
        let scale = min(
            1,
            min(
                maximumDisplaySize.width / sourceSize.width,
                maximumDisplaySize.height / sourceSize.height
            )
        )
        return NSSize(
            width: max(1, sourceSize.width * scale),
            height: max(1, sourceSize.height * scale)
        )
    }

    private static func isPassiveStandaloneSVG(_ source: String) -> Bool {
        let lowercased = source.lowercased()
        let forbiddenFragments = [
            "<!doctype", "<!entity", "<script", "<foreignobject",
            "javascript:", "onload=", "onerror=", "href=\"http",
            "href='http", "href=\"file:", "href='file:", "url(http",
        ]
        return !forbiddenFragments.contains(where: lowercased.contains)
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
