import AppKit
import ChatOSCore
import SwiftUI

final class MarkdownDiagram: NSObject, Identifiable {
    let image: NSImage
    let source: String
    let dark: Bool

    init(_ image: NSImage, source: String, dark: Bool) {
        self.image = image
        self.source = source
        self.dark = dark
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
        _ output: MarkdownMermaidRenderer.Output, source: String, dark: Bool, language: ChatOSLanguage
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
                mermaidPreview: MarkdownDiagram(image, source: source, dark: dark),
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

/// A document sheet cannot own a native full-screen Space. Keep preview actions
/// scoped to this window even when another document becomes the key window.
@MainActor
final class MarkdownMermaidWindow: NSObject, NSWindowDelegate, ObservableObject {
    private(set) var window: NSWindow?
    @Published private(set) var isFullScreen = false

    func window(for diagram: MarkdownDiagram, locale: Locale) -> NSWindow {
        let window = self.window ?? makeWindow()
        self.window = window
        let hosting = NSHostingController(
            rootView: MarkdownMermaidPreview(diagram: diagram, presenter: self).environment(\.locale, locale)
        )
        hosting.sizingOptions = []
        window.contentViewController = hosting
        return window
    }

    private func makeWindow() -> NSWindow {
        let screen = NSApplication.shared.keyWindow?.screen ?? NSScreen.main
        let area = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1280, height: 800)
        let size = NSSize(width: min(1280, area.width * 0.9), height: min(1100, area.height * 0.9))
        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered, defer: false, screen: screen
        )
        window.title = "Mermaid"
        window.isReleasedWhenClosed = false
        window.tabbingMode = .disallowed
        window.collectionBehavior = [.fullScreenPrimary]
        window.contentMinSize = NSSize(width: 680, height: 340)
        window.center()
        window.delegate = self
        return window
    }

    func windowDidEnterFullScreen(_ notification: Notification) { isFullScreen = true }
    func windowDidExitFullScreen(_ notification: Notification) { isFullScreen = false }

    func windowWillClose(_ notification: Notification) {
        window?.delegate = nil
        window = nil
        isFullScreen = false
    }
}

enum MarkdownMermaidZoom: Equatable {
    case enlarged
    case fit
    case manual(CGFloat)

    func scale(image: CGSize, viewport: CGSize) -> CGFloat {
        let fit = min(max(1, viewport.width) / max(1, image.width),
                      max(1, viewport.height) / max(1, image.height))
        switch self {
        // Inline attachments never exceed 100%. Allow scrolling for long diagrams.
        case .enlarged: return min(3, max(1.25, fit))
        case .fit: return fit
        case .manual(let scale): return scale
        }
    }
}

private struct MarkdownMermaidPreview: View {
    @Environment(\.chatLanguage) private var language
    let diagram: MarkdownDiagram
    @ObservedObject var presenter: MarkdownMermaidWindow
    @State private var showSource = false
    @State private var vectorImage: NSImage?
    @State private var zoom = MarkdownMermaidZoom.enlarged
    @State private var viewport = CGSize.zero

    var body: some View {
        let size = diagram.image.size
        let scale = zoom.scale(image: size, viewport: viewport)
        VStack(spacing: 0) {
            HStack {
                Picker("", selection: $showSource) {
                    Text(language.localized("图表", english: "Diagram")).tag(false)
                    Text(language.localized("源码", english: "Source")).tag(true)
                }
                .labelsHidden().pickerStyle(.segmented).fixedSize()
                Spacer()
                if showSource {
                    Button(language.localized("复制源码", english: "Copy Source")) {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(diagram.source, forType: .string)
                    }
                } else {
                    zoomControls(scale: scale)
                }
                Spacer()
                Button {
                    presenter.window?.toggleFullScreen(nil)
                } label: {
                    if presenter.isFullScreen {
                        Label(language.localized("退出全屏", english: "Exit Full Screen"),
                              systemImage: "arrow.down.right.and.arrow.up.left")
                    } else {
                        Label(language.localized("全屏", english: "Full Screen"),
                              systemImage: "arrow.up.left.and.arrow.down.right")
                    }
                }
                Button(language.localized("完成", english: "Done")) { presenter.window?.close() }
            }
            .padding(12)
            Divider()
            if showSource {
                ScrollView([.vertical, .horizontal]) {
                    Text(verbatim: diagram.source).font(.system(.body, design: .monospaced))
                        .textSelection(.enabled).padding()
                }
            } else {
                ScrollView([.vertical, .horizontal]) {
                    Image(nsImage: vectorImage ?? diagram.image)
                        .resizable().interpolation(.high)
                        .frame(width: size.width * scale, height: size.height * scale)
                        .frame(minWidth: viewport.width, minHeight: viewport.height)
                }
                .defaultScrollAnchor(size.height > size.width ? .top : .topLeading)
                .onGeometryChange(for: CGSize.self, of: { $0.size }) { viewport = $0 }
            }
        }
        .task {
            let result = await MarkdownMermaidRenderer.shared.render(diagram.source, dark: diagram.dark, vector: true)
            if !Task.isCancelled, case .success(let image) = result { vectorImage = image }
        }
        .onExitCommand {
            if presenter.isFullScreen { presenter.window?.toggleFullScreen(nil) }
            else { presenter.window?.close() }
        }
    }

    private func zoomControls(scale: CGFloat) -> some View {
        HStack(spacing: 12) {
            Button { zoom = .manual(max(0.05, scale / 1.25)) } label: {
                Label(language.localized("缩小", english: "Zoom Out"), systemImage: "minus.magnifyingglass")
            }
            .labelStyle(.iconOnly)
            .keyboardShortcut("-")
            .disabled(scale <= 0.05)
            Text("\(Int((scale * 100).rounded()))%").monospacedDigit().frame(width: 52)
            Button { zoom = .manual(min(8, scale * 1.25)) } label: {
                Label(language.localized("放大", english: "Zoom In"), systemImage: "plus.magnifyingglass")
            }
            .labelStyle(.iconOnly)
            .keyboardShortcut("=")
            .disabled(scale >= 8)
            Divider().frame(height: 16)
            Button("100%") { zoom = .manual(1) }.keyboardShortcut("0")
            Button(language.localized("适应窗口", english: "Fit")) { zoom = .fit }
        }
        .fixedSize()
    }
}
