import AppKit
import CmuxAuthRuntime
import CmuxCloud
import CmuxSettings
import CmuxSettingsUI
import CmuxSurfaceCatalogModel
import CmuxTerminal
import Foundation
import Observation
import SwiftUI

/// Disabled Devices/Hive stubs in cmuxlite.
@MainActor
struct MacDevicesComposition {
    let defaultsStore: UserDefaultsSettingsStore
    let registry: DeviceSurfaceProviderRegistry
    let computers: HiveComputersService
    let settingsActions: ComputersSettingsActions

    init(defaults: UserDefaults, catalog: SettingCatalog) {
        self.defaultsStore = UserDefaultsSettingsStore(defaults: defaults, migrating: catalog.all)
        self.registry = DeviceSurfaceProviderRegistry()
        self.computers = HiveComputersService()
        self.settingsActions = ComputersSettingsActions(
            updates: { AsyncStream { $0.finish() } },
            refresh: {},
            pair: { _ in nil },
            open: { _ in },
            unpair: { _ in },
            setDiscoveryEnabled: { _ in },
            setIncomingAccessEnabled: { _ in },
            setHidden: { _, _ in },
            showPairing: {}
        )
    }
}

enum DevicesFeature {
    static var isEnabled: Bool { false }
    static func isAvailable(defaults: UserDefaults = .standard, cloudEnabled: Bool? = nil) -> Bool { false }
    static func localOptIn(defaults: UserDefaults = .standard) -> Bool { false }
}

@MainActor
final class DeviceLinkDiagnostics {
    var events: [DeviceLinkDiagnosticEvent] { [] }
    var journalPath: String? { nil }
    func reportText() -> String { "" }
    init() {}
}

struct DeviceLinkDiagnosticEvent: Identifiable {
    let id = UUID()
}

@MainActor
@Observable
final class DevicesPreferencesModel {
    var discoveryEnabled = false
    var incomingAccessEnabled = false
    var hiddenMacIDs: Set<String> = []

    func setHidden(_ instance: SurfaceDeviceInstanceID, hidden: Bool) async {}
    func setDiscoveryEnabled(_ enabled: Bool) async {}
    func setIncomingAccessEnabled(_ enabled: Bool) async {}
}

@MainActor
final class DeviceSurfaceProviderRegistry {
    static let revealDeviceNotification = Notification.Name("cmux.devices.revealDevice")
    let diagnostics = DeviceLinkDiagnostics()
    let preferences = DevicesPreferencesModel()

    func configure(auth: AuthCoordinator, catalog: SurfaceCatalog, authorization: HiveComputersService) {}
    func evaluate() {}
    func reveal(instance: SurfaceDeviceInstanceID, windowID: UUID) {}
}

@MainActor
final class HiveComputersService {
    func configure(auth: AuthCoordinator) {}
}

@MainActor
@Observable
final class DevicesPanelViewModel {
    var preferences: DevicesPreferencesModel? { nil }
    var revealRequest: CloudTreeRevealRequest? { nil }
    var isRefreshing = false

    init(registry: DeviceSurfaceProviderRegistry? = nil, windowID: UUID? = nil) {}
    func start() {}
    func refresh() {}
    func consumePendingReveal() {}
    func needsPairing(_ machine: SurfaceMachineID) -> Bool { false }
}

struct DevicesSidebarControls: View {
    let discoveryEnabled: Bool
    let incomingAccessEnabled: Bool
    let discoveryManaged: Bool
    let incomingAccessManaged: Bool
    let unavailable: Bool
    let setDiscovery: (Bool) -> Void
    let setIncomingAccess: (Bool) -> Void

    var body: some View { EmptyView() }
}

@MainActor
@Observable
final class DeviceTerminalAttachmentStatus {
    private(set) var isConnected = false
    private(set) var isConnecting = false
    private(set) var isDismissed = false
    @ObservationIgnored var onRetry: (() -> Void)?
    @ObservationIgnored var onChange: (() -> Void)?

    func update(connected: Bool, connecting: Bool) {
        isConnected = connected
        isConnecting = connecting
        onChange?()
    }
    func dismiss() { isDismissed = true; onChange?() }
    func retry() { isDismissed = false; onRetry?(); onChange?() }
    var presentation: CloudTerminalReconnectOverlayPolicy.Presentation? { nil }
}

final class DeviceTerminalInputRouter: Sendable {
    func enqueue(_ input: TerminalManualInput) {}
}

enum DeviceWorkspaceLayoutHost {
    static let externalGeometryKey = "cmux.deviceWorkspaceLayout.externalGeometry"
    static let layoutGeometryKey = "cmux.deviceWorkspaceLayout.layoutGeometry"
}

@MainActor
final class DeviceWorkspaceCreationCoordinator {
    func start(on machine: SurfaceMachineID, in manager: TabManager) -> Bool { false }
}

@MainActor
func makeDeviceWorkspaceCreationCoordinator(
    operations: CloudWorkspaceOperationController,
    catalog: SurfaceCatalog
) -> DeviceWorkspaceCreationCoordinator {
    DeviceWorkspaceCreationCoordinator()
}

extension SurfaceCatalog {
    func reconcileDeviceNames(on machine: SurfaceMachineID) {}
}

extension Workspace {
    var deviceMachineForNewWorkspace: SurfaceMachineID? { nil }
}
