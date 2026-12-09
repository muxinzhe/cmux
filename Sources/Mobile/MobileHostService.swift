import AppKit
import Bonsplit
import CMUXMobileCore
import CmuxAgentChat
import CmuxAuthRuntime
import CmuxGit
import CmuxIrohTransport
import CmuxIrxTransport
import CmuxMobileHost
import CmuxMobileTransport
import CmuxSettings
import CmuxTerminalCore
import CmuxWorkspaces
import Foundation
import SwiftUI

extension Notification.Name {
    static let mobileHostEventSubscriptionsDidChange = Notification.Name(
        "cmux.mobileHostEventSubscriptionsDidChange"
    )
    static let mobileHostStatusDidChange = Notification.Name(
        "cmux.mobileHostStatusDidChange"
    )
}

/// Disabled Mobile Host stubs in cmuxlite.
enum MobileCompatibleMacTags {
    static let defaultsKey = "CMUXMobileCompatibleMacTags"
    static let maximumTagCount = 32
    nonisolated static func tags() -> [String] { [] }
    nonisolated static func rejectedTags(from raw: [String]) -> [String] { [] }
    nonisolated static func set(_ raw: [String]) -> [String] { [] }
}

enum MobileHostRequestActivity {
    nonisolated static func hasRecentActivity(within interval: TimeInterval) -> Bool { false }
    nonisolated static func quietDelay(for interval: TimeInterval) -> TimeInterval { 0 }
}

struct MobileHostServiceStatus: Sendable {
    let isRunning: Bool
    let port: Int?
    let configuredPort: Int
    let usesEphemeralFallback: Bool
    let routes: [CmxAttachRoute]
    let activeConnectionCount: Int
    let lastErrorDescription: String?
    var pendingPortChange: Bool = false
    var localSocketAddresses: [String] = []
    var isPairingReady = false

    static let stopped = MobileHostServiceStatus(
        isRunning: false,
        port: nil,
        configuredPort: 0,
        usesEphemeralFallback: false,
        routes: [],
        activeConnectionCount: 0,
        lastErrorDescription: nil
    )

    var payload: [String: Any] {
        [
            "is_running": isRunning,
            "port": port ?? NSNull(),
            "configured_port": configuredPort,
            "uses_ephemeral_fallback": usesEphemeralFallback,
            "pending_port_change": pendingPortChange,
            "routes": [],
            "active_connection_count": activeConnectionCount,
            "last_error": lastErrorDescription ?? NSNull(),
        ]
    }
}

enum MobileHostPortApplyOutcome: Equatable, Sendable {
    case applied(Int)
    case savedForLater
    case invalid
}

enum MobileAttachTarget: String, Sendable {
    case legacy
    case tailscale
    case iroh

    init?(wireValue: String) {
        self.init(rawValue: wireValue.lowercased())
    }
}

enum MobileAttachTicketStoreError: Error, Equatable {
    case noRoutes
    case routeUnavailable
    case invalidAttachURL
}

struct MobileIOSPairingTargetStore {
    var selectedPairingURLScheme: CmxPairingURLScheme? { nil }
    var selectedNamespace: MobileIOSAppNamespace? { nil }
}

enum MobileHostPublicStatusCache {
    nonisolated static func result(
        includeIdentity: Bool,
        includePrivateMetadata: Bool = false
    ) -> TerminalController.V2CallResult {
        .err(code: "unavailable", message: "Mobile host is disabled in cmuxlite.", data: nil)
    }
}

extension MobileHostRPCRequest {
    nonisolated var mustNameItsTerminal: Bool { false }
    nonisolated static func phoneNamedTerminalID(params: [String: Any]) -> UUID? { nil }
}

extension TerminalController {
    nonisolated func v2MobileSyncFetch(params: [String: Any]) -> V2CallResult {
        .err(code: "unsupported", message: "Mobile host is disabled in cmuxlite.", data: nil)
    }
}

final class MobileHostConnectionRegistry: @unchecked Sendable {
    static let shared = MobileHostConnectionRegistry()
    func debugCloseConnections(connectionID: UUID?) async -> [UUID] { [] }
}

enum MobileHostIrohArtifactTransferIssueFailure: Equatable, Sendable {
    case fileNotFound
    case permissionDenied
    case notRegularFile
    case readFailed
    case unavailable
}

actor MobileHostIrohArtifactTransferRegistry {
    enum Error: Swift.Error, Equatable {
        case unavailable
        case fileNotFound
        case permissionDenied
        case notRegularFile
        case readFailed
        case invalidFile
        case capacityExceeded
        case unknownResource
        case expired
        case peerMismatch
        case invalidOffset
        case alreadyInUse
        case resumeLimitExceeded

        var issueFailure: MobileHostIrohArtifactTransferIssueFailure {
            switch self {
            case .fileNotFound: .fileNotFound
            case .permissionDenied: .permissionDenied
            case .notRegularFile: .notRegularFile
            case .readFailed, .invalidFile: .readFailed
            case .unavailable, .capacityExceeded, .unknownResource, .expired,
                 .peerMismatch, .invalidOffset, .alreadyInUse, .resumeLimitExceeded:
                .unavailable
            }
        }
    }
}

enum MobileHostConnectionAuthorizationContext: Equatable, Sendable {
    case stackBearer
    case irohAdmission(CmxIrohAdmittedPeer)
}

struct MobileHostRPCExecutionContext: Sendable {
    let connectionID: UUID
    let authorization: MobileHostConnectionAuthorizationContext
    let artifactTransfers: MobileHostIrohArtifactTransferRegistry?

    func issueArtifactTransfer(canonicalPath: String) async throws -> ChatArtifactLaneDescriptor {
        throw MobileHostIrohArtifactTransferRegistry.Error.unavailable
    }
}

@MainActor
final class MobileHostIrxRuntime {
    static let shared = MobileHostIrxRuntime()
    nonisolated static let pathModeDefaultsKey = "cmux.iroh.v2.path-mode"
    nonisolated static let journal = IrxJournal(
        subsystem: "dev.cmux",
        category: "irx-host",
        journalFileURL: URL(fileURLWithPath: "/tmp/cmux-irx-journal-mac-disabled.jsonl")
    )

    func beginSignOutPreparation() {}
    func setIrohDebugTransportVerificationMode(_ mode: CmxIrohTransportVerificationMode) async {}
}

@MainActor
final class MobileHostService {
    static let shared = MobileHostService()
    let workspaceChangesService = WorkspaceChangesService()

    nonisolated static var isListeningEnabled: Bool { false }
    nonisolated static func isListeningEnabled(defaults: UserDefaults) -> Bool { false }
    nonisolated static func isListeningEnabled(defaults: UserDefaults, policy: ManagedDevicePolicy) -> Bool { false }

    func configure(auth: AuthCoordinator) {}
    func start() {}
    func stop() {}
    func syncToSettings() {}
    func statusSnapshot() -> MobileHostServiceStatus { .stopped }
    func statusUpdates() -> AsyncStream<MobileHostServiceStatus> { AsyncStream { $0.finish() } }
    func applyConfiguredPort(_ port: Int) async -> MobileHostPortApplyOutcome { .savedForLater }
    func currentLocalSizingUser() -> (id: String, displayName: String?)? { nil }
    func clientIDs(forConnectionID connectionID: UUID) -> Set<String> { [] }
    func emitClientScopedEvent(topic: String, payloadBuilder: (Set<String>) -> [String: Any]?) {}
    func debugConfigureAcceptedStackAuthTokenForTesting(_ token: String?) {}
    func createAttachTicket(
        workspaceID: String?,
        terminalID: String?,
        ttl: TimeInterval,
        routeID: String?,
        routeKind: String?,
        target: MobileAttachTarget?,
        pairingURLScheme: CmxPairingURLScheme?
    ) async throws -> [String: Any] {
        throw MobileAttachTicketStoreError.noRoutes
    }

    nonisolated func emitEvent(topic: String, payload: [String: Any]) {}
    nonisolated static func emitEvent(topic: String, payload: [String: Any]) {}
    nonisolated static func hasEventSubscribers(topic: String) -> Bool { false }
    nonisolated static var irohReleaseGateRPCMethods: [String] { [] }
    nonisolated static var mobileHostCapabilities: [String] { [] }
    nonisolated static let taskCreateCapability = "task.create.v1"
    nonisolated static let workspaceChangesCapability = "workspace.changes.v1"
    nonisolated static func publicStatusPayload(routes: [CmxAttachRoute]) -> [String: Any] {
        ["is_running": false, "routes": [], "capabilities": []]
    }
}

@MainActor
final class MobileTerminalRenderObserver {
    static let shared = MobileTerminalRenderObserver()
    func start() {}
    func decorateReplayFrame(_ frame: MobileTerminalRenderGridFrame) -> MobileTerminalRenderGridFrame { frame }
    func adoptReplayBaseline(_ frame: MobileTerminalRenderGridFrame, surfaceID: UUID) {}
    func noteTerminalViewportChanged(surfaceID: UUID) {}
    func noteTerminalBytes(surfaceID: UUID) {}
}

@MainActor
final class MobileWorkspaceListObserver {
    init(tabManager: TabManager, sidebarUnread: AnyObject?, configStore: CmuxConfigStore?) {}
    func updateConfigStore(_ configStore: CmuxConfigStore?) {}
}

@MainActor
final class MobilePairingPanel: Panel {
    let id = UUID()
    let stableSurfaceIdentity = PanelStableSurfaceIdentity()
    let panelType: PanelType = .mobilePairing
    let isDirty = false
    var displayTitle: String { String(localized: "mobile.pairing.window.title", defaultValue: "Mobile Pairing") }
    var displayIcon: String? { "iphone" }
    func focus() {}
    func unfocus() {}
    func close() {}
    func triggerFlash(reason: WorkspaceAttentionFlashReason) {}
}

struct MobilePairingPanelView: View {
    let appearance: PanelAppearance
    let onRequestPanelFocus: () -> Void
    var body: some View { EmptyView() }
}

extension Workspace {
    @discardableResult
    func newMobilePairingSurface(inPane paneId: PaneID, focus: Bool = true) -> MobilePairingPanel? {
        nil
    }
}
