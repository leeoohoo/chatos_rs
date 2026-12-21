import AppKit
import ChatOSCore
import SwiftUI

final class MarkdownDiagram: NSObject, Identifiable {
    let image: NSImage
    let source: String

    init(_ image: NSImage, source: String) {
        self.image = image
        self.source = source
    }
}

/// TextKit asks for the attachment size during both offscreen measurement and layout.
/// Use the proposed line width without mutating the text container or the cached image.
final class MarkdownDiagramAttachment: NSTextAttachment {
    override func attachmentBounds(
        for textContainer: NSTextContainer?, proposedLineFragment lineFrag: NSRect,
        glyphPosition position: NSPoint, characterIndex charIndex: Int
    ) -> NSRect {
        let scale = min(1, max(1, lineFrag.width - 2) / max(1, bounds.width), 850 / max(1, bounds.height))
        return NSRect(x: 0, y: 0, width: bounds.width * scale, height: bounds.height * scale)
    }
}

extension MarkdownAttributedRenderer {
    static let mermaidSource = NSAttributedString.Key("ChatOSMermaidSource")
    static let mermaidPreview = NSAttributedString.Key("ChatOSMermaidPreview")

    static func diagram(
        _ output: MarkdownMermaidRenderer.Output, source: String, language: ChatOSLanguage
    ) -> NSAttributedString {
        switch output {
        case let .success(image):
            let attachment = MarkdownDiagramAttachment()
            attachment.image = image
            attachment.bounds = NSRect(origin: .zero, size: image.size)
            let result = NSMutableAttributedString(attachment: attachment)
            let hint = language.localized("放大查看 · 源码", english: "Enlarge · Source")
            result.append(NSAttributedString(
                string: "\n" + hint, attributes: [.font: NSFont.systemFont(ofSize: 12)]
            ))
            result.addAttributes([
                .link: "chatos-mermaid:preview",
                mermaidPreview: MarkdownDiagram(image, source: source),
                .toolTip: hint,
            ], range: NSRange(location: 0, length: result.length))
            return result
        case let .failure(error):
            let fallback = NSMutableAttributedString(
                string: error.message(language) + "\n",
                attributes: [.font: NSFont.systemFont(ofSize: 12), .foregroundColor: NSColor.systemOrange]
            )
            fallback.append(render([.code(language: "mermaid", content: source)]))
            return fallback
        }
    }
}

struct MarkdownMermaidPreview: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.chatLanguage) private var language
    let diagram: MarkdownDiagram
    @State private var showSource = false
    @State private var zoom: CGFloat = 1

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Mermaid").font(.headline)
                Picker("", selection: $showSource) {
                    Text(language.localized("图表", english: "Diagram")).tag(false)
                    Text(language.localized("源码", english: "Source")).tag(true)
                }
                .labelsHidden().pickerStyle(.segmented).fixedSize()
                Spacer()
                if !showSource {
                    Button { zoom = max(0.25, zoom / 1.25) } label: { Image(systemName: "minus.magnifyingglass") }
                    Button(language.localized("适应窗口", english: "Fit")) { zoom = 1 }
                    Button { zoom = min(8, zoom * 1.25) } label: { Image(systemName: "plus.magnifyingglass") }
                } else {
                    Button(language.localized("复制源码", english: "Copy Source")) {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(diagram.source, forType: .string)
                    }
                }
                Button(language.localized("完成", english: "Done")) { dismiss() }.keyboardShortcut(.cancelAction)
            }
            .padding(12)
            Divider()
            GeometryReader { proxy in
                ScrollView([.vertical, .horizontal]) {
                    if showSource {
                        Text(verbatim: diagram.source).font(.system(.body, design: .monospaced))
                            .textSelection(.enabled).padding()
                    } else {
                        let size = diagram.image.size
                        let scale = min(proxy.size.width / size.width, proxy.size.height / size.height) * zoom
                        Image(nsImage: diagram.image)
                            .resizable().interpolation(.high)
                            .frame(width: size.width * scale, height: size.height * scale)
                            .frame(minWidth: proxy.size.width, minHeight: proxy.size.height)
                    }
                }
            }
        }
        .frame(minWidth: 520, idealWidth: 920, maxWidth: .infinity,
               minHeight: 340, idealHeight: 640, maxHeight: .infinity)
    }
}
