import Combine
import SwiftUI
import WebKit

/// This is deliberately not an NSDocument window. Remote content never gets
/// a local file identity, an editor, a file watcher, or a writable sidebar.
final class RemoteFolderWindow: NSWindowController, NSWindowDelegate {
    private let browser: RemoteBrowser
    var onClose: (() -> Void)?

    init(host: String, path: String) {
        browser = RemoteBrowser(folder: RemoteFolder(host: host, path: path))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 940, height: 640),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        super.init(window: window)
        window.title = "\(host):\(path.isEmpty ? "~" : path)"
        window.contentViewController = NSHostingController(rootView: RemoteBrowserView(browser: browser))
        window.minSize = NSSize(width: 560, height: 320)
        window.center()
        window.delegate = self
        browser.browse(browser.folder.origin)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func windowWillClose(_ notification: Notification) {
        browser.close()
        onClose?()
    }

    static func prompt() -> RemoteFolderWindow? {
        let prompt = RemoteFolderPrompt()
        guard prompt.alert.runModal() == .alertFirstButtonReturn else { return nil }
        return RemoteFolderWindow(host: prompt.host.stringValue.trimmingCharacters(in: .whitespacesAndNewlines),
                                  path: prompt.path.stringValue)
    }
}

private final class RemoteBrowser: ObservableObject {
    let folder: RemoteFolder
    let preview: RemotePreview
    @Published var directory: URL
    @Published var entries: [SFTPConnection.Entry] = []
    @Published var listStatus = ""
    @Published var pageStatus = ""
    private var listing: Task<Void, Never>?

    init(folder: RemoteFolder) {
        self.folder = folder
        directory = folder.origin
        preview = RemotePreview(folder: folder)
        preview.report = { [weak self] in self?.pageStatus = $0 }
    }

    func browse(_ url: URL) {
        listing?.cancel()
        directory = url
        entries = []
        listStatus = L("Loading…")
        listing = Task {
            do {
                let result = try await folder.list(url)
                try Task.checkCancellation()
                entries = result
                listStatus = result.isEmpty ? L("No Markdown files or folders.") : ""
            } catch {
                guard !Task.isCancelled else { return }
                listStatus = error.localizedDescription
            }
        }
    }

    func select(_ entry: SFTPConnection.Entry) {
        let url = directory.appending(component: entry.name, directoryHint: entry.isDirectory ? .isDirectory : .notDirectory)
        if entry.isDirectory { browse(url) } else { preview.open(url) }
    }

    func close() {
        listing?.cancel()
        preview.stop()
        Task { [folder] in await folder.close() }
    }
}

private struct RemoteBrowserView: View {
    @ObservedObject var browser: RemoteBrowser
    @State private var showsThemes = false

    var body: some View {
        HSplitView {
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Button { browser.browse(browser.directory.deletingLastPathComponent()) } label: {
                        Image(systemName: "arrow.up")
                    }.disabled(browser.directory.pathComponents.count <= 1).help(L("Up"))
                    Text(browser.directory.path(percentEncoded: false)).lineLimit(1).truncationMode(.head)
                    Spacer()
                    themesButton
                    Button {
                        browser.browse(browser.directory)
                        browser.preview.refresh()
                    } label: { Image(systemName: "arrow.clockwise") }.help(L("Refresh"))
                }.padding(8)
                if !browser.listStatus.isEmpty {
                    Text(browser.listStatus).font(.callout).foregroundStyle(.secondary).padding(.horizontal, 8)
                }
                List(browser.entries, id: \.name) { entry in
                    Button { browser.select(entry) } label: {
                        Label(entry.name, systemImage: entry.isDirectory ? "folder" : "doc.text")
                            .lineLimit(1).frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                    }.buttonStyle(.plain)
                }.listStyle(.sidebar)
            }.frame(minWidth: 165, idealWidth: 230, maxWidth: 400)
            VStack(alignment: .leading, spacing: 0) {
                RemoteWebContent(view: browser.preview.webView)
                if !browser.pageStatus.isEmpty {
                    Text(browser.pageStatus).font(.caption).foregroundStyle(.secondary).padding(6)
                }
            }.frame(minWidth: 300, maxWidth: .infinity, maxHeight: .infinity)
        }
        .onChange(of: SettingsModel.shared.readingLook) { browser.preview.applyReadingLook() }
        .onChange(of: SettingsModel.shared.textSize) {
            browser.preview.webView.pageZoom = MarkdownWebView.clampedZoom(TextSizeSetting.currentZoom)
        }
    }

    private var themesButton: some View {
        Button { showsThemes.toggle() } label: { Image(systemName: "textformat.size") }
            .accessibilityLabel(L("Themes & Settings"))
            .help(L("Text size, appearance, and themes"))
            .popover(isPresented: $showsThemes) {
                ThemesPopoverView(
                    decreaseTextSize: { browser.preview.stepZoom(increasing: false) },
                    increaseTextSize: { browser.preview.stepZoom(increasing: true) },
                    currentZoom: { browser.preview.webView.pageZoom },
                    openCustomize: {
                        showsThemes = false
                        guard let window = browser.preview.webView.window else { return }
                        DispatchQueue.main.async { CustomizeThemeSheet.present(on: window) }
                    }
                )
            }
    }
}

private struct RemoteWebContent: NSViewRepresentable {
    let view: WKWebView
    func makeNSView(context: Context) -> WKWebView { view }
    func updateNSView(_ nsView: WKWebView, context: Context) {}
}
