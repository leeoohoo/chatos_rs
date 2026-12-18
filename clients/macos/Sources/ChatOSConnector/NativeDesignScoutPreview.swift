import AppKit
import ChatOSCore
import Foundation
import WebKit

@MainActor
final class NativeDesignScoutPreview: NSObject, WKNavigationDelegate {
    private struct Grant: Decodable {
        let url: URL
        let origin: String
        let destination: String
        let kind: String
        let target: String
    }

    private let launch: LocalConnectorPluginApplicationLaunch
    private let selection: PluginDesignSelection
    private let grant: Grant
    private let viewport: String
    private let webView: WKWebView
    private var navigation: WKNavigation?
    private var completion: CheckedContinuation<Void, any Error>?
    private var observedSelectors: Set<String> = []
    private var navigationFailed = false
    private var lastImage: Data?
    private var firstImage: Data?
    private var firstScrollPosition: CGPoint?

    func directionImage(for binding: PluginDesignSelection) -> Data? {
        binding == selection ? firstImage : nil
    }

    func reviewImage(for binding: PluginDesignSelection) -> Data? {
        binding == selection ? lastImage : nil
    }

    private static func sample(_ image: CGImage) throws -> String {
        var rgba = [UInt8](repeating: 0, count: 32 * 24 * 4)
        try rgba.withUnsafeMutableBytes { buffer in
            guard let context = CGContext(data: buffer.baseAddress, width: 32, height: 24,
                    bitsPerComponent: 8, bytesPerRow: 128, space: CGColorSpaceCreateDeviceRGB(),
                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
                throw NativePluginRuntimeError.invalidMCPResponse("无法采样设计截图。")
            }
            context.interpolationQuality = .high
            context.draw(image, in: .init(x: 0, y: 0, width: 32, height: 24))
        }
        var rgb = Data(capacity: 32 * 24 * 3)
        for index in stride(from: 0, to: rgba.count, by: 4) {
            rgb.append(contentsOf: rgba[index..<(index + 3)])
        }
        return rgb.base64EncodedString()
    }

    static func open(
        service: NativeLocalConnectorService,
        owner: String,
        project: String,
        projectRoot: URL,
        selection: PluginDesignSelection,
        viewport: String,
        installationSHA256: String
    ) async throws -> NativeDesignScoutPreview {
        let launch = try await service.launchPluginApplication(
            pluginID: NativeDesignScoutIdentity.pluginID,
            componentKey: NativeDesignScoutIdentity.applicationKey,
            context: .init(projectID: project, projectName: nil, projectRoot: projectRoot.path),
            expectedOwnerUserID: owner
        )
        guard launch.artifactSHA256 == installationSHA256 else {
            throw NativePluginRuntimeError.invalidRequest("设计插件已更新，请在新会话中重新选择设计。")
        }
        return try await open(launch: launch, selection: selection, viewport: viewport)
    }

    static func open(
        launch: LocalConnectorPluginApplicationLaunch,
        selection: PluginDesignSelection,
        viewport: String
    ) async throws -> NativeDesignScoutPreview {
        let data = try await DesignScoutHostRequest.post(
            "preview",
            body: Self.body(["selection": selection.scoutJSON]),
            launch: launch
        )
        let grant = try JSONDecoder().decode(Grant.self, from: data)
        guard DesignScoutHostRequest.isPreviewGrant(grant.url), grant.target == selection.target,
              let origin = URL(string: grant.origin), DesignScoutHostRequest.sameOrigin(grant.url, origin),
              ["svg", "static-site"].contains(grant.kind),
              ["desktop", "mobile"].contains(viewport) else {
            throw NativePluginRuntimeError.invalidMCPResponse("设计预览授权无效。")
        }
        let preview = NativeDesignScoutPreview(launch: launch, selection: selection, grant: grant, viewport: viewport)
        do {
            try await preview.load()
            return preview
        } catch {
            await preview.close()
            throw error
        }
    }

    private init(
        launch: LocalConnectorPluginApplicationLaunch,
        selection: PluginDesignSelection,
        grant: Grant,
        viewport: String
    ) {
        self.launch = launch
        self.selection = selection
        self.grant = grant
        self.viewport = viewport
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.userContentController.addUserScript(.init(
            source: Self.monitor, injectionTime: .atDocumentStart, forMainFrameOnly: true
        ))
        let size = viewport == "mobile" ? CGSize(width: 390, height: 844) : CGSize(width: 1365, height: 900)
        webView = WKWebView(frame: CGRect(origin: .zero, size: size), configuration: configuration)
        super.init()
        webView.navigationDelegate = self
    }

    func capture(click: String? = nil, scroll: Double? = nil, waitMs: Double = 0, firstRender: Bool = false) async throws -> NativeJSONValue {
        lastImage = nil
        if let click {
            guard grant.kind == "static-site", observedSelectors.contains(click) else {
                throw NativePluginRuntimeError.invalidRequest("请从上一张预览的可操作元素中选择。")
            }
            let clicked = try await webView.callAsyncJavaScript(
                "const element = document.querySelector(selector); if (!element) return false; element.click(); return true;",
                arguments: ["selector": click], in: nil, contentWorld: .defaultClient
            ) as? Bool
            guard clicked == true else {
                throw NativePluginRuntimeError.invalidRequest("页面已变化，请先重新检查预览。")
            }
            try await Task.sleep(for: .milliseconds(250))
        }
        if let scroll {
            _ = try await webView.callAsyncJavaScript(
                "window.scrollBy({top: delta, behavior: 'instant'});",
                arguments: ["delta": scroll], in: nil, contentWorld: .defaultClient
            )
        }
        if waitMs > 0 { try await Task.sleep(for: .milliseconds(min(3000, waitMs))) }
        try await waitForDocument()
        let json = try await webView.evaluateJavaScript(Self.inspect) as? String
        guard let json, let data = json.data(using: .utf8),
              case var .object(details) = try JSONDecoder().decode(NativeJSONValue.self, from: data),
              let url = webView.url, DesignScoutHostRequest.sameOrigin(url, grant.url),
              !navigationFailed else {
            throw NativePluginRuntimeError.invalidMCPResponse("预览未成功加载，请重新打开。")
        }
        let expected = URL(string: grant.destination, relativeTo: grant.url)?.absoluteURL
        if firstRender, expected?.path != url.path {
            throw NativePluginRuntimeError.invalidRequest("预览导航到了另一页，请检查该页面的跳转后重试。")
        }
        if grant.kind == "svg", details["imageReady"]?.jsonBool != true {
            throw NativePluginRuntimeError.invalidRequest("SVG 无法渲染，请检查 XML 和画板内容。")
        }
        let image = try await webView.takeSnapshot(configuration: nil)
        var frame = CGRect(origin: .zero, size: image.size)
        guard let cgImage = image.cgImage(forProposedRect: &frame, context: nil, hints: nil),
              let jpeg = NSBitmapImageRep(cgImage: cgImage).representation(
                using: .jpeg, properties: [.compressionFactor: 0.82]
              ), !jpeg.isEmpty, jpeg.count <= 1_600_000,
              webView.url == url, !navigationFailed else {
            throw NativePluginRuntimeError.invalidMCPResponse("浏览器截图不可用，请重新打开预览。")
        }
        observedSelectors = Set((details["controls"]?.jsonArray ?? []).compactMap {
            $0.jsonObject?["selector"]?.jsonString
        })
        details["viewport"] = .string(viewport)
        details["kind"] = .string(grant.kind)
        if grant.kind == "static-site" { details["path"] = .string(url.path) }
        details.removeValue(forKey: "imageReady")
        try Task.checkCancellation()
        let scrollPosition = CGPoint(x: details["scrollX"]?.jsonNumber ?? 0, y: details["scrollY"]?.jsonNumber ?? 0)
        let compareMotion = !firstRender && waitMs >= 100 && scroll == nil
            && expected?.path == url.path && firstScrollPosition == scrollPosition
        if (firstRender || compareMotion), selection.version == "draft" {
            let clean = details["errors"]?.jsonArray?.isEmpty == true
            if clean {
                let evidence = try await DesignScoutHostRequest.post(
                    firstRender ? "record-render" : "record-motion",
                    body: Self.body([
                        "selection": selection.scoutJSON, "target": .string(grant.target), "viewport": .string(viewport),
                        "visual": .object([
                            "pixels": .string(try Self.sample(cgImage)),
                            "issues": details["visualIssues"] ?? .array([]),
                            "animations": details["animations"] ?? .number(0),
                            "reducedMotion": details["reducedMotion"] ?? .bool(false)
                        ]),
                    ]),
                    launch: launch
                )
                if compareMotion {
                    details["frameComparison"] = try JSONDecoder().decode(NativeJSONValue.self, from: evidence)
                }
            }
            if firstRender { details["renderRecorded"] = .bool(clean) }
        }
        if firstRender, details["errors"]?.jsonArray?.isEmpty == true {
            firstImage = jpeg
            firstScrollPosition = scrollPosition
        }
        lastImage = jpeg
        return .object([
            "structuredContent": .object(details),
            "content": .array([.object([
                "type": .string("image"), "mimeType": .string("image/jpeg"), "data": .string(jpeg.base64EncodedString()),
            ]), .object([
                "type": .string("text"), "text": .string(NativeJSONValue.object(details).canonicalJSONString),
            ])]),
            "isError": .bool(false),
        ])
    }

    func close() async {
        firstImage = nil
        lastImage = nil
        webView.stopLoading()
        _ = try? await DesignScoutHostRequest.post(
            "close-preview",
            body: Self.body(["selection": selection.scoutJSON, "origin": .string(grant.origin)]),
            launch: launch
        )
    }

    private func load() async throws {
        let watchdog = Task { @MainActor [weak self] in
            try await Task.sleep(for: .seconds(10))
            self?.fail(NativePluginRuntimeError.timeout)
        }
        defer { watchdog.cancel() }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                completion = continuation
                navigation = webView.load(URLRequest(url: grant.url, timeoutInterval: 10))
                if navigation == nil { fail(NativePluginRuntimeError.processUnavailable) }
            }
        } onCancel: {
            Task { @MainActor in self.fail(CancellationError()) }
        }
    }

    private func waitForDocument() async throws {
        for _ in 0..<24 {
            try Task.checkCancellation()
            if !webView.isLoading, !navigationFailed,
               (try? await webView.evaluateJavaScript("document.readyState === 'complete' && (!document.fonts || document.fonts.status === 'loaded')")) as? Bool == true {
                return
            }
            try await Task.sleep(for: .milliseconds(100))
        }
        throw NativePluginRuntimeError.invalidMCPResponse("预览未加载完成，请检查页面和站内资源。")
    }

    func webView(
        _ webView: WKWebView,
        decidePolicyFor action: WKNavigationAction,
        decisionHandler: @escaping @MainActor @Sendable (WKNavigationActionPolicy) -> Void
    ) {
        let allowed = action.targetFrame?.isMainFrame == true
            && action.request.url.map { DesignScoutHostRequest.sameOrigin($0, grant.url) } == true
            && action.request.httpMethod == "GET"
        decisionHandler(allowed ? .allow : .cancel)
    }

    func webView(
        _ webView: WKWebView,
        decidePolicyFor response: WKNavigationResponse,
        decisionHandler: @escaping @MainActor @Sendable (WKNavigationResponsePolicy) -> Void
    ) {
        guard response.isForMainFrame, let http = response.response as? HTTPURLResponse,
              200..<300 ~= http.statusCode, response.canShowMIMEType else {
            decisionHandler(.cancel)
            fail(NativePluginRuntimeError.invalidRequest("预览页面不存在、已过期或加载失败。"))
            return
        }
        decisionHandler(.allow)
    }

    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        navigationFailed = false
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        guard self.navigation === navigation, let completion else { return }
        self.completion = nil
        completion.resume()
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: any Error) {
        fail(NativePluginRuntimeError.invalidRequest("浏览器无法加载预览。"))
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: any Error) {
        fail(NativePluginRuntimeError.invalidRequest("浏览器无法打开预览。"))
    }

    private func fail(_ error: any Error) {
        navigationFailed = true
        if let completion {
            self.completion = nil
            webView.stopLoading()
            completion.resume(throwing: error)
        }
    }

    private static func body(_ values: [String: NativeJSONValue]) throws -> Data {
        try JSONEncoder().encode(NativeJSONValue.object(values))
    }

    private static let monitor = #"""
    (() => {
      const diagnostics = [];
      const add = (value) => {
        if (diagnostics.length < 20) diagnostics.push(String(value ?? 'Unknown error').slice(0, 300));
      };
      Object.defineProperty(window, '__scoutDiagnostics', {value: diagnostics});
      window.addEventListener('error', event => {
        const node = event.target;
        add(event.message ?? ('Resource failed: ' + (node?.getAttribute?.('src') ?? node?.getAttribute?.('href') ?? node?.nodeName)));
      }, true);
      window.addEventListener('unhandledrejection', event => add(event.reason));
      window.addEventListener('securitypolicyviolation', event => add('Blocked by preview policy: ' + event.violatedDirective));
      const reportError = console.error.bind(console);
      console.error = (...args) => { add(args.join(' ')); reportError(...args); };
    })();
    """#

    private static let inspect = #"""
    JSON.stringify((() => {
      function selector(element) {
        const path = [];
        while (element && element !== document.body) {
          if (element.id && document.querySelectorAll('#' + CSS.escape(element.id)).length === 1) {
            path.unshift('#' + CSS.escape(element.id));
            return path.join(' > ');
          }
          const index = Array.from(element.parentElement.children).indexOf(element) + 1;
          path.unshift(element.localName + ':nth-child(' + index + ')');
          element = element.parentElement;
        }
        return 'body > ' + path.join(' > ');
      }
      const controls = Array.from(document.querySelectorAll('a[href],button,input[type=button],summary,[role=button]'))
        .filter(element => element.getClientRects().length > 0).slice(0, 36).map(element => ({
          selector: selector(element), label: (element.innerText || element.getAttribute('aria-label') || element.value || '').trim().slice(0,160)
        }));
      const image = document.querySelector('img[src="/board.svg"]');
      const visualIssues = [];
      if (document.documentElement.scrollWidth > innerWidth + 2) visualIssues.push('Horizontal page overflow');
      // Authors mark essential objects only. Decorative scenery can bleed outside the frame.
      for (const node of document.querySelectorAll('[data-scout-focus]')) {
        if (visualIssues.length >= 12) break;
        const box = node.getBoundingClientRect();
        const label = (node.getAttribute('data-scout-focus') || node.tagName).slice(0, 80);
        if (box.width < 1 || box.height < 1 || (node.checkVisibility && !node.checkVisibility({opacityProperty:true,visibilityProperty:true}))) {
          visualIssues.push('Invisible focal element: ' + label);
          continue;
        }
        let left = 0, right = innerWidth, top = -Infinity, bottom = Infinity;
        for (let p = node.parentElement; p && p !== document.body; p = p.parentElement) {
          const s = getComputedStyle(p), r = p.getBoundingClientRect();
          if (/hidden|clip/.test(s.overflowX)) { left = Math.max(left,r.left); right = Math.min(right,r.right); }
          if (/hidden|clip/.test(s.overflowY)) { top = Math.max(top,r.top); bottom = Math.min(bottom,r.bottom); }
        }
        if (box.left < left - 2 || box.right > right + 2 || box.top < top - 2 || box.bottom > bottom + 2) {
          visualIssues.push('Clipped focal element: ' + label);
        }
      }
      return {
        title: document.title.slice(0, 220), text: (document.body?.innerText ?? '').slice(0, 4500),
        controls, visualIssues, animations: document.getAnimations().filter(a => a.playState === 'running').length,
        reducedMotion: matchMedia('(prefers-reduced-motion: reduce)').matches,
        errors: window.__scoutDiagnostics?.slice(0, 20) ?? [],
        width: innerWidth, height: innerHeight, scrollX, scrollY,
        pageWidth: document.documentElement.scrollWidth, pageHeight: document.documentElement.scrollHeight,
        imageReady: Boolean(image?.complete && image.naturalWidth > 0)
      };
    })())
    """#
}
