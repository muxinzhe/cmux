import CmuxSurfaceCatalogModel
import Foundation

/// Shared link status and error vocabulary used by SSH remote TUI connections.
/// Cloud VM links are removed in cmuxlite.
public actor CloudMachineLinkManager {
    public struct LinkStatus: Sendable, Equatable {
        public let state: SurfaceLinkState
        public let error: String?

        public init(state: SurfaceLinkState, error: String?) {
            self.state = state
            self.error = error
        }
    }

    public enum ManagerError: Error, LocalizedError {
        case clientMissing
        case wireGuardHubMissing
        case wireGuardHubUnsupported
        case privateRouteRequired(String)
        case retryLater(String)

        public var errorDescription: String? {
            switch self {
            case .clientMissing:
                return CloudMachineLink.LinkError.clientMissing.errorDescription
            case .wireGuardHubMissing:
                return "Cloud networking is not available in cmuxlite."
            case .wireGuardHubUnsupported:
                return "Cloud networking is not available in cmuxlite."
            case .privateRouteRequired(let route):
                return "Cloud route unavailable: \(route)"
            case .retryLater(let detail):
                return detail
            }
        }
    }

    public nonisolated let operations: CloudOperationRecorder?

    @TaskLocal
    public static var isBackgroundUpkeep = false

    public init(operations: CloudOperationRecorder? = nil) {
        self.operations = operations
    }

    public func connected(machineID: String) async throws -> CloudMachineLink.Connected {
        _ = machineID
        throw VMClientError.cloudMachinesDisabled
    }

    public func link(machineID: String) async -> CloudMachineLink? {
        _ = machineID
        return nil
    }

    public func status(machineID: String) async -> LinkStatus? {
        _ = machineID
        return nil
    }

    public func browserProxy(machineID: String, remoteNetwork: Bool) async throws -> CloudBrowserProxyEndpoint {
        _ = (machineID, remoteNetwork)
        throw VMClientError.cloudMachinesDisabled
    }

    public func disconnect(machineID: String) async { _ = machineID }
    public func disconnectAll() async {}
}
