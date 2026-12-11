import CmuxRemoteTuiLink
import CmuxRemoteTui
import CmuxCore
import CmuxSurfaceCatalogModel
import Foundation

/// Hosting metadata for the shared SSH terminal provider.
enum RemoteTuiMachine: Sendable {
    case ssh(SSHTuiConnection)

    var machine: SurfaceMachineID {
        switch self {
        case .ssh(let connection): return .ssh(connection.identityDigest)
        }
    }

    var id: String { machine.rawValue }
    var preferredName: String {
        switch self {
        case .ssh(let connection): return connection.configuration.displayTarget
        }
    }
    var status: String { "running" }
    var provider: String { "ssh" }
    var image: String { "" }
    var preferredPrivateAddress: String? { "127.0.0.1" }
    var capabilities: VMCapabilities {
        VMCapabilities(snapshot: false, restore: false, fork: false, exec: true, stats: false, ports: true, desktop: false, sizing: false, persistentHome: true, attachTransports: ["ssh"])
    }
    var defaultTerminalCommand: [String] {
        switch self {
        case .ssh(let connection): return connection.shellCommand
        }
    }
}
