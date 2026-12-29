import AppKit
import ChatOSCore
import ChatOSModelCapabilities
import WebKit

enum MermaidFailure: Error, Equatable {
    case unavailable, tooLarge, timeout, invalid(String)

    func message(_ language: ChatOSLanguage) -> String {
        switch self {
        case .unavailable: language.localized("图表渲染器不可用", english: "Diagram renderer unavailable")
        case .tooLarge: language.localized("图表超出预览限制", english: "Diagram exceeds preview limits")
        case .timeout: language.localized("图表渲染超时", english: "Diagram rendering timed out")
        case .invalid(let detail): language.localized("图表解析失败", english: "Invalid diagram") + " · " + detail
        }
    }
}

/// Render only diagram text in a private, offscreen page. Each request gets a fresh
/// document and JS context. The Markdown view receives a static, non-interactive image.
@MainActor
final class MarkdownMermaidRenderer: NSObject, WKNavigationDelegate {
    static let shared = MarkdownMermaidRenderer()
    static let maximumDiagrams = 12
    static let maximumBytes = AgentChatMediaFormat.maximumDiagramBytes
    typealias Output = Result<NSImage, MermaidFailure>

    private struct Request {
        let id: UUID
        let source: String
        let dark: Bool
        let vector: Bool
        let continuation: CheckedContinuation<Output, Never>
        var key: NSString { ((vector ? "V" : "B") + (dark ? "D" : "L") + source) as NSString }
    }

    private static let script: String? = {
        var bundle = ChatOSPackageResourceBundleLocator.locate(
            named: "ChatOSSwift_ChatOSApp.bundle", in: [.main, Bundle(for: MarkdownMermaidRenderer.self)]
        )
        #if DEBUG
        if bundle == nil { bundle = .module }
        #endif
        guard let url = bundle?.url(forResource: "mermaid.min", withExtension: "js", subdirectory: "Mermaid")
        else { return nil }
        return try? String(contentsOf: url, encoding: .utf8)
    }()
    private var queue: [Request] = []
    private var active: Request?
    private var webView: WKWebView?
    private var watchdog: Task<Void, Never>?
    private var releaseTask: Task<Void, Never>?
    private let cache: NSCache<NSString, NSImage> = {
        let cache = NSCache<NSString, NSImage>()
        cache.countLimit = 24
        cache.totalCostLimit = 64 * 1024 * 1024
        return cache
    }()

    func render(_ source: String, dark: Bool, vector: Bool = false) async -> Output {
        guard !Task.isCancelled else { return .failure(.unavailable) }
        guard source.utf8.count <= Self.maximumBytes else { return .failure(.tooLarge) }
        let id = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                queue.append(Request(id: id, source: source, dark: dark, vector: vector, continuation: continuation))
                startNext()
            }
        } onCancel: {
            Task { @MainActor in
                if let index = self.queue.firstIndex(where: { $0.id == id }) {
                    self.queue.remove(at: index).continuation.resume(returning: .failure(.unavailable))
                } else if self.active?.id == id {
                    self.finish(id, .failure(.unavailable))
                }
            }
        }
    }

    private func startNext() {
        guard active == nil else { return }
        releaseTask?.cancel()
        while !queue.isEmpty {
            let request = queue.removeFirst()
            if let image = cache.object(forKey: request.key) {
                request.continuation.resume(returning: .success(image))
                continue
            }
            guard let script = Self.script else {
                request.continuation.resume(returning: .failure(.unavailable))
                continue
            }
            active = request
            if webView == nil {
                let config = WKWebViewConfiguration()
                config.websiteDataStore = .nonPersistent()
                config.userContentController.addUserScript(WKUserScript(
                    source: script, injectionTime: .atDocumentEnd, forMainFrameOnly: true, in: .defaultClient
                ))
                webView = WKWebView(frame: NSRect(x: 0, y: 0, width: 1600, height: 1600), configuration: config)
                webView?.navigationDelegate = self
            }
            let id = request.id
            watchdog = Task { [weak self] in
                do { try await Task.sleep(for: .seconds(10)) } catch { return }
                self?.finish(id, .failure(.timeout))
            }
            webView?.loadHTMLString(Self.page, baseURL: nil)
            return
        }
        releaseTask = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(2)) } catch { return }
            self?.webView = nil
        }
    }

    private func finish(_ id: UUID, _ result: Output) {
        guard let request = active, request.id == id else { return }
        watchdog?.cancel()
        active = nil
        switch result {
        case let .success(image):
            let cost = image.representations.reduce(0) { $0 + $1.pixelsWide * $1.pixelsHigh * 4 }
            cache.setObject(image, forKey: request.key, cost: max(1, cost))
        case .failure:
            webView?.navigationDelegate = nil
            webView?.stopLoading()
            webView = nil
        }
        request.continuation.resume(returning: result)
        startNext()
    }

    func webView(
        _ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
        decisionHandler: @escaping @MainActor @Sendable (WKNavigationActionPolicy) -> Void
    ) {
        let allowed = action.targetFrame?.isMainFrame == true && action.request.url?.absoluteString == "about:blank"
        decisionHandler(allowed ? .allow : .cancel)
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        if webView === self.webView, let id = active?.id { finish(id, .failure(.unavailable)) }
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        guard webView === self.webView, let request = active else { return }
        let id = request.id
        webView.callAsyncJavaScript(
            Self.renderScript, arguments: ["source": request.source, "dark": request.dark],
            in: nil, in: .defaultClient
        ) { [weak self, weak webView] result in
            guard let self, let webView, self.active?.id == id else { return }
            guard case let .success(value) = result else {
                return self.finish(id, .failure(.unavailable))
            }
            if let error = value as? String {
                return self.finish(id, .failure(.invalid(error)))
            }
            guard let size = value as? [Double], size.count == 2,
                  size.allSatisfy({ (1...1600).contains($0) }) else {
                return self.finish(id, .failure(.tooLarge))
            }
            let rect = CGRect(x: 0, y: 0, width: size[0], height: size[1])
            if request.vector {
                // Only an opened preview needs scalable text and paths. Retain the
                // static image boundary: no web view or interactive links in the UI.
                let config = WKPDFConfiguration()
                config.rect = rect
                webView.createPDF(configuration: config) { [weak self] result in
                    guard case let .success(data) = result, let image = NSImage(data: data) else {
                        self?.finish(id, .failure(.unavailable))
                        return
                    }
                    image.cacheMode = .never
                    self?.finish(id, .success(image))
                }
                return
            }
            let snapshot = WKSnapshotConfiguration()
            snapshot.rect = rect
            webView.takeSnapshot(with: snapshot) { [weak self] image, _ in
                guard let image else { self?.finish(id, .failure(.unavailable)); return }
                self?.finish(id, .success(image))
            }
        }
    }

    private static let page = """
        <!doctype html><meta charset="utf-8">
        <meta http-equiv="Content-Security-Policy"
        content="default-src 'none'; style-src 'unsafe-inline'; base-uri 'none'; form-action 'none'">
        <style>body{margin:0;padding:12px;overflow:hidden}svg{display:block}</style><body></body>
        """

    private static let renderScript = """
        const m = globalThis.mermaid;
        m.initialize({startOnLoad:false, securityLevel:'strict', theme:dark?'dark':'default',
          maxTextSize:48000, maxEdges:500, suppressErrorRendering:true,
          secure:['securityLevel','startOnLoad','maxTextSize','maxEdges','suppressErrorRendering',
                  'themeCSS','dompurifyConfig','secure']});
        try {
          const {svg} = await m.render('diagram', source);
          document.body.style.backgroundColor = dark ? '#1e1e1e' : '#fff';
          document.body.innerHTML = svg;
          const image = document.body.querySelector('svg');
          const {width, height} = image.viewBox.baseVal;
          if (!(width > 0 && height > 0)) return [];
          const scale = Math.min(1, 1576/width, 1576/height, Math.sqrt(1800000/(width*height)));
          image.style.maxWidth = 'none';
          image.style.width = width*scale + 'px';
          image.style.height = height*scale + 'px';
          await document.fonts.ready;
          return [Math.ceil(width*scale)+24, Math.ceil(height*scale)+24];
        } catch(e) {
          return String(e.message || e).slice(0,240);
        }
        """
}
