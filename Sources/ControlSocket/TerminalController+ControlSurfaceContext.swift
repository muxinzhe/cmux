import AppKit
import Bonsplit
import CmuxControlSocket
import Foundation
import GhosttyKit

extension TerminalController {
    /// Socket error text extracted because `TerminalController.swift` sits at
    /// its file-length budget.
    nonisolated static var terminalSurfaceUnavailableSocketError: String {
        "ERROR: \(terminalSurfaceUnavailableMessage)"
    }
}

/// The surface-domain witnesses are the byte-faithful bodies of the former
/// `v2Surface*` / `v2DebugTerminals` dispatchers, minus the per-read `v2MainSync`
/// hop: the coordinator already runs on the main actor inside the socket-command
/// policy scope, so each hop would re-apply the identical thread-local
/// focus-allowance stack — a no-op.
///
/// App-coupled resolution (`resolveTabManager(routing:)`, `v2ResolveWindowId`, the
/// Bonsplit layout, surface creation/move, the Ghostty reads, the resume approval
/// flow, the `debug.terminals` table) stays here; the seam exposes only Sendable
/// snapshots, resolution enums, and one bridged ``JSONValue`` (`debug.terminals`).
/// Every blocking `NSAlert` and `String(localized:)` resolves here, in the app
/// bundle, so translations survive.
extension TerminalController: ControlSurfaceContext {
    func controlSurfaceRoutingResolvesTabManager(routing: ControlRoutingSelectors) -> Bool {
        resolveTabManager(routing: routing) != nil
    }

    /// The routing twin of the legacy `v2ResolveWorkspace(params:tabManager:)`.
    /// `internal` (not `private`) so the surface witnesses in the sibling
    /// `+ControlSurfaceContext2`/`3` files share it.
    func resolveSurfaceWorkspace(
        routing: ControlRoutingSelectors,
        tabManager: TabManager
    ) -> Workspace? {
        if let owner = routing.remoteRelayOwnerWorkspaceID {
            guard let workspace = tabManager.tabs.first(where: { $0.id == owner }),
                  remoteRelayTargetIsCurrent(routing: routing, workspace: workspace) else {
                return nil
            }
            return workspace
        }
        if let wsId = routing.workspaceID {
            guard !AppDelegate.isWindowDockRoutingId(wsId) else { return nil }
            return tabManager.tabs.first(where: { $0.id == wsId })
        }
        if let surfaceId = routing.surfaceID {
            if let workspace = tabManager.tabs.first(where: { $0.panels[surfaceId] != nil }) {
                return workspace
            }
            guard windowDockContainingPanel(surfaceId) == nil else { return nil }
            return tabManager.tabs.first(where: { $0.containsDockPanel(surfaceId) })
        }
        if let paneId = routing.paneID {
            if let located = v2LocatePane(paneId) {
                guard located.tabManager === tabManager else { return nil }
                return located.workspace
            }
            guard windowDockContainingPane(paneId) == nil else { return nil }
            if let located = locateDockPane(paneId), located.tabManager === tabManager {
                return located.workspace
            }
        }
        guard let wsId = tabManager.selectedTabId else { return nil }
        return tabManager.tabs.first(where: { $0.id == wsId })
    }

    /// Converts an app resume-binding snapshot (after `applyingStoredApproval`) into
    /// the seam value type, byte-faithful to `v2SurfaceResumeBindingPayload`.
    /// `internal` (not `private`) so the resume witnesses in the sibling
    /// `+ControlSurfaceContext3` file share it.
    func controlResumeBinding(
        from binding: SurfaceResumeBindingSnapshot?
    ) -> ControlSurfaceResumeBinding? {
        _ = binding
        return nil
    }

    func controlSurfaceResumeSet(
        routing: ControlRoutingSelectors,
        explicitTargetID: UUID?,
        hasResolvedWindowID: Bool,
        inputs: ControlSurfaceResumeSetInputs
    ) -> ControlSurfaceResumeResolution {
        _ = (routing, explicitTargetID, hasResolvedWindowID, inputs)
        return .surfaceNotFound
    }

    func controlSurfaceResumeGet(
        routing: ControlRoutingSelectors,
        explicitTargetID: UUID?,
        hasResolvedWindowID: Bool,
        claimCheckpointID: String?,
        claimSource: String?,
        claimUpdatedAt: Double?
    ) -> ControlSurfaceResumeResolution {
        _ = (routing, explicitTargetID, hasResolvedWindowID, claimCheckpointID, claimSource, claimUpdatedAt)
        return .surfaceNotFound
    }

    func controlSurfaceResumeClear(
        routing: ControlRoutingSelectors,
        explicitTargetID: UUID?,
        hasResolvedWindowID: Bool,
        expectedCheckpointID: String?,
        expectedSource: String?,
        expectedUpdatedAt: Double?,
        agentSessionEnded: Bool
    ) -> ControlSurfaceResumeResolution {
        _ = (routing, explicitTargetID, hasResolvedWindowID, expectedCheckpointID, expectedSource, expectedUpdatedAt, agentSessionEnded)
        return .surfaceNotFound
    }

    nonisolated func controlFeedInvalidJumpMessage() -> String {
        "Feed is not available in cmuxlite"
    }

    nonisolated func controlFeedResolvePossibleSurfaceAsync(workstreamID: String) async -> Bool {
        _ = workstreamID
        return false
    }

    nonisolated func controlFeedResolvePossibleSurface(workstreamID: String) -> Bool {
        _ = workstreamID
        return false
    }

    @MainActor
    func controlFeedSnapshotItems(pendingOnly: Bool) -> [JSONValue] {
        _ = pendingOnly
        return []
    }

    // MARK: - list

    func controlSurfaceList(routing: ControlRoutingSelectors) -> ControlSurfaceListSnapshot? {
        guard let tabManager = resolveTabManager(routing: routing) else {
            return nil
        }
        if let dock = windowDockForRouting(routing, tabManager: tabManager) {
            return controlSimulatorAwareDockSurfaceList(dock: dock, tabManager: tabManager)
        }
        guard let ws = resolveSurfaceWorkspace(routing: routing, tabManager: tabManager) else { return nil }

        let summaries = controlSurfaceSummaries(workspace: ws).filter { summary in
            guard let owner = routing.remoteRelayOwnerWorkspaceID else { return true }
            return remoteRelaySurfaceIsOwnedByWorkspace(
                summary.surfaceID,
                workspace: ws,
                ownerWorkspaceID: owner
            )
        }
        return ControlSurfaceListSnapshot(
            workspaceID: ws.id,
            windowID: v2ResolveWindowId(tabManager: tabManager),
            surfaces: summaries + (routing.remoteRelayOwnerWorkspaceID == nil
                ? controlTopologyDocks(workspace: ws, tabManager: tabManager)
                    .flatMap { controlSimulatorAwareDockSurfaceSummaries(dock: $0) }
                : [])
        )
    }

    private func controlSimulatorAwareDockSurfaceList(
        dock: DockSplitStore,
        tabManager: TabManager
    ) -> ControlSurfaceListSnapshot {
        return ControlSurfaceListSnapshot(
            workspaceID: dock.workspaceId,
            windowID: dockResultWindowId(for: dock, tabManager: tabManager),
            surfaces: controlSimulatorAwareDockSurfaceSummaries(dock: dock)
        )
    }

    private func controlSimulatorAwareDockSurfaceSummaries(
        dock: DockSplitStore
    ) -> [ControlSurfaceSummary] {
        controlDockSurfaceSummaries(dock: dock)
    }

    // MARK: - current

    func controlSurfaceCurrent(routing: ControlRoutingSelectors) -> ControlSurfaceCurrentSnapshot? {
        guard let tabManager = resolveTabManager(routing: routing) else {
            return nil
        }
        if let dock = windowDockForRouting(routing, tabManager: tabManager) {
            let surfaceId = dock.focusedPanelId ?? orderedPanels(in: dock).first?.id
            let paneId = surfaceId.flatMap { dock.paneId(forPanelId: $0)?.id }
            return ControlSurfaceCurrentSnapshot(
                windowID: dockResultWindowId(for: dock, tabManager: tabManager),
                workspaceID: dock.workspaceId,
                paneID: paneId,
                surfaceID: surfaceId,
                surfaceTypeRawValue: surfaceId.flatMap { dock.panels[$0]?.panelType.rawValue }
            )
        }
        guard let ws = resolveSurfaceWorkspace(routing: routing, tabManager: tabManager) else { return nil }
        let containerPanelID: UUID?
        if let owner = routing.remoteRelayOwnerWorkspaceID {
            containerPanelID = ws.activeRemoteTerminalSurfaceIds
                .sorted { $0.uuidString < $1.uuidString }
                .first {
                    remoteRelaySurfaceIsOwnedByWorkspace(
                        $0,
                        workspace: ws,
                        ownerWorkspaceID: owner
                    )
                }
        } else {
            containerPanelID = ws.focusedPanelId ?? orderedPanels(in: ws).first?.id
        }
        let projection = containerPanelID.flatMap {
            ws.controlSurfaceProjection(forContainerPanelID: $0)
        }
        return ControlSurfaceCurrentSnapshot(
            windowID: v2ResolveWindowId(tabManager: tabManager),
            workspaceID: ws.id,
            paneID: projection?.paneID,
            surfaceID: projection?.surfaceID,
            surfaceTypeRawValue: projection?.panel.panelType.rawValue
        )
    }

    // MARK: - health

    func controlSurfaceHealth(routing: ControlRoutingSelectors) -> ControlSurfaceHealthSnapshot? {
        guard let tabManager = resolveTabManager(routing: routing) else {
            return nil
        }
        if let dock = windowDockForRouting(routing, tabManager: tabManager) {
            let items: [ControlSurfaceHealthEntry] = orderedPanels(in: dock).map { panel in
                controlSurfaceHealthEntry(
                    for: panel,
                    terminalTarget: dock.controlSocketTerminalTarget(for: panel.id)
                )
            }
            return ControlSurfaceHealthSnapshot(
                workspaceID: dock.workspaceId,
                windowID: dockResultWindowId(for: dock, tabManager: tabManager),
                surfaces: items
            )
        }
        guard let ws = resolveSurfaceWorkspace(routing: routing, tabManager: tabManager) else { return nil }
        let items: [ControlSurfaceHealthEntry] = controlSurfacePanels(workspace: ws).map { panel in
            controlSurfaceHealthEntry(
                for: panel,
                terminalTarget: ws.controlSocketTerminalTarget(for: panel.id)
            )
        }
        return ControlSurfaceHealthSnapshot(
            workspaceID: ws.id,
            windowID: v2ResolveWindowId(tabManager: tabManager),
            surfaces: items
        )
    }

    // MARK: - focus

    func controlSurfaceJumpToLastPrompt() -> ControlSurfaceFocusResolution? {
        guard let app = AppDelegate.shared, let target = app.jumpToLastPrompt() else { return nil }
        return .focused(
            windowID: v2ResolveWindowId(tabManager: app.tabManagerFor(tabId: target.workspaceId)),
            workspaceID: target.workspaceId,
            surfaceID: target.panelId
        )
    }

    func controlSurfaceFocus(
        routing: ControlRoutingSelectors,
        surfaceID: UUID
    ) -> ControlSurfaceFocusResolution {
        guard let tabManager = resolveTabManager(routing: routing) else {
            return .tabManagerUnavailable
        }
        if let windowDock = windowDockContainingPanel(surfaceID) {
            // An explicit window_id or Dock-owner workspace_id naming a
            // different window's Dock fails closed.
            if windowDockMismatchesExplicitSelectors(routing, dock: windowDock, aliasTabManager: tabManager) {
                return .surfaceNotFound(surfaceID)
            }
            guard focusAndRevealWindowDock(for: windowDock, fallback: tabManager) else {
                return .dockUnavailable(message: dockFocusUnavailableMessage())
            }
            windowDock.focusPanelFromDockInteraction(surfaceID, window: nil)
            return .focused(
                windowID: windowDock.workspaceId,
                workspaceID: windowDock.workspaceId,
                surfaceID: surfaceID
            )
        }
        guard let ws = resolveSurfaceWorkspace(routing: routing, tabManager: tabManager) else {
            return .workspaceNotFound
        }
        let isWorkspaceSurface = ws.panels[surfaceID] != nil
        if ws.containsDockPanel(surfaceID) {
            // Workspace-scoped Docks are retained only for compatibility and
            // have no renderable owner. Revealing the window Dock would expose
            // a different store, so explicit focus must fail closed.
            return .dockUnavailable(message: dockUnavailableMessage())
        }
        guard isWorkspaceSurface else {
            return .surfaceNotFound(surfaceID)
        }
        if let windowId = v2ResolveWindowId(tabManager: tabManager) {
            _ = AppDelegate.shared?.focusMainWindow(windowId: windowId)
            setActiveTabManager(tabManager)
        }
        // Record explicit intent before selection schedules focus restoration.
        tabManager.focusTab(ws.id, surfaceId: surfaceID, suppressFlash: true)
        return .focused(
            windowID: v2ResolveWindowId(tabManager: tabManager),
            workspaceID: ws.id,
            surfaceID: surfaceID
        )
    }

    // MARK: - Control Topology Helpers

    func controlTabManager(surfaceID: UUID) -> TabManager? {
        AppDelegate.shared?.locateSurface(surfaceId: surfaceID)?.tabManager
            ?? locateDockSurface(surfaceID)?.tabManager
    }

    func controlTabManager(paneID: UUID) -> TabManager? {
        v2LocatePane(paneID)?.tabManager
            ?? locateDockPane(paneID)?.tabManager
    }

    func controlSurfaceReorder(
        surfaceID: UUID,
        inputs: ControlSurfaceReorderInputs,
        requestedFocus: Bool
    ) -> ControlSurfaceReorderResolution {
        let focus = v2FocusAllowed(requested: requestedFocus)
        guard let tabManager = controlTabManager(surfaceID: surfaceID),
              let ws = tabManager.tabs.first(where: {
                  $0.controlReorderContainerPanelID(for: surfaceID) != nil
              }),
              let sourcePanelID = ws.controlReorderContainerPanelID(for: surfaceID),
              let sourcePane = ws.paneId(forPanelId: sourcePanelID),
              let windowID = v2ResolveWindowId(tabManager: tabManager) else {
            return .surfaceNotFound(surfaceID)
        }

        let targetIndex: Int
        if let index = inputs.index {
            guard let currentIndex = ws.indexInPane(forPanelId: sourcePanelID) else { return .reorderFailed }
            targetIndex = index > currentIndex ? index + 1 : index
        } else if let beforeSurfaceID = inputs.beforeSurfaceID {
            guard let anchorPanelID = ws.controlReorderContainerPanelID(for: beforeSurfaceID),
                  let anchorPane = ws.paneId(forPanelId: anchorPanelID),
                  anchorPane == sourcePane,
                  let anchorIndex = ws.indexInPane(forPanelId: anchorPanelID) else {
                return .anchorNotInSamePane
            }
            targetIndex = anchorIndex
        } else if let afterSurfaceID = inputs.afterSurfaceID {
            guard let anchorPanelID = ws.controlReorderContainerPanelID(for: afterSurfaceID),
                  let anchorPane = ws.paneId(forPanelId: anchorPanelID),
                  anchorPane == sourcePane,
                  let anchorIndex = ws.indexInPane(forPanelId: anchorPanelID) else {
                return .anchorNotInSamePane
            }
            targetIndex = anchorIndex + 1
        } else {
            return .reorderFailed
        }

        guard ws.reorderSurface(panelId: sourcePanelID, toIndex: targetIndex, focus: focus) else {
            return .reorderFailed
        }
        return .reordered(
            windowID: windowID,
            workspaceID: ws.id,
            paneID: sourcePane.id,
            surfaceID: surfaceID
        )
    }

    func controlPaneList(
        workspace: Workspace,
        tabManager: TabManager
    ) -> ControlPaneListSnapshot {
        let snapshot = workspace.bonsplitController.layoutSnapshot()
        return ControlPaneListSnapshot(
            workspaceID: workspace.id,
            windowID: v2ResolveWindowId(tabManager: tabManager),
            panes: controlPaneSummaries(workspace: workspace, snapshot: snapshot),
            containerWidth: snapshot.containerFrame.width,
            containerHeight: snapshot.containerFrame.height
        )
    }

    func controlPaneSummaries(
        workspace: Workspace,
        snapshot: LayoutSnapshot
    ) -> [ControlPaneSummary] {
        let focusedPaneId = workspace.bonsplitController.focusedPaneId
        let geometryByPaneId = Dictionary(
            snapshot.panes.map { ($0.paneId, $0.frame) },
            uniquingKeysWith: { first, _ in first }
        )
        return workspace.bonsplitController.allPaneIds.compactMap { paneID -> ControlPaneSummary? in
            let tabs = workspace.bonsplitController.tabs(inPane: paneID)
            let panelIDs = tabs.compactMap { workspace.panelIdFromSurfaceId($0.id) }
            guard !panelIDs.isEmpty else { return nil }
            let selectedPanelID = workspace.bonsplitController
                .selectedTab(inPane: paneID)
                .flatMap { workspace.panelIdFromSurfaceId($0.id) }
            let frame = geometryByPaneId[paneID.id.uuidString].map {
                ControlPanePixelFrame(x: $0.x, y: $0.y, width: $0.width, height: $0.height)
            }
            return ControlPaneSummary(
                paneID: paneID.id,
                isFocused: paneID == focusedPaneId && selectedPanelID != nil,
                surfaceIDs: panelIDs,
                selectedSurfaceID: selectedPanelID,
                pixelFrame: frame,
                gridSize: selectedPanelID
                    .flatMap { workspace.terminalPanel(for: $0) }
                    .flatMap { controlGridSize(panel: $0) }
            )
        }
    }

    private func controlGridSize(panel: TerminalPanel) -> ControlPaneGridSize? {
        guard panel.surface.hasLiveSurface, let surface = panel.surface.surface else { return nil }
        let size = ghostty_surface_size(surface)
        guard size.columns > 0, size.rows > 0 else { return nil }
        let cellPoints = panel.surface.cellSizePoints()
        return ControlPaneGridSize(
            columns: Int(size.columns),
            rows: Int(size.rows),
            cellWidthPx: Int(size.cell_width_px),
            cellHeightPx: Int(size.cell_height_px),
            cellWidthPoints: cellPoints.map { Double($0.width) },
            cellHeightPoints: cellPoints.map { Double($0.height) }
        )
    }

    func controlPaneSurfaces(
        workspace: Workspace,
        paneID requestedPaneID: UUID?,
        tabManager: TabManager
    ) -> ControlPaneSurfacesSnapshot? {
        let paneID: PaneID?
        if let requestedPaneID {
            paneID = workspace.bonsplitController.allPaneIds.first(where: {
                $0.id == requestedPaneID
            })
        } else {
            paneID = workspace.bonsplitController.focusedPaneId
        }
        guard let paneID else { return nil }
        let selectedTab = workspace.bonsplitController.selectedTab(inPane: paneID)
        let surfaces = workspace.bonsplitController.tabs(inPane: paneID).compactMap {
            tab -> ControlPaneSurfaceSummary? in
            guard let panelID = workspace.panelIdFromSurfaceId(tab.id) else {
                return nil
            }
            let panel = workspace.panels[panelID]
            return ControlPaneSurfaceSummary(
                surfaceID: panelID,
                title: tab.title,
                typeRawValue: panel?.panelType.rawValue,
                isSelected: tab.id == selectedTab?.id
            )
        }
        guard !surfaces.isEmpty else { return nil }
        return ControlPaneSurfacesSnapshot(
            workspaceID: workspace.id,
            paneID: paneID.id,
            windowID: v2ResolveWindowId(tabManager: tabManager),
            surfaces: surfaces
        )
    }

    func controlPaneFocus(
        workspace: Workspace,
        paneID requestedPaneID: UUID,
        tabManager: TabManager
    ) -> ControlPaneFocusResolution {
        guard let paneID = workspace.bonsplitController.allPaneIds.first(where: {
            $0.id == requestedPaneID
        }) else {
            return .paneNotFound(requestedPaneID)
        }
        if let windowID = v2ResolveWindowId(tabManager: tabManager) {
            _ = AppDelegate.shared?.focusMainWindow(windowId: windowID)
            setActiveTabManager(tabManager)
        }
        if tabManager.selectedTabId != workspace.id {
            tabManager.selectWorkspace(workspace)
        }
        workspace.bonsplitController.focusPane(paneID)
        return .focused(
            windowID: v2ResolveWindowId(tabManager: tabManager),
            workspaceID: workspace.id,
            paneID: paneID.id
        )
    }

    func controlSurfaceSummaries(workspace: Workspace) -> [ControlSurfaceSummary] {
        var paneByPanelID: [UUID: UUID] = [:]
        var indexInPaneByPanelID: [UUID: Int] = [:]
        var selectedInPaneByPanelID: [UUID: Bool] = [:]
        for paneID in workspace.bonsplitController.allPaneIds {
            let tabs = workspace.bonsplitController.tabs(inPane: paneID)
            let selected = workspace.bonsplitController.selectedTab(inPane: paneID)
            for (index, tab) in tabs.enumerated() {
                guard let panelID = workspace.panelIdFromSurfaceId(tab.id) else { continue }
                paneByPanelID[panelID] = paneID.id
                indexInPaneByPanelID[panelID] = index
                selectedInPaneByPanelID[panelID] = tab.id == selected?.id
            }
        }

        return orderedPanels(in: workspace).map { panel in
            let terminalPanel = panel as? TerminalPanel
            return ControlSurfaceSummary(
                surfaceID: panel.id,
                typeRawValue: panel.panelType.rawValue,
                title: workspace.panelTitle(panelId: panel.id) ?? panel.displayTitle,
                isFocused: panel.id == workspace.focusedPanelId,
                paneID: paneByPanelID[panel.id],
                indexInPane: indexInPaneByPanelID[panel.id],
                selectedInPane: selectedInPaneByPanelID[panel.id],
                developerToolsVisible: (panel as? BrowserPanel)?.isDeveloperToolsVisible(),
                requestedWorkingDirectory: terminalPanel.flatMap {
                    v2NonEmptyString($0.requestedWorkingDirectory)
                },
                initialCommand: terminalPanel.flatMap {
                    v2NonEmptyString($0.surface.debugInitialCommand())
                },
                tmuxStartCommand: terminalPanel.flatMap {
                    v2NonEmptyString($0.surface.debugTmuxStartCommand())
                },
                isTerminal: terminalPanel != nil,
                resumeBinding: terminalPanel != nil
                    ? controlResumeBinding(from: workspace.surfaceResumeBinding(panelId: panel.id))
                    : nil,
                renderHealthRawValue: terminalPanel?.surface.renderHealth.rawValue
            )
        }
    }

    func controlSurfacePanels(workspace: Workspace) -> [any Panel] {
        orderedPanels(in: workspace)
    }
}
