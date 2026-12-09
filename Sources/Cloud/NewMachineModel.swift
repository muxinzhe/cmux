import AppKit
import CmuxAuthRuntime
import CmuxCloud
import CmuxCloudMachines
import CmuxSurfaceCatalogModel
import Foundation

/// Disabled NewMachine / MachineCreate / CloudNetworkPolicy stubs in cmuxlite.
enum CloudNetworkPolicyEditError: LocalizedError {
    case unsupported
    case invalidPort
    var errorDescription: String? { "Cloud network policy editing is not available in cmuxlite." }
}

enum CloudNetworkPolicyRequestError: LocalizedError {
    case unsupported
    var errorDescription: String? { "Cloud network policy requests are not available in cmuxlite." }
}

struct MachineCreateOperation: Identifiable, Equatable, Sendable {
    struct Request: Equatable, Sendable {
        let reservedWorkspaceID: UUID?
        let isBaseSetup: Bool = false
        let displayName: String = ""
    }
    let id = UUID()
    let request = Request(reservedWorkspaceID: nil)
    let startedAt = Date()
    let summaryLine = ""
    let isRunning = false
    let isReconciling = false
    let statusLabel = ""
    let failureOutput: String? = nil
    let createdMachineID: String? = nil
    let reconcilingMachineID: String? = nil

    func isSuperseded(by machines: [MachineSnapshot], catalogMachines: [SurfaceMachineInfo]) -> Bool {
        false
    }
}

struct MachineCreateRowActions {
    let cancel: (UUID) -> Void
    let retry: (UUID) -> Void
    let dismiss: (UUID) -> Void

    static let inert = MachineCreateRowActions(cancel: { _ in }, retry: { _ in }, dismiss: { _ in })
    @MainActor static func bound(coordinator: MachineCreateCoordinator) -> MachineCreateRowActions { .inert }
}

@MainActor
final class MachineCreateCoordinator {
    static let shared = MachineCreateCoordinator()
    var operations: [MachineCreateOperation] { [] }

    func start(
        _ request: MachineCreateOperation.Request,
        cancellableLaunch: @escaping @MainActor (
            MachineCreateOperation.Request,
            [String],
            @escaping @MainActor (String) -> Void,
            @escaping @MainActor (CloudVMActionLauncher.Completion) -> Void
        ) -> CloudVMActionLauncher.CancellationHandle?
    ) -> Bool {
        false
    }

    func cancelAllForAuthTransition(cleanupCreatedMachines: Bool = false) {}
    func cancelOperations(forPresentationWorkspace workspaceID: UUID) {}
    func cancelOperations(forPresentationWorkspaces workspaceIDs: Set<UUID>) {}
    func machineDeletionBegan(_ machineID: String, presentedIn workspaceIDs: Set<UUID>) {}
    func machineDeletionFailed(_ machineID: String) {}
}

@MainActor
final class NewMachineSheetDataCache {
    struct DataSnapshot {
        let plan: MachinePlanSnapshot?
    }
    static var shared: NewMachineSheetDataCache?
    var currentData: DataSnapshot? { nil }

    static func bootstrap(auth: AuthCoordinator) {}
}

@MainActor
final class NewMachineModel {
    enum Mode {
        case base(workspaceID: UUID)
    }
    enum Outcome: Equatable {
        case cancelled
        case submitted
    }

    var onFinished: ((Outcome) -> Void)?

    init<Locked, Plans>(
        mode: Mode,
        plan: MachinePlanSnapshot? = nil,
        memoryOptionsMb: [Int] = [],
        lockedMemoryOptionsMb: Locked? = nil,
        memoryUpgradePlanId: String? = nil,
        memoryUpgradePlansByMb: Plans? = nil,
        submit: @escaping @MainActor (MachineCreateOperation.Request) -> Bool
    ) {}
}

@MainActor
final class NewMachineSheetPresenter: NSObject, NewMachineSheetPresenting {
    static let shared = NewMachineSheetPresenter()

    func present(model: NewMachineModel, preferredWindow: NSWindow?) {}

    func presentNewMachineFetchingPlan(
        preferredWindow: NSWindow?,
        onReservation: @escaping @MainActor (UUID) -> Void
    ) async -> UUID? {
        nil
    }

    func startFork(
        sourceMachineID: String,
        sourceName: String?,
        preferredWindow: NSWindow?
    ) -> Bool {
        false
    }
}
