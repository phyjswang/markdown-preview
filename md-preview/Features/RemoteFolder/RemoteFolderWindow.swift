import Combine
import SwiftUI
import WebKit

/// Shares the document window's chrome, never its local URLs or write actions.
final class RemoteFolderWindow: NSWindowController, NSWindowDelegate {
    let browser: RemoteReader
    let split = NSSplitViewController()
    var themesPopover: NSPopover?
    var navigationItem: NSToolbarItemGroup?
    private let fullscreenTheme = FullscreenToolbarTheme()
    private static let sizeKey = "RemoteFolderWindow.lastResizedFrameSize"
    var onClose: (() -> Void)?

    convenience init(host: String, path: String) {
        self.init(folder: RemoteFolder(host: host, path: path), location: "\(host):\(path.isEmpty ? "~" : path)")
    }

    init(folder: RemoteFolder, location: String) {
        browser = RemoteReader(folder: folder, location: location)
        let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 800, height: 600),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                              backing: .buffered, defer: false)
        super.init(window: window)
        window.delegate = self
        window.collectionBehavior.insert(.fullScreenPrimary)
        window.tabbingMode = .disallowed
        window.title = location

        let sidebar = RemoteProjectSidebar(browser: browser)
        let sidebarItem = ReaderWindowChrome.sidebar(for: sidebar)
        split.addSplitViewItem(sidebarItem)
        sidebar.install(on: sidebarItem)
        let canvas = NSHostingController(rootView: RemoteReaderCanvas(browser: browser) { [weak window] in
            if let window { ReaderWindowChrome.applyBackground(to: window) }
        })
        canvas.sizingOptions = []
        let detail = NSSplitViewItem(viewController: canvas)
        detail.minimumThickness = 420
        split.addSplitViewItem(detail)
        window.contentViewController = split
        window.minSize = NSSize(width: 680, height: 380)
        attachReaderToolbar(to: window)
        ReaderWindowChrome.applyBackground(to: window)
        // AppKit can replace the initial contentRect with the hosting view's
        // fitting size. Size the finished split window, not the empty window.
        let screen = NSApp.keyWindow?.screen ?? window.screen ?? NSScreen.main
        if let visible = screen?.visibleFrame {
            let saved = UserDefaults.standard.string(forKey: Self.sizeKey).map(NSSizeFromString)
            let preferred = saved.flatMap { $0.width > 0 && $0.height > 0 ? $0 : nil } ?? NSSize(width: 1280, height: 840)
            let width = min(max(window.minSize.width, preferred.width), visible.width)
            let height = min(max(window.minSize.height, preferred.height), visible.height)
            window.setFrame(NSRect(x: (visible.midX - width / 2).rounded(), y: (visible.midY - height / 2).rounded(),
                                   width: width, height: height), display: false)
        }
        split.view.layoutSubtreeIfNeeded()
        split.splitView.setPosition(ReaderWindowChrome.minimumSidebarWidth, ofDividerAt: 0)
        browser.preview.report = { [weak self, weak window, weak sidebar] status in
            guard let self, let window else { return }
            browser.pageStatus = status
            let web = browser.preview.webView
            if let url = web.url, status.isEmpty {
                sidebar?.selectVisible(url)
                window.title = url.lastPathComponent
                window.subtitle = location
            }
            updateNavigation()
        }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func windowDidEndLiveResize(_ notification: Notification) {
        guard let window, !window.styleMask.contains(.fullScreen) else { return }
        UserDefaults.standard.set(NSStringFromSize(window.frame.size), forKey: Self.sizeKey)
    }

    func windowDidUpdate(_ notification: Notification) {
        guard let window, window.styleMask.contains(.fullScreen) else { fullscreenTheme.restore(); return }
        let dark = window.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        fullscreenTheme.update(window: window, color: ThemeColorsSetting.current.color(.windowBackground, dark ? .dark : .light))
    }

    func windowWillClose(_ notification: Notification) {
        (split.splitViewItems.first?.viewController as? RemoteProjectSidebar)?.cancel()
        themesPopover?.close()
        fullscreenTheme.restore()
        browser.preview.stop()
        Task { [folder = browser.folder] in await folder.close() }
        onClose?()
    }

    static func prompt() -> RemoteFolderWindow? {
        let prompt = RemoteFolderPrompt()
        guard prompt.alert.runModal() == .alertFirstButtonReturn else { return nil }
        return RemoteFolderWindow(host: prompt.host.stringValue.trimmingCharacters(in: .whitespacesAndNewlines),
                                  path: prompt.path.stringValue)
    }
}

final class RemoteReader: ObservableObject {
    let folder: RemoteFolder
    let preview: RemotePreview
    let location: String
    @Published var pageStatus = ""

    init(folder: RemoteFolder, location: String) {
        self.folder = folder
        self.location = location
        preview = RemotePreview(folder: folder)
    }
}

private struct RemoteReaderCanvas: View {
    @ObservedObject var browser: RemoteReader
    let updateChrome: () -> Void

    var body: some View {
        RemoteWebContent(view: browser.preview.webView)
            .overlay(alignment: .center) {
                if !browser.pageStatus.isEmpty {
                    Text(browser.pageStatus).padding(10).background(.regularMaterial, in: Capsule())
                }
            }
            .onChange(of: SettingsModel.shared.readingLook) {
                browser.preview.applyReadingLook()
                updateChrome()
            }
            .onChange(of: SettingsModel.shared.textSize) {
                browser.preview.webView.pageZoom = MarkdownWebView.clampedZoom(TextSizeSetting.currentZoom)
            }
    }
}

private struct RemoteWebContent: NSViewRepresentable {
    let view: WKWebView
    func makeNSView(context: Context) -> WKWebView { view }
    func updateNSView(_ nsView: WKWebView, context: Context) {}
}
