import CmuxCloud
import CmuxSurfaceCatalogModel
import Foundation
import Observation

/// Disabled Cloud browser access stub in cmuxlite (built-in browser & Cloud VMs removed).
@MainActor
@Observable
final class CloudBrowserAccessState {
    var model: CloudPortAccessModel?
    private(set) var resourceID: SurfaceResourceID?
    private(set) var remoteURL: URL?
    private(set) var navigationURL: URL?
    private(set) var hasCommittedNavigation = false
    private(set) var loaded = false
    private(set) var error: String?
    private(set) var desktopFailure: String?
    var showsPorts = false
    private(set) var unavailable: String?
    private(set) var isRestoring = false
    private(set) var starting: String?
    private(set) var desktopConnected = false

    init(clock: any Clock<Duration> = ContinuousClock()) {
        _ = clock
    }

    func adoptCommittedRoute(model: CloudPortAccessModel, url: URL, resourceID: SurfaceResourceID) {
        self.model = model
        self.remoteURL = url
        self.resourceID = resourceID
    }
    func retainResource(_ resource: SurfaceResourceID) { resourceID = resource }
    func showStarting(_ message: String) { starting = message }
    func showUnavailable(_ message: String, retry: (@MainActor (UInt64) async -> Void)? = nil) {
        _ = retry
        unavailable = message
    }
    func failRestore(_ message: String) { unavailable = message }
    func isCurrentUnavailableRetry(_ generation: UInt64) -> Bool { _ = generation; return false }
    func leave() {
        model = nil
        resourceID = nil
        remoteURL = nil
    }
}
