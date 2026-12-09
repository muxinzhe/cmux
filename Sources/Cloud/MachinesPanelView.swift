import AppKit
import CmuxCloud
import CmuxCloudMachines
import SwiftUI

/// Disabled MachinesPanel / CloudTree UI / StyleGallery / DebugLab stubs in cmuxlite.
enum CloudTreeRevealRequest: Equatable, Sendable {}

final class CloudTreeNSOutlineView: NSOutlineView {
    static let leadingMargin: CGFloat = 0
    var onMoveMachine: ((Int) -> Bool)?
}

@MainActor
final class CloudTreeStyleGalleryWindowController {
    static let shared = CloudTreeStyleGalleryWindowController()
    func show() {}
}

@MainActor
final class CloudSidebarDebugLabWindowController {
    static let shared = CloudSidebarDebugLabWindowController()
    init() {}
    init(settings: CloudSidebarDebugSettings) {}
    func show() {}
}

struct MachinesPanelView: View {
    var chromeBackgroundColor: NSColor? = nil
    var machinePinStore: CloudMachinePinStore? = nil
    var devicesModel: DevicesPanelViewModel? = nil
    var tabManager: TabManager? = nil
    var teamPickerPresentation: CloudTeamPickerPresentation? = nil
    var activationCoordinator: CloudActivationCoordinator? = nil
    var coderouterStore: CoderouterAccountStore? = nil

    var body: some View { EmptyView() }
}

@MainActor
final class CoderouterAccountStore {
    init() {}
}

extension View {
    func cloudProminentButtonStyle() -> some View { self }
}

extension TerminalController {
    nonisolated func socketWorkerCoderouterResponse(
        method: String,
        id: Any?,
        params: [String: Any]
    ) -> String {
        v2Error(id: id, code: "unsupported", message: "CodeRouter is disabled in cmuxlite.")
    }
}
