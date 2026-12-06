import AppKit
import WebKit
import SwiftUI

extension RemoteFolderWindow: NSToolbarDelegate {
    func attachReaderToolbar(to window: NSWindow) {
        let toolbar = NSToolbar(identifier: "RemoteReader-\(UUID().uuidString)")
        toolbar.delegate = self
        toolbar.displayMode = .iconOnly
        window.toolbarStyle = .automatic
        window.toolbar = toolbar
    }

    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] { ReaderWindowChrome.toolbarItems }
    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] { ReaderWindowChrome.toolbarItems }

    func toolbar(_ toolbar: NSToolbar, itemForItemIdentifier id: NSToolbarItem.Identifier,
                 willBeInsertedIntoToolbar flag: Bool) -> NSToolbarItem? {
        switch id {
        case .themesAndSettings:
            return ReaderWindowChrome.themesItem(target: self, action: #selector(showThemes(_:)))
        case .navigation:
            let group = NSToolbarItemGroup(itemIdentifier: id,
                                           images: [symbol("chevron.backward", "Back"), symbol("chevron.forward", "Forward")],
                                           selectionMode: .momentary, labels: nil, target: self, action: #selector(navigate(_:)))
            group.controlRepresentation = .expanded
            group.label = L("Navigation")
            group.isNavigational = true
            group.autovalidates = false
            group.subitems[0].toolTip = L("Back")
            group.subitems[1].toolTip = L("Forward")
            navigationItem = group
            updateNavigation()
            return group
        case .sidebarMode:
            let group = NSToolbarItemGroup(itemIdentifier: id,
                                           images: [symbol("list.bullet.indent", "Table of Contents"), symbol("folder", "Project Navigator")],
                                           selectionMode: .selectOne, labels: [L("Table of Contents"), L("Project Navigator")],
                                           target: nil, action: nil)
            group.label = L("Sidebar Mode")
            group.controlRepresentation = .expanded
            group.setSelected(true, at: 1)
            group.autovalidates = false
            group.isEnabled = false
            return group
        // Preserve the visual slots without targets or actions. These must
        // never resolve through the responder chain to another open document.
        case .openActions: return unavailable(id, "Open", "arrow.up.forward.app")
        case .inspector: return unavailable(id, "Inspector", "info")
        case .share: return unavailable(id, "Share", "square.and.arrow.up")
        case .editDocument: return unavailable(id, "Edit", "highlighter")
        case .search: return unavailable(id, "Search", "magnifyingglass")
        default: return nil // AppKit supplies the tracking separator, toggle and spacers.
        }
    }

    private func symbol(_ name: String, _ label: String) -> NSImage {
        NSImage(systemSymbolName: name, accessibilityDescription: L(label)) ?? NSImage()
    }
    private func unavailable(_ id: NSToolbarItem.Identifier, _ label: String, _ image: String) -> NSToolbarItem {
        let item = NSToolbarItem(itemIdentifier: id)
        item.label = L(label)
        item.image = symbol(image, label)
        item.isBordered = true
        item.autovalidates = false
        item.isEnabled = false
        return item
    }

    func updateNavigation() {
        guard let group = navigationItem else { return }
        group.subitems.first?.isEnabled = browser.preview.webView.canGoBack
        group.subitems.last?.isEnabled = browser.preview.webView.canGoForward
        if let segments = group.view as? NSSegmentedControl {
            segments.setEnabled(browser.preview.webView.canGoBack, forSegment: 0)
            segments.setEnabled(browser.preview.webView.canGoForward, forSegment: 1)
        }
    }
    @objc private func navigate(_ sender: NSToolbarItemGroup) {
        let web = browser.preview.webView
        switch sender.selectedIndex {
        case 0 where web.canGoBack: web.goBack()
        case 1 where web.canGoForward: web.goForward()
        default: break
        }
    }

    @objc private func showThemes(_ sender: NSButton) {
        if let themesPopover, themesPopover.isShown { themesPopover.close(); return }
        let host = NSHostingController(rootView: ThemesPopoverView(
            decreaseTextSize: { [weak self] in self?.browser.preview.stepZoom(increasing: false) },
            increaseTextSize: { [weak self] in self?.browser.preview.stepZoom(increasing: true) },
            currentZoom: { [weak self] in self?.browser.preview.webView.pageZoom ?? 1 },
            openCustomize: { [weak self] in
                self?.themesPopover?.close()
                guard let window = self?.window else { return }
                DispatchQueue.main.async { CustomizeThemeSheet.present(on: window) }
            }))
        host.sizingOptions = .preferredContentSize
        let popover = NSPopover()
        popover.behavior = .transient
        popover.contentViewController = host
        themesPopover = popover
        popover.show(relativeTo: sender.bounds, of: sender, preferredEdge: .maxY)
    }
}
