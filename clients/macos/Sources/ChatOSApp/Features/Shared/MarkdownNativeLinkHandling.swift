import AppKit
import Foundation

extension MarkdownLayoutTextView: NSTextViewDelegate {
    func textView(_ textView: NSTextView, clickedOnLink link: Any, at charIndex: Int) -> Bool {
        if let storage = textStorage, (0..<storage.length).contains(charIndex),
           let diagram = storage.attribute(
               MarkdownAttributedRenderer.mermaidPreview, at: charIndex, effectiveRange: nil
           ) as? MarkdownDiagram {
            showDiagram?(diagram)
            return true
        }
        guard let url = (link as? URL) ?? (link as? String).flatMap(URL.init(string:)) else {
            return true
        }
        linkHandler?(url)
        return true // Never let AppKit launch a raw relative file URL.
    }
}
