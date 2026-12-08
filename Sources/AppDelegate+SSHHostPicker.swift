import AppKit
import CmuxCloud
import Foundation

@MainActor
extension AppDelegate {
    func presentSSHHostPicker(
        preferredWindow: NSWindow? = nil,
        tabManager: TabManager? = nil
    ) {
        guard ManagedRemoteConnectionsPolicy.isEnabled else {
            NSSound.beep()
            return
        }
        let targetWindow = preferredWindow ?? shortcutRoutingActiveWindow
        let resolvedTabManager: TabManager? = {
            if let tabManager { return tabManager }
            if let targetWindow,
               let context = mainWindowContexts.values.first(where: { resolvedWindow(for: $0) === targetWindow }) {
                return context.tabManager
            }
            return mainWindowContexts.values.first?.tabManager
        }()
        guard let resolvedTabManager else {
            NSSound.beep()
            return
        }
        sshHostPickerWindowController.present(on: targetWindow, tabManager: resolvedTabManager)
    }

    @objc func presentSSHHostPickerMenuItem(_ sender: NSMenuItem) {
        if let windowUUID = sender.representedObject as? NSUUID,
           let context = mainWindowContexts.values.first(where: { $0.windowId == (windowUUID as UUID) }) {
            presentSSHHostPicker(
                preferredWindow: resolvedWindow(for: context),
                tabManager: context.tabManager
            )
            return
        }
        presentSSHHostPicker()
    }
}
