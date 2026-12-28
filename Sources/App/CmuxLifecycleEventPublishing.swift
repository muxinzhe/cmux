import Foundation
import AppKit
import Bonsplit

@MainActor
private enum CmuxSelectionEventState {
    static var selectedSurfaceByWorkspacePane: [String: UUID] = [:]
    static var focusedPaneByWorkspace: [UUID: UUID] = [:]
    static var focusedSurfaceByWorkspace: [UUID: UUID] = [:]

    static func paneKey(workspaceId: UUID, paneId: UUID) -> String {
        "\(workspaceId.uuidString):\(paneId.uuidString)"
    }

    static func clearWorkspace(_ workspaceId: UUID) {
        selectedSurfaceByWorkspacePane = selectedSurfaceByWorkspacePane.filter {
            !$0.key.hasPrefix("\(workspaceId.uuidString):")
        }
        focusedPaneByWorkspace.removeValue(forKey: workspaceId)
        focusedSurfaceByWorkspace.removeValue(forKey: workspaceId)
    }

    static func clearPane(workspaceId: UUID, paneId: UUID) {
        selectedSurfaceByWorkspacePane.removeValue(forKey: paneKey(workspaceId: workspaceId, paneId: paneId))
        if focusedPaneByWorkspace[workspaceId] == paneId {
            focusedPaneByWorkspace.removeValue(forKey: workspaceId)
        }
    }

    static func clearSurface(workspaceId: UUID, surfaceId: UUID) {
        selectedSurfaceByWorkspacePane = selectedSurfaceByWorkspacePane.filter { $0.value != surfaceId }
        if focusedSurfaceByWorkspace[workspaceId] == surfaceId {
            focusedSurfaceByWorkspace.removeValue(forKey: workspaceId)
        }
    }
}

extension TabManager {
    func publishCmuxWorkspaceCreated(_ workspace: Workspace, selected: Bool) {
        CmuxEventBus.shared.publishWorkspaceCreated(
            workspaceId: workspace.id,
            title: workspace.cmuxEventWorkspaceTitle,
            customTitle: workspace.customTitle,
            currentDirectory: workspace.currentDirectory,
            selected: selected,
            index: tabs.firstIndex(where: { $0.id == workspace.id }),
            tabCount: tabs.count
        )
    }

    func publishCmuxInitialSurfaceCreated(_ workspace: Workspace, selected: Bool) {
        guard let panelId = workspace.focusedSurfaceId,
              let panel = workspace.panels[panelId] else { return }
        workspace.publishCmuxSurfaceCreated(
            panelId,
            paneId: workspace.paneId(forPanelId: panelId),
            kind: Workspace.cmuxEventSurfaceKind(panel),
            origin: "workspace_initial",
            focused: selected
        )
    }

    func publishCmuxWorkspaceClosed(_ workspace: Workspace) {
        CmuxEventBus.shared.publishWorkspaceClosed(
            workspaceId: workspace.id,
            title: workspace.cmuxEventWorkspaceTitle,
            customTitle: workspace.customTitle,
            currentDirectory: workspace.currentDirectory,
            remainingTabCount: tabs.count
        )
        CmuxSelectionEventState.clearWorkspace(workspace.id)
    }

    func publishCmuxWorkspaceSelected(_ workspace: Workspace) {
        CmuxEventBus.shared.publishWorkspaceSelected(
            workspaceId: workspace.id,
            title: workspace.cmuxEventWorkspaceTitle,
            customTitle: workspace.customTitle,
            currentDirectory: workspace.currentDirectory,
            previousWorkspaceId: nil,
            index: tabs.firstIndex(where: { $0.id == workspace.id }),
            tabCount: tabs.count
        )
    }

    func publishCmuxWorkspaceSelectedChange(from previousWorkspaceId: UUID?) {
        guard let selectedTabId,
              let workspace = tabs.first(where: { $0.id == selectedTabId }) else { return }
        CmuxEventBus.shared.publishWorkspaceSelected(
            workspaceId: workspace.id,
            title: workspace.cmuxEventWorkspaceTitle,
            customTitle: workspace.customTitle,
            currentDirectory: workspace.currentDirectory,
            previousWorkspaceId: previousWorkspaceId,
            index: tabs.firstIndex(where: { $0.id == workspace.id }),
            tabCount: tabs.count
        )
    }
}

extension Workspace {
    var cmuxEventWorkspaceTitle: String {
        customTitle ?? title
    }

    func publishCmuxSplitCreated(
        _ paneId: PaneID,
        sourcePaneId: PaneID?,
        orientation: SplitOrientation,
        surfaceId: UUID?,
        kind: String,
        origin: String,
        focused: Bool
    ) {
        CmuxEventBus.shared.publishPaneCreated(
            workspaceId: id,
            paneId: paneId.id,
            sourcePaneId: sourcePaneId?.id,
            orientation: orientation.rawValue,
            surfaceId: surfaceId,
            origin: origin
        )
        if let surfaceId {
            publishCmuxSurfaceCreated(surfaceId, paneId: paneId, kind: kind, origin: origin, focused: focused)
        }
    }

    func publishCmuxSurfaceCreated(
        _ surfaceId: UUID,
        paneId: PaneID?,
        kind: String,
        origin: String,
        focused: Bool
    ) {
        CmuxEventBus.shared.publishSurfaceCreated(
            workspaceId: id,
            surfaceId: surfaceId,
            paneId: paneId?.id,
            kind: kind,
            origin: origin,
            focused: focused
        )
    }

    func publishCmuxSurfaceClosed(_ surfaceId: UUID, paneId: PaneID?, panel: (any Panel)?, origin: String) {
        CmuxEventBus.shared.publishSurfaceClosed(
            workspaceId: id,
            surfaceId: surfaceId,
            paneId: paneId?.id,
            kind: panel.map(Self.cmuxEventSurfaceKind),
            origin: origin
        )
        CmuxSelectionEventState.clearSurface(workspaceId: id, surfaceId: surfaceId)
    }

    func publishCmuxPaneClosed(_ paneId: PaneID, closedPanelIds: [UUID], origin: String) {
        CmuxEventBus.shared.publishPaneClosed(
            workspaceId: id,
            paneId: paneId.id,
            closedSurfaceIds: closedPanelIds,
            origin: origin
        )
        CmuxSelectionEventState.clearPane(workspaceId: id, paneId: paneId.id)
    }

    func publishCmuxFocusedSelection(paneId: PaneID, surfaceId: UUID, origin: String) {
        let paneKey = CmuxSelectionEventState.paneKey(workspaceId: id, paneId: paneId.id)
        let previousSelectedSurfaceId = CmuxSelectionEventState.selectedSurfaceByWorkspacePane[paneKey]
        let kind = panels[surfaceId].map(Self.cmuxEventSurfaceKind)

        if previousSelectedSurfaceId != surfaceId {
            CmuxSelectionEventState.selectedSurfaceByWorkspacePane[paneKey] = surfaceId
            CmuxEventBus.shared.publishSurfaceSelected(
                workspaceId: id,
                surfaceId: surfaceId,
                paneId: paneId.id,
                kind: kind,
                previousSurfaceId: previousSelectedSurfaceId,
                focused: true,
                origin: origin
            )
        }

        if CmuxSelectionEventState.focusedPaneByWorkspace[id] != paneId.id {
            CmuxSelectionEventState.focusedPaneByWorkspace[id] = paneId.id
            CmuxEventBus.shared.publishPaneFocused(
                workspaceId: id,
                paneId: paneId.id,
                selectedSurfaceId: surfaceId,
                origin: origin
            )
        }

        if CmuxSelectionEventState.focusedSurfaceByWorkspace[id] != surfaceId {
            CmuxSelectionEventState.focusedSurfaceByWorkspace[id] = surfaceId
            CmuxEventBus.shared.publishSurfaceFocused(
                workspaceId: id,
                surfaceId: surfaceId,
                paneId: paneId.id,
                kind: kind,
                origin: origin
            )
        }
    }

    static func cmuxEventSurfaceKind(_ panel: any Panel) -> String {
        switch panel.panelType {
        case .terminal:
            return "terminal"
        case .browser:
            return "browser"
        case .markdown:
            return "markdown"
        case .filePreview:
            return "file_preview"
        case .rightSidebarTool:
            return "right_sidebar_tool"
        case .customSidebar:
            return "custom_sidebar"
        case .simulator:
            return "simulator"
        case .agentSession:
            return "agent_session"
        case .project:
            return "project"
        case .extensionBrowser:
            return "extension_browser"
        case .workspaceTodo:
            return "workspace_todo"
        case .coderouterGuide:
            return "coderouter_guide"
        case .notifications:
            return "notifications"
        case .cloudVMLoading:
            return "cloud_vm_loading"
        case .mobilePairing:
            return "mobile_pairing"
        case .accountSignIn:
            return "account_sign_in"
        case .cloudVPNSetup:
            return "cloud_vpn_setup"
        case .chief:
            return "chief"
        }
    }
}

@MainActor
private enum MainWindowKeyRegainRefresh {
    static func refresh(window: NSWindow, context: AppDelegate.MainWindowContext) {
        // Window focus regain owns the redraw invariant. Cursor tracking and
        // focused subviews can update themselves only after this invalidation.
        invalidateContentDisplayTree(window: window)
        _ = context.keyboardFocusCoordinator.restoreTargetAfterWindowBecameKey()
    }

    private static func invalidateContentDisplayTree(window: NSWindow) {
        guard let contentView = window.contentView else { return }
        invalidateDisplayTree(rootedAt: contentView)
        window.invalidateCursorRects(for: contentView)
    }

    private static func invalidateDisplayTree(rootedAt view: NSView) {
        guard !view.isHidden else { return }
        view.needsDisplay = true
        view.layer?.setNeedsDisplay()
        for subview in view.subviews {
            invalidateDisplayTree(rootedAt: subview)
        }
    }
}

enum ActivationKeyWindowReconciliationTrigger: Equatable, Sendable {
    case applicationActivation
    case activeSpaceDidChange
}

struct ActivationKeyWindowFallbackCandidate: Equatable, Sendable {
    let windowNumber: Int
    let screenDisplayID: UInt32?
    let isVisible: Bool
    let isMiniaturized: Bool
    let canBecomeKey: Bool
    let isOnActiveSpace: Bool

    var isEligible: Bool {
        windowNumber > 0 && isVisible && !isMiniaturized && canBecomeKey && isOnActiveSpace
    }
}

enum ActivationKeyWindowFallbackPolicy {
    static func resolveCandidateWindowNumber(
        trigger: ActivationKeyWindowReconciliationTrigger,
        candidates: [ActivationKeyWindowFallbackCandidate],
        orderedWindowNumbers: [Int],
        mainWindowNumber: Int?,
        activeEventWindowNumber: Int?,
        activeEventIsMouseButtonEvent: Bool,
        pressedMouseButtons: Int,
        hasPendingMouseDownEvent: Bool,
        pointerWindowNumber: Int?,
        pointerScreenDisplayID: UInt32?
    ) -> Int? {
        // Never synthesize makeKey() while a mouse button is pressed or a click
        // is queued in AppKit; let AppKit focus the clicked window.
        guard pressedMouseButtons == 0, !hasPendingMouseDownEvent else {
            return nil
        }

        let eligible = candidates.filter(\.isEligible)
        guard !eligible.isEmpty else { return nil }
        let eligibleByNumber = Dictionary(
            eligible.map { ($0.windowNumber, $0) },
            uniquingKeysWith: { first, _ in first }
        )

        // If AppKit's current event is a mouse button event targeting a specific
        // window, honor only that window so a click on window A (or a non-main
        // window like Settings) never pulls focus to window B on another display.
        if activeEventIsMouseButtonEvent,
           let activeEventWindowNumber,
           activeEventWindowNumber > 0 {
            return eligibleByNumber[activeEventWindowNumber] != nil ? activeEventWindowNumber : nil
        }

        if eligible.count == 1 {
            return eligible[0].windowNumber
        }

        // Across multiple active Spaces (multi-display setups), a Space change
        // belongs to the display/window under the pointer rather than whichever
        // window happens to sort first or was previously main on another screen.
        if trigger == .activeSpaceDidChange {
            if let pointerWindowNumber, eligibleByNumber[pointerWindowNumber] != nil {
                return pointerWindowNumber
            }
            if let pointerScreenDisplayID {
                let sameDisplayNumbers = Set(
                    eligible
                        .filter { $0.screenDisplayID == pointerScreenDisplayID }
                        .map(\.windowNumber)
                )
                if let orderedOnPointerScreen = orderedWindowNumbers.first(where: { sameDisplayNumbers.contains($0) }) {
                    return orderedOnPointerScreen
                }
                if let fallbackOnPointerScreen = eligible.first(where: { $0.screenDisplayID == pointerScreenDisplayID }) {
                    return fallbackOnPointerScreen.windowNumber
                }
            }
        }

        // Follow AppKit's front-to-back window order rather than UUID/session
        // order, then fall back to mainWindow and candidates.
        if let frontmostOrdered = orderedWindowNumbers.first(where: { eligibleByNumber[$0] != nil }) {
            return frontmostOrdered
        }
        if let mainWindowNumber, eligibleByNumber[mainWindowNumber] != nil {
            return mainWindowNumber
        }
        return eligible.first?.windowNumber
    }
}

extension AppDelegate {
    func handleCmuxWindowBecameKey(_ note: Notification) {
        guard let window = note.object as? NSWindow else { return }
        MainActor.assumeIsolated {
            cancelPendingActivationKeyWindowFallback()
            let context = senderRelativeMainWindowContext(for: window)
            setActiveMainWindow(window)
            if let windowId = mainWindowId(from: window) {
                publishCmuxWindowLifecycle(
                    name: "window.keyed",
                    windowId: windowId,
                    origin: "appkit_key",
                    exactWindow: window,
                    allowTeardownRoute: false
                )
            }
            if let context {
                MainWindowKeyRegainRefresh.refresh(window: window, context: context)
            }
        }
    }

    func handleCmuxWindowResignedKey(_ note: Notification) {
        guard let window = note.object as? NSWindow else { return }
        MainActor.assumeIsolated {
            if let windowId = mainWindowId(from: window) {
                publishCmuxWindowLifecycle(
                    name: "window.unkeyed",
                    windowId: windowId,
                    origin: "appkit_key",
                    exactWindow: window,
                    allowTeardownRoute: false
                )
            }
        }
    }

    func publishCmuxWindowLifecycle(
        name: String,
        windowId: UUID,
        origin: String,
        exactWindow: NSWindow? = nil,
        allowTeardownRoute: Bool = true
    ) {
        let manager: TabManager?
        if let exactWindow {
            manager = contextForMainTerminalWindow(exactWindow, reindex: false)?.tabManager
                ?? recoverableMainWindowIdentity(forExactWindow: exactWindow)?.tabManager
        } else if allowTeardownRoute {
            manager = tabManagerForWindowTeardown(windowId: windowId)
        } else {
            manager = tabManagerFor(windowId: windowId)
        }
        let workspaceId = manager?.selectedTabId
        let selectedWorkspaceIndex = workspaceId.flatMap { selectedId in
            manager?.tabs.firstIndex(where: { $0.id == selectedId })
        }
        let window = mainWindow(for: windowId)
        CmuxEventBus.shared.publishWindowLifecycle(
            name: name,
            windowId: windowId,
            workspaceId: workspaceId,
            workspaceCount: manager?.tabs.count,
            selectedWorkspaceIndex: selectedWorkspaceIndex,
            isKeyWindow: window?.isKeyWindow,
            isMainWindow: window?.isMainWindow,
            origin: origin
        )
    }
}
