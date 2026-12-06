import AppKit

/// NSAlert measures the accessory's fitting size; setting just its frame
/// lets the two initially empty text fields collapse to their bezel width.
final class RemoteFolderPrompt {
    let alert = NSAlert()
    let host = NSTextField()
    let path = NSTextField()

    init() {
        alert.messageText = L("Open Remote Folder…")
        alert.informativeText = L("Enter an SSH host and a folder to browse read-only. The host must already be trusted and accept key authentication without a prompt.")
        let form = NSStackView()
        form.orientation = .vertical
        form.alignment = .leading
        form.spacing = 4
        form.widthAnchor.constraint(equalToConstant: 328).isActive = true
        func addField(_ field: NSTextField, label: String, example: String) {
            let caption = NSTextField(labelWithString: label)
            caption.font = .preferredFont(forTextStyle: .subheadline)
            form.addArrangedSubview(caption)
            form.addArrangedSubview(field)
            field.widthAnchor.constraint(equalTo: form.widthAnchor).isActive = true
            field.placeholderString = example
            field.setAccessibilityLabel(label)
        }
        addField(host, label: L("SSH host or user@host"), example: "user@server")
        form.setCustomSpacing(10, after: host)
        addField(path, label: L("Remote folder (default: home)"), example: "~/projects/docs")
        form.setFrameSize(form.fittingSize)
        alert.accessoryView = form
        alert.addButton(withTitle: L("Open"))
        alert.addButton(withTitle: L("Cancel"))
        alert.window.initialFirstResponder = host
        host.nextKeyView = path
    }
}
