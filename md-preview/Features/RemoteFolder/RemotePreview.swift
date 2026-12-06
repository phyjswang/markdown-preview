import WebKit

/// An isolated reader: no file URL handler, editor bridge, disk cache, or
/// navigation into the local document controller. WebKit resolves relative
/// references against the remote document URL (including ../ and fragments).
@MainActor
final class RemotePreview: NSObject, WKURLSchemeHandler, WKNavigationDelegate {
    let folder: RemoteFolder
    let webView: WKWebView
    var report: (String) -> Void = { _ in }
    private var requests: [ObjectIdentifier: Task<Void, Never>] = [:]
    private var selected: URL?

    init(folder: RemoteFolder) {
        self.folder = folder
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        // WKWebView copies its configuration. Register the handler before
        // creating the view, without a view → handler → view retain cycle.
        let handler = Handler()
        configuration.setURLSchemeHandler(handler, forURLScheme: folder.origin.scheme!)
        webView = WKWebView(frame: .zero, configuration: configuration)
        super.init()
        handler.owner = self
        webView.navigationDelegate = self
        webView.setValue(false, forKey: "drawsBackground") // show the themed window before the first page
        webView.pageZoom = MarkdownWebView.clampedZoom(TextSizeSetting.currentZoom)
    }

    private final class Handler: NSObject, WKURLSchemeHandler {
        weak var owner: RemotePreview?
        func webView(_ view: WKWebView, start task: any WKURLSchemeTask) { owner?.webView(view, start: task) }
        func webView(_ view: WKWebView, stop task: any WKURLSchemeTask) { owner?.webView(view, stop: task) }
    }

    func open(_ url: URL) {
        selected = url
        webView.load(URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData))
    }

    func refresh() { if let selected { open(selected) } }

    func stepZoom(increasing: Bool) {
        let zoom = MarkdownWebView.nextZoomStep(from: webView.pageZoom, increasing: increasing)
        webView.pageZoom = zoom
        MarkdownWebView.storeZoom(zoom, forKey: TextSizeSetting.defaultsKey)
    }

    /// Styling is local to the loaded page. Do not navigate (or re-fetch
    /// Markdown and images over SSH) when the reader picks another theme.
    func applyReadingLook() {
        let font = DocumentFontSetting.current
        let layout = ReaderLayoutSetting.current.pageCSS + "\n:root { --mdp-doc-font: \(font.fontFamily); --mdp-code-font-size: \(font.codeFontSize); }"
        let colors = ThemeColorsSetting.current.markdownThemeOverrides?.css ?? ""
        webView.evaluateJavaScript(ThemeColorsSetting.styleUpdateScript(css: colors)
                                   + ReaderLayoutSetting.styleUpdateScript(css: layout), completionHandler: nil)
    }

    func stop() {
        webView.stopLoading()
        requests.values.forEach { $0.cancel() }
        requests.removeAll()
    }

    func webView(_ webView: WKWebView, start task: any WKURLSchemeTask) {
        let id = ObjectIdentifier(task)
        requests[id] = Task { [weak self] in
            guard let self else { return }
            defer { requests.removeValue(forKey: id) }
            do {
                guard let url = task.request.url else { throw URLError(.badURL) }
                let ext = url.pathExtension.lowercased()
                let data: Data, mime: String, policy: String
                if ProjectFileIndex.markdownExtensions.contains(ext) {
                    let source = try await folder.read(url, limit: 2 << 20)
                    data = try await Self.render(source)
                    mime = "text/html; charset=utf-8"
                    policy = "default-src 'none'; script-src 'unsafe-inline'; style-src 'unsafe-inline'; img-src md-remote: data:; font-src data:; base-uri 'none'; form-action 'none'"
                } else {
                    let images = ["png": "image/png", "jpg": "image/jpeg", "jpeg": "image/jpeg", "gif": "image/gif",
                                  "webp": "image/webp", "svg": "image/svg+xml", "avif": "image/avif"]
                    guard let imageType = images[ext] else { throw URLError(.unsupportedURL) }
                    mime = imageType
                    policy = "sandbox; default-src 'none'; style-src 'unsafe-inline'"
                    data = try await folder.read(url, limit: 16 << 20)
                }
                try Task.checkCancellation()
                guard let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: [
                    "Content-Type": mime, "Cache-Control": "no-store", "Content-Security-Policy": policy,
                    "X-Content-Type-Options": "nosniff"
                ]) else { throw URLError(.badServerResponse) }
                task.didReceive(response)
                task.didReceive(data)
                task.didFinish()
            } catch {
                if !Task.isCancelled { task.didFailWithError(error) }
            }
        }
    }

    @concurrent private static func render(_ data: Data) async throws -> Data {
        try Task.checkCancellation()
        guard let source = String(data: data, encoding: .utf8) else { throw CocoaError(.fileReadCorruptFile) }
        let page = MarkdownHTML.render(markdown: source, allowsScroll: true,
                                       themeOverrides: ThemeColorsSetting.current.markdownThemeOverrides)
        return Data(page.html.utf8)
    }

    func webView(_ webView: WKWebView, stop task: any WKURLSchemeTask) {
        requests.removeValue(forKey: ObjectIdentifier(task))?.cancel()
    }

    func webView(_ view: WKWebView, decidePolicyFor action: WKNavigationAction,
                 decisionHandler: @escaping @MainActor @Sendable (WKNavigationActionPolicy) -> Void) {
        guard let url = action.request.url else { decisionHandler(.cancel); return }
        if action.targetFrame?.isMainFrame == true, (try? folder.components(of: url)) != nil,
           ProjectFileIndex.markdownExtensions.contains(url.pathExtension.lowercased()) {
            selected = url
            decisionHandler(.allow)
        } else {
            decisionHandler(.cancel)
            if action.navigationType == .linkActivated, ["https", "http", "mailto"].contains(url.scheme) {
                NSWorkspace.shared.open(url)
            }
        }
    }

    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) { report(L("Loading…")) }
    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        // A theme may have changed while this page or one of its images was loading.
        applyReadingLook()
        report("")
    }
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        if (error as NSError).code != NSURLErrorCancelled { report(error.localizedDescription) }
    }
    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        report(error.localizedDescription)
    }
}
