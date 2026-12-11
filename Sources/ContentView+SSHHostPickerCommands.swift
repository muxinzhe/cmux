import AppKit
import CmuxRemoteTuiLink
import CmuxCommandPalette
import Foundation

extension ContentView {
    func appendSSHHostPickerCommandContributions(
        to contributions: inout [CommandPaletteCommandContribution]
    ) {
        guard ManagedRemoteConnectionsPolicy.isEnabled else { return }
        contributions.append(
            CommandPaletteCommandContribution(
                commandId: "palette.ssh.connectHost",
                title: { _ in
                    String(
                        localized: "command.ssh.connectHost.title",
                        defaultValue: "SSH: Connect to Host…"
                    )
                },
                subtitle: { _ in
                    String(
                        localized: "command.ssh.connectHost.subtitle",
                        defaultValue: "Choose a host from ~/.ssh/config (persistent cmuxd daemon)"
                    )
                },
                keywords: ["ssh", "remote", "host", "connect", "server", "daemon", "cmuxd", "config"]
            )
        )
    }

    func registerSSHHostPickerCommandHandlers(_ registry: inout CommandPaletteHandlerRegistry) {
        registry.register(commandId: "palette.ssh.connectHost") {
            AppDelegate.shared?.presentSSHHostPicker(
                preferredWindow: observedWindow,
                tabManager: tabManager
            )
        }
    }
}
