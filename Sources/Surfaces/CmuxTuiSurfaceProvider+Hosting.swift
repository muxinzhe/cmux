import CmuxAuthRuntime
import CmuxRemoteTuiLink
import CmuxSurfaceCatalogModel
import Foundation
import CmuxSettings

@MainActor
extension CmuxTuiSurfaceProvider {
    static func info(
        from summary: RemoteTuiMachine,
        linkState: SurfaceLinkState,
        linkError: String?,
        remoteWorkspaces: [SurfaceRemoteWorkspace]? = nil,
        portDiscoveryState: CloudPortDiscoveryState = .notRequested
    ) -> SurfaceMachineInfo {
        SurfaceMachineInfo(
            id: summary.machine,
            name: summary.preferredName,
            status: summary.status,
            image: summary.image,
            hasDesktop: false,
            memoryMb: nil,
            diskMb: nil,
            linkState: linkState,
            linkError: linkError,
            cpuPercent: nil,
            memoryUsedMb: nil,
            diskUsedMb: nil,
            remoteWorkspaces: remoteWorkspaces,
            privateAddress: summary.preferredPrivateAddress,
            portDiscoveryState: portDiscoveryState,
            cpus: nil
        )
    }
}
