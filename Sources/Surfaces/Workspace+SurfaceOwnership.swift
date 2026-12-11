import CmuxSSHClipboardTrust
import AppKit
import Bonsplit
import CmuxSurfaceCatalogModel
import CryptoKit
import Foundation

extension Workspace {
    static func liveWorkspace(id: UUID) -> Workspace? {
        AppDelegate.shared?.tabManagerFor(tabId: id)?.tabs.first { $0.id == id }
    }

    nonisolated static func sshEndpointIdentityDigest(
        destination: String,
        port: Int?,
        identityFile: String?
    ) -> String {
        let raw = "\(destination.trimmingCharacters(in: .whitespacesAndNewlines))|\(port.map(String.init) ?? "")|\(identityFile ?? "")"
        return SHA256.hash(data: Data(raw.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    /// The configured SSH identity for this workspace, when present.
    var configuredSSHClipboardMachine: SurfaceMachineID? {
        guard let configuration = remoteConfiguration,
              configuration.transport == .ssh else { return nil }
        return .ssh(Self.sshEndpointIdentityDigest(
            destination: configuration.destination,
            port: configuration.port,
            identityFile: configuration.identityFile
        ))
    }

    var surfaceOwnershipPolicy: SurfaceOwnershipPolicy {
        SurfaceOwnershipPolicy(cloudMachine: cloudVMBinding.map { SurfaceMachineID(rawValue: $0.vmID) } ?? cloudVMID.map(SurfaceMachineID.cloud))
    }

    /// A pane's projection or remote transport owns its machine, never its title
    /// or merely the workspace it happens to be displayed in.
    func machineOwningSurface(_ panelID: UUID, catalog: SurfaceCatalog? = nil) -> SurfaceMachineID? {
        let catalog = catalog ?? SurfaceCatalog.shared
        guard panels[panelID] != nil else { return nil }
        if let machine = catalog.machineOwningPanel(panelID), !machine.isLocal { return machine }
        if let resource = (panels[panelID] as? DeferredBrowserPanel)?.sessionPanelSnapshot.browser?.cloudResource { return resource.machine }
        if activeRemoteTerminalSurfaceIds.contains(panelID),
           let machine = remoteConfiguration?.managedCloudVMID {
            return .cloud(machine)
        }
        return panels[panelID]?.transferredSurfaceMachine ?? .local
    }

    /// Returns the machine identity for a terminal surface, including a pane
    /// owned by a nested remote-tmux window mirror.
    func sshClipboardMachine(
        for panelID: UUID,
        ownership: SSHClipboardWriteSurfaceOwnershipIndex
    ) -> SurfaceMachineID? {
        // A local catalog projection can be a placeholder while a transferred
        // SSH surface is still being restored. Keep it as a final fallback,
        // but let the live session, mirror host, or transfer ownership resolve
        // the actual remote machine first.
        let catalogMachine = ownership.machine(for: panelID)
        if let machine = catalogMachine, !machine.isLocal {
            return machine
        }

        guard let panel = panels[panelID] else { return nil }
        if let terminal = panel as? TerminalPanel,
           terminal.surface.ioMode == .manualMirror {
            // An unprojected generic/device mirror cannot borrow the SSH
            // identity of the workspace it happens to be displayed in.
            return panel.transferredSurfaceMachine
        }
        if let resource = (panel as? DeferredBrowserPanel)?.sessionPanelSnapshot.browser?.cloudResource {
            return resource.machine
        }
        if activeRemoteTerminalSurfaceIds.contains(panelID),
           let machine = remoteConfiguration?.managedCloudVMID {
            return .cloud(machine)
        }
        return panel.transferredSurfaceMachine ?? catalogMachine ?? .local
    }

    /// Reconciles every live terminal surface owned by `machine` from the
    /// injected trust store, including panes outside `Workspace.panels`.
    @MainActor
    func applySSHClipboardWritePermission(
        for machine: SurfaceMachineID,
        ownership: SSHClipboardWriteSurfaceOwnershipIndex
    ) {
        let allowed = sshClipboardWriteTrustStore.allowsRemoteClipboardWrites(for: machine)
        for panel in panels.values.compactMap({ $0 as? TerminalPanel })
        where sshClipboardMachine(for: panel.id, ownership: ownership) == machine {
            panel.surface.setAllowsRemoteClipboardWrites(allowed)
        }
    }

    func surfaceDropRejection(
        _ transfer: PaneDragTransfer,
        source: PaneTransferSourceResolver.Source
    ) -> SurfaceTransferRejection? {
        guard surfaceOwnershipPolicy.cloudMachine != nil else { return nil }
        switch source {
        case .surfaceResources(let group):
            return SurfaceCatalog.shared.ownershipRejection(for: group.resources, policy: surfaceOwnershipPolicy)
        case .surface:
            guard transfer.isFromCurrentProcess else { return surfaceOwnershipPolicy.rejection(for: nil) }
            // A surface already in this workspace crosses no machine boundary when
            // it is reordered or split within it. Rejecting it here put the Cloud
            // drop gate over the workspace's own tab strips and blocked tab drags.
            if panelIdFromSurfaceId(TabID(uuid: transfer.tabId)) != nil { return nil }
            guard let app = AppDelegate.shared else { return surfaceOwnershipPolicy.rejection(for: nil) }
            return app.ownershipRejection(forBonsplitTab: transfer.tabId, policy: surfaceOwnershipPolicy)
        case .filePreview, .rightSidebarTool:
            return surfaceOwnershipPolicy.rejection(for: .local)
        case .workspaceMerge:
            // `canMergeWorkspace` checks every tab's machine; a refused merge stays quiet.
            return nil
        }
    }

    func surfaceDropRejection(_ transfer: TabDragTransfer) -> SurfaceTransferRejection? {
        let paneTransfer = PaneDragTransfer(tabDragTransfer: transfer)
        guard let source = PaneTransferSourceResolver().source(for: paneTransfer) else {
            return surfaceOwnershipPolicy.rejection(for: nil)
        }
        return surfaceDropRejection(paneTransfer, source: source)
    }

    func acceptsSurface(from source: Workspace, panelID: UUID) -> Bool {
        !isRetiredFromOwningTabManager
            && surfaceOwnershipPolicy.rejection(for: source.machineOwningSurface(panelID),
                                                kind: AppDelegate.shared?.surfaceResourceKind(for: source.panels[panelID])) == nil
    }

    func acceptsDetachedSurface(_ transfer: DetachedSurfaceTransfer) -> Bool {
        // A failed transfer must be able to restore the exact source, including
        // pre-existing mixed workspaces created before ownership was enforced.
        if transfer.origin == .workspace(id) { return true }
        let machine = transfer.surfaceMachine
            ?? SurfaceCatalog.shared.machineOwningPanel(transfer.panelId)
            ?? transfer.remoteRelayNamespaceConfiguration?.managedCloudVMID.map(SurfaceMachineID.cloud)
            ?? transfer.remoteCleanupConfiguration?.managedCloudVMID.map(SurfaceMachineID.cloud)
            ?? .local
        return surfaceOwnershipPolicy.rejection(for: machine, kind: AppDelegate.shared?.surfaceResourceKind(for: transfer.panel)) == nil
    }
}
