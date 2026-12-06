import AppKit

/// Presentation shared by local documents and the read-only SSH browser.
enum ReaderWindowChrome {
    static let minimumSidebarWidth: CGFloat = 230

    static func sidebar(for controller: NSViewController) -> NSSplitViewItem {
        let item = NSSplitViewItem(sidebarWithViewController: controller)
        item.minimumThickness = minimumSidebarWidth
        item.maximumThickness = 400
        item.canCollapse = true
        item.canCollapseFromWindowResize = false
        item.allowsFullHeightLayout = true
        // Resizing the window stretches the page, not the sidebar.
        item.holdingPriority = NSLayoutConstraint.Priority(260)
        return item
    }

    static func applyBackground(to window: NSWindow) {
        window.backgroundColor = NSColor(name: nil) { appearance in
            let isDark = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            return ThemeColorsSetting.current.color(
                .windowBackground, isDark ? .dark : .light
            ) ?? (isDark ? ThemeColorsSetting.defaultColor(.windowBackground, .dark) : .windowBackgroundColor)
        }
        // Preserve native titlebar backing so WebKit can supply the scroll
        // edge on macOS 26+. Earlier systems also use native window chrome.
        window.titlebarSeparatorStyle = .automatic
        window.titlebarAppearsTransparent = false
        if #available(macOS 26.0, *) {
            if #unavailable(macOS 27.0) {
                window.titlebarAppearsTransparent = true
            }
        }
    }

    static var toolbarItems: [NSToolbarItem.Identifier] {
        // Inside the sidebar's titlebar area: the pane picker at the leading
        // edge, the show/hide toggle at the trailing edge next to the
        // separator. The tracking separator is available on every supported
        // macOS version and keeps these controls above the sidebar.
        // The toggle is the system item: AppKit lays it out correctly when
        // the sidebar section collapses, and it reaches
        // MainSplitViewController.toggleSidebar(_:) through the responder
        // chain.
        let leading: [NSToolbarItem.Identifier] = [
            .sidebarMode, .flexibleSpace, .toggleSidebar, .sidebarTrackingSeparator
        ]
        let identifiers: [NSToolbarItem.Identifier] = leading + [
            .navigation,
            .flexibleSpace,
            .openActions,
            .space,
            .themesAndSettings,
            .space,
            .inspector,
            .share,
            .editDocument,
            .search
        ]
        if #unavailable(macOS 26.0) {
            return identifiers.filter { $0 != .space }
        }
        return identifiers
    }

    static func themesItem(target: AnyObject, action: Selector) -> NSToolbarItem {
        let item = NSToolbarItem(itemIdentifier: .themesAndSettings)
        let label = NSLocalizedString("Themes & Settings",
                                      comment: "Themes & Settings toolbar item label")
        let image = NSImage(systemSymbolName: "textformat.size",
                            accessibilityDescription: label) ?? NSImage()
        let button = NSButton(image: image, target: target,
                              action: action)
        button.setButtonType(.momentaryPushIn)
        button.isBordered = true
        button.toolTip = NSLocalizedString("Text size, appearance, and themes",
                                           comment: "Themes & Settings toolbar item tooltip")
        item.view = button
        item.label = label
        item.paletteLabel = label
        item.toolTip = button.toolTip
        return item
    }
}
