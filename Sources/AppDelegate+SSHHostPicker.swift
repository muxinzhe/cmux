import AppKit
import CmuxRemoteTuiLink
import CmuxFoundation
import Foundation

@MainActor
private final class NewWorkspacePickerMenuTargetBox: NSObject {
    let tabManager: TabManager
    weak var preferredWindow: NSWindow?
    let destination: String?

    init(tabManager: TabManager, preferredWindow: NSWindow?, destination: String? = nil) {
        self.tabManager = tabManager
        self.preferredWindow = preferredWindow
        self.destination = destination
    }
}

@MainActor
extension AppDelegate {
    @discardableResult
    func showNewWorkspacePickerMenu(
        anchorView: NSView?,
        at location: NSPoint? = nil,
        preferredWindow: NSWindow? = nil,
        tabManager: TabManager? = nil
    ) -> Bool {
        let targetWindow = preferredWindow ?? anchorView?.window ?? shortcutRoutingActiveWindow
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
            return false
        }

        let menu = makeNewWorkspacePickerMenu(
            tabManager: resolvedTabManager,
            preferredWindow: targetWindow
        )

        if let anchorView, anchorView.window != nil {
            let popUpPoint = location ?? NSPoint(x: 0, y: anchorView.bounds.maxY + 2)
            menu.popUp(positioning: nil, at: popUpPoint, in: anchorView)
            return true
        }
        if let contentView = targetWindow?.contentView {
            let popUpPoint = location ?? NSPoint(x: 12, y: contentView.bounds.maxY - 12)
            menu.popUp(positioning: nil, at: popUpPoint, in: contentView)
            return true
        }
        menu.popUp(positioning: nil, at: NSEvent.mouseLocation, in: nil)
        return true
    }

    func makeNewWorkspacePickerMenu(
        tabManager: TabManager,
        preferredWindow: NSWindow?
    ) -> NSMenu {
        let menu = NSMenu()

        let localItem = NSMenuItem(
            title: String(
                localized: "menu.newWorkspace.local",
                defaultValue: "Local Workspace"
            ),
            action: #selector(performNewLocalWorkspacePickerItem(_:)),
            keyEquivalent: ""
        )
        localItem.target = self
        localItem.representedObject = NewWorkspacePickerMenuTargetBox(
            tabManager: tabManager,
            preferredWindow: preferredWindow
        )
        localItem.image = NSImage(systemSymbolName: "terminal", accessibilityDescription: nil)
        menu.addItem(localItem)

        if ManagedRemoteConnectionsPolicy.isEnabled {
            let discoveredHosts = SSHConfigHostDiscovery().discoverHosts()
            var seenDestinations = Set<String>()
            var sshItems: [(title: String, subtitle: String?, destination: String)] = []

            for entry in discoveredHosts {
                let key = entry.alias.lowercased()
                guard seenDestinations.insert(key).inserted else { continue }
                let summary = entry.displaySummary
                let subtitle = summary.caseInsensitiveCompare(entry.alias) == .orderedSame ? nil : summary
                sshItems.append((title: entry.alias, subtitle: subtitle, destination: entry.alias))
            }

            for workspace in tabManager.tabs {
                guard let remote = workspace.remoteConfiguration,
                      remote.transport == .ssh,
                      !workspace.isManagedCloudVMWorkspace else {
                    continue
                }
                let destination = remote.destination.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !destination.isEmpty else { continue }
                let key = destination.lowercased()
                guard seenDestinations.insert(key).inserted else { continue }
                sshItems.append((title: destination, subtitle: nil, destination: destination))
            }

            menu.addItem(.separator())
            menu.addItem(.sectionHeader(title: String(
                localized: "menu.newWorkspace.sshHostsHeader",
                defaultValue: "SSH Hosts"
            )))

            for host in sshItems {
                let item = NSMenuItem(
                    title: host.title,
                    action: #selector(performNewSSHHostWorkspacePickerItem(_:)),
                    keyEquivalent: ""
                )
                item.target = self
                item.representedObject = NewWorkspacePickerMenuTargetBox(
                    tabManager: tabManager,
                    preferredWindow: preferredWindow,
                    destination: host.destination
                )
                item.image = NSImage(systemSymbolName: "server.rack", accessibilityDescription: nil)
                if let subtitle = host.subtitle {
                    if #available(macOS 14.4, *) {
                        item.subtitle = subtitle
                    } else {
                        item.toolTip = subtitle
                    }
                }
                menu.addItem(item)
            }

            if !sshItems.isEmpty {
                menu.addItem(.separator())
            }

            let otherSSHItem = NSMenuItem(
                title: String(
                    localized: "menu.newWorkspace.otherSSHHost",
                    defaultValue: "Other SSH Host…"
                ),
                action: #selector(presentSSHHostPickerFromNewWorkspaceMenu(_:)),
                keyEquivalent: ""
            )
            otherSSHItem.target = self
            otherSSHItem.representedObject = NewWorkspacePickerMenuTargetBox(
                tabManager: tabManager,
                preferredWindow: preferredWindow
            )
            otherSSHItem.image = NSImage(systemSymbolName: "network", accessibilityDescription: nil)
            menu.addItem(otherSSHItem)
        }

        return menu
    }

    @objc private func performNewLocalWorkspacePickerItem(_ sender: NSMenuItem) {
        guard let box = sender.representedObject as? NewWorkspacePickerMenuTargetBox else {
            NSSound.beep()
            return
        }
        _ = performNewWorkspaceAction(
            tabManager: box.tabManager,
            debugSource: "titlebar.newWorkspace.local",
            skipConfiguredAction: true
        )
    }

    @objc private func performNewSSHHostWorkspacePickerItem(_ sender: NSMenuItem) {
        guard let box = sender.representedObject as? NewWorkspacePickerMenuTargetBox,
              let destination = box.destination else {
            NSSound.beep()
            return
        }
        guard box.tabManager.openPersistentSSHWorkspace(
            destination: destination,
            reuseExisting: false
        ) != nil else {
            NSSound.beep()
            return
        }
    }

    @objc private func presentSSHHostPickerFromNewWorkspaceMenu(_ sender: NSMenuItem) {
        guard let box = sender.representedObject as? NewWorkspacePickerMenuTargetBox else {
            presentSSHHostPicker()
            return
        }
        presentSSHHostPicker(
            preferredWindow: box.preferredWindow,
            tabManager: box.tabManager
        )
    }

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
