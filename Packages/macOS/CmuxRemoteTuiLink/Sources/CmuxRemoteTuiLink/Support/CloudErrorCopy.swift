import AppKit

/// Shared action for SwiftUI errors, outline rows, AppKit overlays and alert bodies.
@MainActor
public enum CloudErrorCopy: Sendable {
    public static var title: String { String(localized: "machines.pending.copyError", defaultValue: "Copy Error") }

    public static func copy(_ text: String, pasteboard: NSPasteboard = .general) {
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
    }

    public static func menu(_ text: String, pasteboard: NSPasteboard = .general) -> NSMenu {
        let menu = NSMenu()
        menu.addItem(CopyActionMenuItem(title: title) { copy(text, pasteboard: pasteboard) })
        return menu
    }

    public static func install(in alert: NSAlert, text: String) {
        alert.layout()
        guard let root = alert.window.contentView else { return }
        install(in: root, text: text)
    }

    private static func install(in view: NSView, text: String) {
        view.menu = menu(text)
        for child in view.subviews { install(in: child, text: text) }
    }
}

@MainActor
private final class CopyActionMenuItem: NSMenuItem {
    private let handler: @MainActor () -> Void

    init(title: String, handler: @escaping @MainActor () -> Void) {
        self.handler = handler
        super.init(title: title, action: #selector(invokeAction), keyEquivalent: "")
        target = self
    }

    @available(*, unavailable)
    required init(coder: NSCoder) { fatalError() }

    @objc private func invokeAction() {
        handler()
    }
}
