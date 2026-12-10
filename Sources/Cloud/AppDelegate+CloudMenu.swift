import AppKit
import CmuxCloud
import Foundation

extension AppDelegate {
    @MainActor
    func cloudMenuContext(model: CloudMenuModel? = nil) -> CloudMenuContext {
        _ = model
        return CloudMenuContext(account: .unavailable)
    }

    @MainActor
    func cloudMenuActions(model: CloudMenuModel? = nil, fromStatusItem: Bool) -> CloudMenuActions {
        _ = (model, fromStatusItem)
        let machine = CloudMachineMenuVerbs(
            openShell: { _ in },
            newWorkspace: { _ in },
            openDesktop: { _ in },
            runCommand: { _, _ in },
            promptRename: { _ in },
            copyToPasteboard: { _ in },
            confirmDelete: { _ in },
            promptUpgrade: {},
            fork: { _ in }
        )
        return CloudMenuActions(
            signIn: {},
            signOut: {},
            selectTeam: { _ in },
            newWorkspace: {},
            newMachine: {},
            showMachines: {},
            openDashboard: {},
            showDiagnostics: {},
            upgrade: {},
            retry: {},
            machine: machine
        )
    }

    @MainActor
    @discardableResult
    func revealCloudMachinesSidebar(preferredWindow: NSWindow?) -> Bool {
        _ = preferredWindow
        return false
    }
}
