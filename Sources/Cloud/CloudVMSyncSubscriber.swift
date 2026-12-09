import CmuxAuthRuntime
import CmuxCloud
import Foundation

/// Disabled stub in cmuxlite (Devices/Hive VM sync removed).
@MainActor
final class CloudVMSyncSubscriber {
    struct VMSyncRecord: Sendable {
        let id: String
        let deleted: Bool
        let summary: VMSummary?
    }

    enum Event: Sendable {
        case connected
        case disconnected
        case snapshot(records: [VMSyncRecord], backfilled: Bool)
        case delta(records: [VMSyncRecord])
    }

    init(auth: AuthCoordinator) {}
    func setEventHandler(_ handler: @escaping @MainActor (Event) -> Void) {}
    func start() {}
    func stop() {}
}
