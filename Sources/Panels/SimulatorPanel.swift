import AppKit
import Bonsplit
import Combine
import Foundation
import SwiftUI

/// Simulator is stripped in cmuxlite; this disabled stub preserves persisted session decoding and call sites.
@MainActor
final class SimulatorPanel: Panel {
    let id: UUID
    let stableSurfaceIdentity = PanelStableSurfaceIdentity()
    let panelType: PanelType = .simulator

    var displayTitle: String { "Simulator" }
    var displayIcon: String? { "iphone" }
    var isFeatureReady: Bool { false }

    var selectedDeviceID: String? { nil }
    var selectedRuntimeIdentifier: String? { nil }
    var selectedDeviceTypeIdentifier: String? { nil }
    var selectedDeviceName: String? { nil }
    var selectedDeviceState: String? { nil }

    init(id: UUID = UUID()) {
        self.id = id
    }

    static func beginApplicationTerminationCleanup() -> [Task<Void, Never>] { [] }
    static func cancelApplicationTerminationCleanup() {}

    func close() {}
    func focus() {}
    func unfocus() {}
    func triggerFlash(reason: WorkspaceAttentionFlashReason) {}
    func setVisibleInUI(_ visible: Bool) {}
    func setCanvasRendering(_ state: Any?) {}
}

struct SimulatorPanelView: View {
    let panel: SimulatorPanel
    let isFocused: Bool
    let isVisibleInUI: Bool
    let allowsPointerInput: Bool
    let pointerEntryEventFilter: ((NSEvent) -> Bool)?
    let appearance: PanelAppearance
    let onRequestPanelFocus: () -> Void
    var body: some View { EmptyView() }
}

struct SimulatorFeatureDisabledView: View {
    let panel: SimulatorPanel
    let appearance: PanelAppearance
    var body: some View { EmptyView() }
}

struct SessionSimulatorPanelSnapshot: Codable, Sendable {
    var deviceUDID: String?
    var runtimeIdentifier: String?
    var deviceTypeIdentifier: String?
}

extension Workspace {
    func canHandleSimulatorExternalFileDrop(urls: [URL], panelId: UUID) -> Bool? { nil }

    @discardableResult
    func handleSimulatorExternalFileDrop(urls: [URL], panelId: UUID) -> Bool { false }

    func simulatorSessionSnapshot(for panel: any Panel) -> SessionSimulatorPanelSnapshot? { nil }

    func restoreSimulatorPanel(
        from snapshot: SessionPanelSnapshot,
        inPane paneId: PaneID
    ) -> UUID? { nil }

    @discardableResult
    func newSimulatorSurface(
        inPane paneId: PaneID,
        preferredDeviceID: String? = nil,
        preferredRuntimeIdentifier: String? = nil,
        preferredDeviceTypeIdentifier: String? = nil,
        focus: Bool? = nil,
        targetIndex: Int? = nil,
        restoringSession: Bool = false
    ) -> SimulatorPanel? { nil }

    @discardableResult
    func newSimulatorSplit(
        from panelId: UUID,
        orientation: SplitOrientation,
        insertFirst: Bool = false,
        preferredDeviceID: String? = nil,
        preferredRuntimeIdentifier: String? = nil,
        preferredDeviceTypeIdentifier: String? = nil,
        focus: Bool = true,
        initialDividerPosition: CGFloat? = nil
    ) -> SimulatorPanel? { nil }
}

extension AppDelegate {
    func isMenuBackedShortcutAction(_ action: KeyboardShortcutSettings.Action) -> Bool {
        action != .showHideAllWindows
            && action != .globalSearch
            && action != .clearScreenKeepScrollback
            && action != .increaseWorkspaceTerminalFontSize
            && action != .decreaseWorkspaceTerminalFontSize
            && action != .resetWorkspaceTerminalFontSize
            && action != .fileExplorerOpenSelection
            && action != .fileExplorerOpenSelectionFinderAlias
            && action != .simulatorHome
            && action != .simulatorRotateLeft
            && action != .simulatorRotateRight
            && action != .simulatorToggleAppearance
            && action != .simulatorToggleSoftwareKeyboard
    }
}
