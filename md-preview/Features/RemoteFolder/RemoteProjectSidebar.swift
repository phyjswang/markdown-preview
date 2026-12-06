import AppKit
import WebKit

/// A read-only AppKit source list. Only the root and folders the reader
/// expands are listed over SSH. The local navigator's write menus and file
/// watchers are deliberately not installed here.
final class RemoteProjectSidebar: NSViewController, NSOutlineViewDataSource, NSOutlineViewDelegate {
    private final class Node: NSObject {
        let url: URL
        let name: String
        let directory: Bool
        let message: Bool
        var children: [Node] = []
        var revision = -1
        init(_ url: URL, _ name: String, directory: Bool = false, message: Bool = false) {
            self.url = url; self.name = name; self.directory = directory; self.message = message
        }
    }
    private let browser: RemoteReader
    private let root: Node
    private let outline = NSOutlineView()
    private let header = NSView()
    private let hiddenButton = NSButton()
    private static let hiddenFoldersChanged = Notification.Name("RemoteFolder.hiddenFoldersChanged")
    private var revision = 0
    private var loads: [URL: Task<Void, Never>] = [:]
    private var expanded: Set<URL> = []

    init(browser: RemoteReader) {
        self.browser = browser
        root = Node(browser.folder.origin, browser.location, directory: true)
        super.init(nibName: nil, bundle: nil)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func loadView() {
        view = NSView()
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        outline.headerView = nil
        outline.style = .sourceList
        outline.indentationPerLevel = 14
        outline.refusesFirstResponder = true
        outline.dataSource = self
        outline.delegate = self
        outline.target = self
        outline.action = #selector(clicked(_:))
        let column = NSTableColumn(identifier: .init("RemoteFile"))
        column.isEditable = false
        outline.addTableColumn(column)
        outline.outlineTableColumn = column
        scroll.documentView = outline
        scroll.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(scroll)
        NSLayoutConstraint.activate([scroll.leadingAnchor.constraint(equalTo: view.leadingAnchor),
                                     scroll.trailingAnchor.constraint(equalTo: view.trailingAnchor),
                                     scroll.bottomAnchor.constraint(equalTo: view.bottomAnchor)])
        let title = NSTextField(labelWithString: browser.location)
        title.lineBreakMode = .byTruncatingMiddle
        title.toolTip = browser.location
        title.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        title.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let refresh = NSButton(image: NSImage(systemSymbolName: "arrow.clockwise", accessibilityDescription: L("Refresh")) ?? NSImage(),
                               target: self, action: #selector(refreshListing))
        refresh.isBordered = false
        refresh.toolTip = L("Refresh")
        hiddenButton.setButtonType(.toggle)
        hiddenButton.imagePosition = .imageOnly
        hiddenButton.isBordered = false
        hiddenButton.toolTip = L("Show Hidden Folders")
        hiddenButton.setAccessibilityLabel(L("Show Hidden Folders"))
        hiddenButton.target = self
        hiddenButton.action = #selector(toggleHiddenFolders)
        updateHiddenButton()
        NotificationCenter.default.addObserver(self, selector: #selector(hiddenFoldersDidChange),
                                               name: Self.hiddenFoldersChanged, object: nil)
        let row = NSStackView(views: [title, hiddenButton, refresh])
        row.distribution = .fill
        row.edgeInsets = .init(top: 0, left: 8, bottom: 0, right: 6)
        let capsule = ProjectNavigatorFilterBar.capsule(around: row)
        header.addSubview(capsule)
        NSLayoutConstraint.activate([capsule.topAnchor.constraint(equalTo: header.topAnchor, constant: 4),
                                     capsule.bottomAnchor.constraint(equalTo: header.bottomAnchor, constant: -6),
                                     capsule.leadingAnchor.constraint(equalTo: header.leadingAnchor, constant: 10),
                                     capsule.trailingAnchor.constraint(equalTo: header.trailingAnchor, constant: -10)])
        if #available(macOS 26.1, *) {
            scroll.topAnchor.constraint(equalTo: view.topAnchor).isActive = true
        } else {
            header.translatesAutoresizingMaskIntoConstraints = false
            view.addSubview(header)
            NSLayoutConstraint.activate([header.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),
                                         header.leadingAnchor.constraint(equalTo: view.leadingAnchor),
                                         header.trailingAnchor.constraint(equalTo: view.trailingAnchor),
                                         scroll.topAnchor.constraint(equalTo: header.bottomAnchor)])
        }
    }

    func install(on item: NSSplitViewItem) {
        loadViewIfNeeded()
        if #available(macOS 26.1, *) {
            item.addTopAlignedAccessoryViewController(MainSplitViewController.makeSoftEdgeAccessory(for: header))
        }
        list(root)
    }

    func cancel() {
        loads.values.forEach { $0.cancel() }
        loads.removeAll()
    }

    private func updateHiddenButton() {
        let show = UserDefaults.standard.bool(forKey: RemoteFolder.hiddenFoldersKey)
        hiddenButton.state = show ? .on : .off
        hiddenButton.image = NSImage(systemSymbolName: show ? "eye" : "eye.slash", accessibilityDescription: nil)
    }

    @objc private func toggleHiddenFolders() {
        UserDefaults.standard.set(hiddenButton.state == .on, forKey: RemoteFolder.hiddenFoldersKey)
        NotificationCenter.default.post(name: Self.hiddenFoldersChanged, object: nil)
    }

    @objc private func hiddenFoldersDidChange() {
        updateHiddenButton()
        reloadTree()
    }

    private func reloadTree() {
        cancel()
        revision += 1
        list(root)
    }

    @objc private func refreshListing() {
        reloadTree()
        browser.preview.refresh()
    }

    private func list(_ node: Node) {
        guard node.revision != revision else { return }
        node.revision = revision
        if node.children.isEmpty {
            node.children = [Node(node.url, L("Loading…"), message: true)]
        }
        let parent = node === root ? nil : node
        loads[node.url] = Task { [weak self] in
            guard let self else { return }
            do {
                let entries = try await browser.folder.list(node.url)
                try Task.checkCancellation()
                let old = Dictionary(node.children.filter { !$0.message }.map { ($0.url, $0) }, uniquingKeysWith: { first, _ in first })
                node.children = entries.map { entry in
                    let url = node.url.appending(component: entry.name, directoryHint: entry.isDirectory ? .isDirectory : .notDirectory)
                    return old[url] ?? Node(url, entry.name, directory: entry.isDirectory)
                }
                if entries.isEmpty { node.children = [Node(node.url, L("No Markdown files or folders."), message: true)] }
            } catch {
                guard !Task.isCancelled else { return }
                node.children = [Node(node.url, error.localizedDescription, message: true)]
                node.revision = -1 // collapsing and expanding retries this directory
            }
            loads[node.url] = nil
            outline.reloadItem(parent, reloadChildren: true)
            for child in node.children where (node === root || outline.isItemExpanded(node)) && child.directory && expanded.contains(child.url) {
                outline.expandItem(child)
                list(child)
            }
            selectVisible(browser.preview.webView.url)
        }
        if parent == nil && node.children.first?.message == true { outline.reloadData() }
    }

    func selectVisible(_ url: URL?) {
        guard let url else { return }
        for row in 0..<outline.numberOfRows {
            guard let node = outline.item(atRow: row) as? Node, !node.message, !node.directory,
                  node.url.path == url.path else { continue }
            outline.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
            return
        }
        outline.deselectAll(nil)
    }

    @objc private func clicked(_ sender: NSOutlineView) {
        guard sender.clickedRow >= 0, let node = sender.item(atRow: sender.clickedRow) as? Node, !node.message else { return }
        if node.directory {
            if sender.isItemExpanded(node) { sender.collapseItem(node) } else { sender.expandItem(node) }
        } else { browser.preview.open(node.url) }
    }
    func outlineView(_ outlineView: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int { ((item as? Node) ?? root).children.count }
    func outlineView(_ outlineView: NSOutlineView, child index: Int, ofItem item: Any?) -> Any { ((item as? Node) ?? root).children[index] }
    func outlineView(_ outlineView: NSOutlineView, isItemExpandable item: Any) -> Bool { (item as? Node)?.directory == true }
    func outlineView(_ outlineView: NSOutlineView, shouldSelectItem item: Any) -> Bool { (item as? Node)?.message == false }
    func outlineViewItemWillExpand(_ notification: Notification) {
        guard let node = notification.userInfo?["NSObject"] as? Node else { return }
        expanded.insert(node.url)
        list(node)
    }
    func outlineViewItemDidCollapse(_ notification: Notification) {
        if let node = notification.userInfo?["NSObject"] as? Node { expanded.remove(node.url) }
    }
    func outlineView(_ outlineView: NSOutlineView, viewFor tableColumn: NSTableColumn?, item: Any) -> NSView? {
        guard let node = item as? Node else { return nil }
        let id = NSUserInterfaceItemIdentifier("RemoteRow")
        let cell = (outlineView.makeView(withIdentifier: id, owner: self) as? NSTableCellView) ?? {
            let cell = NSTableCellView(); cell.identifier = id
            let icon = NSImageView(), label = NSTextField(labelWithString: "")
            label.lineBreakMode = .byTruncatingMiddle
            let row = NSStackView(views: [icon, label]); row.spacing = 6
            row.translatesAutoresizingMaskIntoConstraints = false
            cell.addSubview(row); cell.textField = label; cell.imageView = icon
            NSLayoutConstraint.activate([row.leadingAnchor.constraint(equalTo: cell.leadingAnchor), row.trailingAnchor.constraint(equalTo: cell.trailingAnchor),
                                         row.centerYAnchor.constraint(equalTo: cell.centerYAnchor), icon.widthAnchor.constraint(equalToConstant: 16)])
            return cell
        }()
        cell.textField?.stringValue = node.name
        cell.textField?.textColor = node.message ? .secondaryLabelColor : .labelColor
        cell.imageView?.image = node.message ? nil : NSImage(systemSymbolName: node.directory ? "folder" : "doc.text", accessibilityDescription: nil)
        cell.imageView?.isHidden = node.message
        cell.toolTip = node.name
        return cell
    }
}
