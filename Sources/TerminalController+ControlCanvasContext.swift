import AppKit
import Bonsplit
import CmuxControlSocket
import CmuxPanes
import CmuxWorkspaces
import Foundation
import SwiftUI

private struct CmuxCanvasInlineBrowserHostingKey: EnvironmentKey {
    static let defaultValue: Bool = false
}

extension EnvironmentValues {
    var cmuxCanvasInlineBrowserHosting: Bool {
        get { self[CmuxCanvasInlineBrowserHostingKey.self] }
        set { self[CmuxCanvasInlineBrowserHostingKey.self] = newValue }
    }
}

/// Canvas layout is stripped in cmuxlite; these disabled stubs preserve session decoding and call sites.
extension Notification.Name {
    static let workspaceLayoutModeDidChange = Notification.Name("cmux.workspaceLayoutModeDidChange")
}

enum WorkspaceLayoutMode: String, Codable, Sendable, Equatable {
    case splits
    case canvas
}

enum CanvasDirection: Sendable {
    case left, right, up, down
}

enum CanvasAlignmentCommand: Sendable {
    case tidy
    case equalizeWidths
    case equalizeHeights
}

enum CanvasAction: Sendable {
    case toggleLayout
    case toggleOverview
    case alignment(CanvasAlignmentCommand)
}

struct CanvasLayoutSettings {
    static func currentMetrics() -> Void { () }
}

@MainActor
final class CanvasModel {
    struct Pane {
        struct PanelRef {
            let rawValue: UUID
        }
        let selectedPanelId: PanelRef
    }
    struct Layout {
        let panes: [Pane] = []
    }
    struct Viewport {
        func modelDidChangeExternally(animated: Bool) {}
    }

    let layout = Layout()
    let revision: Int = 0
    var viewport: Viewport? { nil }

    init(metricsProvider: @escaping () -> Void = {}) {}

    func selectPanel(_ panelId: UUID) {}
    func reorderPanel(_ panelId: UUID, by offset: Int) -> Bool { false }
}

@MainActor
struct CanvasActionExecutor {
    let workspace: Workspace

    @discardableResult
    func perform(_ action: CanvasAction, animated: Bool = true) -> Bool {
        false
    }
}

extension KeyboardShortcutSettings.Action {
    static var canvasActions: [KeyboardShortcutSettings.Action] { [] }
    var canvasAction: CanvasAction? { nil }
}

extension Workspace {
    func setLayoutMode(_ mode: WorkspaceLayoutMode) {}

    func canvasSessionPaneSnapshots() -> [SessionCanvasPaneSnapshot]? { nil }

    func restoreCanvasState(
        from snapshot: SessionWorkspaceSnapshot,
        oldToNewPanelIds: [UUID: UUID]
    ) {}

    func joinNewPanelIntoCanvasPane(_ panelId: UUID, anchor: UUID) {}

    @discardableResult
    func openNewCanvasPane(
        type: PanelType,
        focus: Bool = true,
        direction: CanvasDirection? = nil,
        animated: Bool = true
    ) -> UUID? { nil }

    func moveCanvasFocus(direction: NavigationDirection) -> Bool { false }

    @discardableResult
    func selectAdjacentCanvasTab(offset: Int) -> Bool { false }

    @discardableResult
    func selectCanvasTab(at index: Int) -> Bool { false }

    @discardableResult
    func selectLastCanvasTab() -> Bool { false }
}

extension TerminalController: ControlCanvasContext {
    func controlCanvasInfo(routing: ControlRoutingSelectors) -> ControlCanvasInfoSnapshot? { nil }

    func controlCanvasSetMode(
        routing: ControlRoutingSelectors,
        mode: String
    ) -> ControlCanvasActionResolution { .notCanvasMode }

    func controlCanvasSetFrame(
        routing: ControlRoutingSelectors,
        surfaceID: UUID,
        frame: ControlCanvasFrame
    ) -> ControlCanvasActionResolution { .notCanvasMode }

    func controlCanvasAlign(
        routing: ControlRoutingSelectors,
        command: ControlCanvasAlignCommand
    ) -> ControlCanvasActionResolution { .notCanvasMode }

    func controlCanvasReveal(
        routing: ControlRoutingSelectors,
        surfaceID: UUID?
    ) -> ControlCanvasActionResolution { .notCanvasMode }

    func controlCanvasToggleOverview(
        routing: ControlRoutingSelectors
    ) -> ControlCanvasActionResolution { .notCanvasMode }

    func controlCanvasZoom(
        routing: ControlRoutingSelectors,
        direction: ControlCanvasZoomDirection
    ) -> ControlCanvasActionResolution { .notCanvasMode }

    func controlCanvasJoin(
        routing: ControlRoutingSelectors,
        surfaceID: UUID,
        targetSurfaceID: UUID
    ) -> ControlCanvasActionResolution { .notCanvasMode }

    func controlCanvasBreak(
        routing: ControlRoutingSelectors,
        surfaceID: UUID
    ) -> ControlCanvasActionResolution { .notCanvasMode }

    func controlCanvasSelectTab(
        routing: ControlRoutingSelectors,
        surfaceID: UUID
    ) -> ControlCanvasActionResolution { .notCanvasMode }

    func controlCanvasSetViewport(
        routing: ControlRoutingSelectors,
        centerX: Double,
        centerY: Double,
        magnification: Double?
    ) -> ControlCanvasActionResolution { .notCanvasMode }

    func controlCanvasNewPane(
        routing: ControlRoutingSelectors,
        type: String
    ) -> ControlCanvasActionResolution { .notCanvasMode }
}
