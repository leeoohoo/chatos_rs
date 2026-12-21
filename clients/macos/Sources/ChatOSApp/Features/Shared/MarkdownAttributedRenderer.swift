import Foundation
import AppKit
import ImageIO
import SwiftUI

@MainActor
enum MarkdownAttributedRenderer {
    static let imageSourceURLKey = NSAttributedString.Key("ChatOSMarkdownImageSourceURL")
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
                    imageSourceURLKey,
                    value: url,
                    range: NSRange(location: 0, length: placeholder.length)
                )
                result.append(placeholder)
            }

        case let .mermaid(source):
            let start = result.length
            append(.code(language: "mermaid", content: source), loadedImages: loadedImages, to: result)
            result.addAttribute(
                mermaidSource, value: source, range: NSRange(location: start, length: result.length - start)
            )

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
