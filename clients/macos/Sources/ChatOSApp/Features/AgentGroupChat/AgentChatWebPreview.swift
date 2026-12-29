import ChatOSCore
import SwiftUI
import WebKit

/// No file base URL, application bridge, persistent website data or remote
/// subresources. The untrusted document runs in its own opaque sandbox origin.
enum AgentChatWebPage {
    static func html(_ source: String) -> String {
        let escaped = source.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "\"", with: "&quot;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
        return wrapper(
            body: #"<iframe title="Preview" sandbox="allow-scripts" srcdoc="\#(escaped)"></iframe>"#,
            script: "'unsafe-inline'"
        )
    }

    static func svg(_ data: Data) -> String {
        // Image mode disables SVG scripts, event handlers and nested documents.
        var source = String(decoding: data, as: UTF8.self)
        if let tag = source.range(of: #"<svg\b[^>]*>"#, options: .regularExpression),
           source[tag].range(of: #"\sxmlns\s*="#, options: .regularExpression) == nil {
            // Standalone XML needs the namespace that HTML normally supplies.
            source.insert(contentsOf: #" xmlns="http://www.w3.org/2000/svg""#,
                          at: source.index(tag.lowerBound, offsetBy: 4))
        }
        return wrapper(body: #"<img alt="SVG" src="data:image/svg+xml;base64,\#(Data(source.utf8).base64EncodedString())">"#,
                script: "'none'")
    }

    private static func wrapper(body: String, script: String) -> String {
        """
        <!doctype html><html><head><meta charset="utf-8">
        <meta http-equiv="Content-Security-Policy" content="default-src 'none'; script-src \(script); \
        style-src 'unsafe-inline'; img-src data:; font-src data:; media-src data:; \
        connect-src 'none'; object-src 'none'; worker-src 'none'; base-uri 'none'; form-action 'none'">
        <meta name="referrer" content="no-referrer">
        <style>html,body,iframe,img{border:0;margin:0;width:100%;height:100%;display:block}
        body{overflow:hidden;background:white}img{object-fit:contain}</style>
        </head><body>\(body)</body></html>
        """
    }
}

struct AgentChatWebPreview: NSViewRepresentable {
    let page: String
    let onFailure: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(onFailure: onFailure) }

    func makeNSView(context: Context) -> WKWebView {
        let web = Self.makeWebView(coordinator: context.coordinator)
        web.loadHTMLString(page, baseURL: nil)
        return web
    }

    static func makeWebView(coordinator: Coordinator) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.preferences.javaScriptCanOpenWindowsAutomatically = false
        configuration.mediaTypesRequiringUserActionForPlayback = .all
        let web = WKWebView(frame: .zero, configuration: configuration)
        web.navigationDelegate = coordinator
        web.uiDelegate = coordinator
        web.allowsLinkPreview = false
        return web
    }

    // Attachment IDs are immutable. Preserve controls and scroll position when
    // the scheduler refreshes the surrounding conversation.
    func updateNSView(_ web: WKWebView, context: Context) {}

    static func dismantleNSView(_ web: WKWebView, coordinator: Coordinator) {
        web.navigationDelegate = nil
        web.uiDelegate = nil
        web.stopLoading()
    }

    @MainActor
    final class Coordinator: NSObject, WKNavigationDelegate, WKUIDelegate {
        let onFailure: () -> Void
        init(onFailure: @escaping () -> Void) { self.onFailure = onFailure }

        func webView(
            _ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
            decisionHandler: @escaping @MainActor @Sendable (WKNavigationActionPolicy) -> Void
        ) {
            let url = action.request.url?.absoluteString
            let allowed = action.targetFrame != nil && !action.shouldPerformDownload
                && (url == "about:blank" || url == "about:srcdoc" || url?.hasPrefix("about:srcdoc#") == true)
            decisionHandler(allowed ? .allow : .cancel)
        }

        func webView(
            _ webView: WKWebView, runOpenPanelWith parameters: WKOpenPanelParameters,
            initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping @MainActor @Sendable ([URL]?) -> Void
        ) { completionHandler(nil) }

        func webView(
            _ webView: WKWebView, decideMediaCapturePermissionsFor origin: WKSecurityOrigin,
            initiatedBy frame: WKFrameInfo, type: WKMediaCaptureType
        ) async -> WKPermissionDecision { .deny }

        func webViewWebContentProcessDidTerminate(_ webView: WKWebView) { onFailure() }
        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) { onFailure() }
        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
            onFailure()
        }
    }
}
