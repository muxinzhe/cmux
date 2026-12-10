import Bonsplit
import CmuxCloud
import CmuxWorkspaces
import Foundation

@MainActor
final class CloudVPNSetupPanel: Panel {
    let id = UUID()
    let stableSurfaceIdentity = PanelStableSurfaceIdentity()
    let panelType: PanelType = .cloudVPNSetup

    var displayTitle: String { "Cloud VPN" }
    var displayIcon: String? { "network" }

    init(coordinator: CloudTunnelCoordinator?) {
        _ = coordinator
    }

    func focus() {}
    func unfocus() {}
    func close() {}
    func triggerFlash(reason: WorkspaceAttentionFlashReason) { _ = reason }
}

extension Workspace {
    @discardableResult
    func newCloudVPNSetupSurface(
        inPane paneID: PaneID,
        coordinator: CloudTunnelCoordinator?,
        focus: Bool = true
    ) -> CloudVPNSetupPanel? {
        _ = (paneID, coordinator, focus)
        return nil
    }
}
