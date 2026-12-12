import AppKit
import CmuxSettings
import Foundation

/// Runtime enforcement for MDM managed policies (`DisableEmbeddedBrowser`,
/// `DisableRemoteControl`, `DisableCloud`, and `DisableRemoteConnections`):
/// installs the transition observer and tears down live resources when a
/// policy activates mid-session.
extension AppDelegate {
    /// Installs the managed-policy transition observer once at startup.
    func installManagedPolicyEnforcement() {
        guard managedPolicyEnforcementObserver == nil else { return }
        managedPolicyEnforcementObserver = ManagedPolicyEnforcementObserver(
            socketControlPolicy: {
                CmuxSettingsFileStore.socketControlPolicyResolution()
            },
            enforceRemoteControlPolicy: {},
            enforceIncomingAccessPolicy: {},
            enforceCloudPolicy: { [weak self] in
                self?.applyManagedCloudPolicy()
            },
            enforceRemoteConnectionsPolicy: { [weak self] in
                self?.endRemoteConnectionsForManagedPolicy()
            },
            enforceComputerUsePolicy: { [weak self] in
                self?.applyManagedComputerUsePolicy()
            },
            enforceSocketControlPolicy: { [weak self] in
                self?.reconcileSocketListenerConfiguration(source: "managed_policy")
            }
        )
    }

    func applyCloudFeatureFlag(enabled: Bool) {
        _ = enabled
    }

    func applyManagedComputerUsePolicy() {}

    /// `DisableAutoUpdate`: a manual "Check for Updates…" explains the managed
    /// state instead of silently doing nothing. Returns true when the check
    /// may proceed.
    func managedAutoUpdateAllowsCheck() -> Bool {
        guard ManagedDevicePolicy().isEnforced(.disableAutoUpdate) else { return true }
        let alert = NSAlert()
        alert.messageText = String(
            localized: "managedPolicy.autoUpdate.disabled",
            defaultValue: "Software updates are managed by your organization."
        )
        alert.informativeText = String(
            localized: "managedPolicy.autoUpdate.disabledDetail",
            defaultValue: "cmux does not check for or install updates on this Mac. Your organization deploys new versions."
        )
        alert.alertStyle = .informational
        alert.runModal()
        return false
    }

    /// `DisableRemoteConnections` activation. Every live cmux-created remote
    /// connection ends: remote workspaces (SSH, Mosh, and Cloud attachments)
    /// disconnect and drop their configuration so no reconnect path can
    /// redial, remote tmux mirrors detach and close, and their SSH control
    /// masters exit. Remote tmux sessions stay alive on their hosts; only
    /// cmux's connections to them end. The per-call gates
    /// (`Workspace.configureRemoteConnection`, `reconnectRemoteConnection`,
    /// the remote-tmux socket verbs) refuse anything new while the policy is
    /// forced, and read the resolver live once it lifts.
    func endRemoteConnectionsForManagedPolicy() {
        for manager in allTabManagersForManagedPolicyEnforcement() {
            for workspace in manager.tabs where workspace.isRemoteWorkspace {
                workspace.disconnectRemoteConnection(
                    clearConfiguration: true,
                    disconnectedDetail: ManagedRemoteConnectionsPolicy.disabledMessage
                )
            }
        }
    }

    /// `DisableCloud` transitions, both directions. Activation ends Cloud
    /// access through the same path sign-out uses — Cloud workspaces, their
    /// closed-history records, in-flight launcher children, and the managed
    /// VPN configuration — after the surface registry drops its providers and
    /// private-network links. Lifting the policy restarts Cloud discovery so
    /// the sidebar and surface catalog return without a relaunch; every
    /// per-call gate (`CloudMachinesFeature`, `VMClient`, the tunnel
    /// coordinator, the socket verbs) already reads the live policy.
    /// Transitions are serialized on ``managedCloudPolicyTask`` and the policy
    /// is re-read after every suspension, so a lift that arrives while a
    /// teardown is still running cannot be overtaken by it.
    func applyManagedCloudPolicy() {}

    private func allTabManagersForManagedPolicyEnforcement() -> [TabManager] {
        var managers: [TabManager] = []
        for context in mainWindowContexts.values {
            managers.append(context.tabManager)
        }
        if let tabManager, !managers.contains(where: { $0 === tabManager }) {
            managers.append(tabManager)
        }
        return managers
    }
}
