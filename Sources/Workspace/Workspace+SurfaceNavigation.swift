import Bonsplit
import CmuxPanes
import CmuxWorkspaces
import Foundation
import GhosttyKit

/// Surface navigation and sidebar status helpers extracted from `Workspace.swift`, which sits at its file-length budget.
extension Workspace {
    /// Moves keyboard focus through the rendered pane hierarchy.
    @discardableResult
    func moveFocus(direction: NavigationDirection) -> Bool {
        if layoutMode == .canvas {
            return moveCanvasFocus(direction: direction)
        }

        let previousFocusedPanelId = focusedPanelId
        let previousFocusedPaneId = bonsplitController.focusedPaneId
        if let previousFocusedPanelId, let previous = panels[previousFocusedPanelId] {
            previous.unfocus()
        }

        bonsplitController.navigateFocus(direction: direction)
        if let paneId = bonsplitController.focusedPaneId,
           let tabId = bonsplitController.selectedTab(inPane: paneId)?.id {
            applyTabSelection(tabId: tabId, inPane: paneId)
        }
        return previousFocusedPanelId != focusedPanelId ||
            previousFocusedPaneId != bonsplitController.focusedPaneId
    }

    /// Moves the focused surface into another pane, optionally creating a
    /// directional split when no adjacent pane exists.
    @discardableResult
    func moveFocusedSurface(
        to movement: SurfacePaneMovement,
        allowMissingDestinationSplit: Bool = true
    ) -> Bool {
        guard let panelId = focusedPanelId else { return false }
        return moveSurface(
            panelId: panelId,
            to: movement,
            allowMissingDestinationSplit: allowMissingDestinationSplit
        )
    }

    /// Moves a surface through the same ownership-transfer path used by
    /// same-workspace drag and drop.
    @discardableResult
    func moveSurface(
        panelId: UUID,
        to movement: SurfacePaneMovement,
        allowMissingDestinationSplit: Bool = true
    ) -> Bool {
        guard layoutMode != .canvas,
              panels[panelId] != nil,
              let sourcePaneId = paneId(forPanelId: panelId) else {
            return false
        }

        let destinationPaneId = destinationPane(
            from: sourcePaneId,
            for: movement
        )
        let directionalSplit = allowMissingDestinationSplit
            ? directionalSplit(for: movement)
            : nil
        guard destinationPaneId != nil || directionalSplit != nil else {
            return false
        }

        let zoomedPaneId = bonsplitController.zoomedPaneId
        if zoomedPaneId != nil {
            clearSplitZoom()
        }

        let didMove: Bool
        if let destinationPaneId {
            didMove = moveSurface(
                panelId: panelId,
                toPane: destinationPaneId,
                atIndex: insertionIndexAfterSelectedSurface(in: destinationPaneId),
                focus: true
            )
        } else if let directionalSplit,
                  let tabId = surfaceIdFromPanelId(panelId),
                  let newPaneId = splitPaneMovingTab(
                      sourcePaneId,
                      orientation: directionalSplit.orientation,
                      movingTab: tabId,
                      insertFirst: directionalSplit.insertFirst,
                      focusIntent: .activateMovedTab
                  ) {
            bonsplitController.focusPane(newPaneId)
            bonsplitController.selectTab(tabId)
            focusPanel(panelId)
            didMove = true
        } else {
            didMove = false
        }

        if !didMove, let zoomedPaneId {
            _ = bonsplitController.togglePaneZoom(inPane: zoomedPaneId)
        }
        return didMove
    }

    private func destinationPane(
        from sourcePaneId: PaneID,
        for movement: SurfacePaneMovement
    ) -> PaneID? {
        if let direction = directionalSplit(for: movement)?.direction {
            return bonsplitController.adjacentPane(
                to: sourcePaneId,
                direction: direction
            )
        }

        let orderedPaneIds = spatiallyOrderedPaneIds
        guard orderedPaneIds.count > 1,
              let sourceIndex = orderedPaneIds.firstIndex(of: sourcePaneId.id) else {
            return nil
        }
        let offset = movement == .previous ? -1 : 1
        let destinationIndex = (
            sourceIndex + offset + orderedPaneIds.count
        ) % orderedPaneIds.count
        let destinationID = orderedPaneIds[destinationIndex]
        return bonsplitController.allPaneIds.first { $0.id == destinationID }
    }

    private func directionalSplit(
        for movement: SurfacePaneMovement
    ) -> (
        direction: NavigationDirection,
        orientation: SplitOrientation,
        insertFirst: Bool
    )? {
        switch movement {
        case .left: (.left, .horizontal, true)
        case .right: (.right, .horizontal, false)
        case .up: (.up, .vertical, true)
        case .down: (.down, .vertical, false)
        case .previous, .next: nil
        }
    }

    private func insertionIndexAfterSelectedSurface(in paneId: PaneID) -> Int {
        let destinationTabs = bonsplitController.tabs(inPane: paneId)
        guard let selectedTabId = bonsplitController.selectedTab(inPane: paneId)?.id,
              let selectedIndex = destinationTabs.firstIndex(where: {
                  $0.id == selectedTabId
              }) else {
            return destinationTabs.count
        }
        return selectedIndex + 1
    }

    /// Notification unread lookup for sidebar surface indicators.
    func hasUnreadNotification(panelId: UUID) -> Bool {
        AppDelegate.shared?.notificationStore?.hasUnreadNotification(forTabId: id, surfaceId: panelId) ?? false
    }

    /// Surface-kind mapping used by workspace state snapshots.
    func surfaceKind(for panel: any Panel) -> String {
        Self.surfaceKind(for: panel.panelType)
    }

    /// Surface-kind mapping used by snapshots and mobile mapping parity tests.
    static func surfaceKind(for panelType: PanelType) -> String {
        switch panelType {
        case .terminal:
            return SurfaceKind.terminal.rawValue
        case .browser:
            return SurfaceKind.browser.rawValue
        case .markdown:
            return SurfaceKind.markdown.rawValue
        case .filePreview:
            return SurfaceKind.filePreview.rawValue
        case .rightSidebarTool:
            return SurfaceKind.rightSidebarTool.rawValue
        case .customSidebar:
            return SurfaceKind.customSidebar.rawValue
        case .simulator:
            return SurfaceKind.simulator.rawValue
        case .agentSession:
            return SurfaceKind.agentSession.rawValue
        case .project:
            return SurfaceKind.project.rawValue
        case .extensionBrowser:
            return SurfaceKind.extensionBrowser.rawValue
        case .workspaceTodo:
            return SurfaceKind.todo.rawValue
        case .coderouterGuide:
            return SurfaceKind.coderouterGuide.rawValue
        case .notifications:
            return SurfaceKind.notifications.rawValue
        case .cloudVMLoading:
            return SurfaceKind.cloudVMLoading.rawValue
        case .mobilePairing:
            return SurfaceKind.mobilePairing.rawValue
        case .accountSignIn:
            return SurfaceKind.accountSignIn.rawValue
        case .cloudVPNSetup:
            return SurfaceKind.cloudVPNSetup.rawValue
        case .chief:
            return SurfaceKind.chief.rawValue
        }
    }

    /// Select the next surface in the currently focused split pane, or in
    /// workspace Canvas order when Canvas layout is active.
    func selectNextSurface() {
        if layoutMode == .canvas {
            _ = selectAdjacentCanvasTab(offset: 1)
            return
        }
        bonsplitController.selectNextTab()

        if let paneId = bonsplitController.focusedPaneId,
           let tabId = bonsplitController.selectedTab(inPane: paneId)?.id {
            applyTabSelection(tabId: tabId, inPane: paneId)
        }
    }

    /// Select the previous surface in the currently focused split pane, or in
    /// workspace Canvas order when Canvas layout is active.
    func selectPreviousSurface() {
        if layoutMode == .canvas {
            _ = selectAdjacentCanvasTab(offset: -1)
            return
        }
        bonsplitController.selectPreviousTab()

        if let paneId = bonsplitController.focusedPaneId,
           let tabId = bonsplitController.selectedTab(inPane: paneId)?.id {
            applyTabSelection(tabId: tabId, inPane: paneId)
        }
    }

    /// Cycles focus to the next or previous split pane in tree order, wrapping at the ends.
    @discardableResult
    func cycleFocus(forward: Bool) -> Bool {
        guard layoutMode != .canvas else { return false }

        guard let targetPaneId = PaneCycleNavigator().targetPane(
            orderedPaneIds: spatiallyOrderedPaneIds,
            livePaneIds: bonsplitController.allPaneIds,
            focusedPaneId: bonsplitController.focusedPaneId,
            forward: forward
        ) else { return false }

        focusSplitPane(targetPaneId)
        return true
    }

    /// Focuses split pane `number` (1…9) in the tree order `cycleFocus`
    /// walks; 9 picks the last pane, as Cmd+9 does for workspaces.
    @discardableResult
    func focusPane(number: Int) -> Bool {
        guard layoutMode != .canvas else { return false }
        var livePanes: [UUID: PaneID] = [:]
        for paneId in bonsplitController.allPaneIds { livePanes[paneId.id] = paneId }
        let orderedPanes = spatiallyOrderedPaneIds.compactMap { livePanes[$0] }
        let index = number == 9 ? orderedPanes.count - 1 : number - 1
        guard orderedPanes.indices.contains(index) else { return false }
        if orderedPanes[index] != bonsplitController.focusedPaneId {
            focusSplitPane(orderedPanes[index])
        }
        return true
    }

    private func focusSplitPane(_ targetPaneId: PaneID) {
        if let previousPanelId = focusedPanelId,
           let previousPanel = panels[previousPanelId] {
            previousPanel.unfocus()
        }

        bonsplitController.focusPane(targetPaneId)

        if let paneId = bonsplitController.focusedPaneId,
           let tabId = bonsplitController.selectedTab(inPane: paneId)?.id {
            applyTabSelection(tabId: tabId, inPane: paneId)
        }
    }

    /// Moves the selected surface within its focused split or Canvas pane
    /// without wrapping.
    @discardableResult
    func moveSelectedSurface(by offset: Int) -> Bool {
        if layoutMode == .canvas {
            guard let focusedPanelId else { return false }
            return reorderSurface(panelId: focusedPanelId, by: offset)
        }
        guard let paneId = bonsplitController.focusedPaneId,
              let selectedTab = bonsplitController.selectedTab(inPane: paneId),
              let panelId = panelIdFromSurfaceId(selectedTab.id) else { return false }
        return reorderSurface(panelId: panelId, by: offset)
    }

    /// Reorders one surface by a relative final-position offset in the
    /// current layout's authoritative tab model.
    @discardableResult
    func reorderSurface(panelId: UUID, by offset: Int) -> Bool {
        if layoutMode == .canvas {
            let previousRevision = canvasModel.revision
            guard canvasModel.reorderPanel(panelId, by: offset) else { return false }
            if canvasModel.revision != previousRevision {
                canvasModel.viewport?.modelDidChangeExternally(animated: false)
            }
            return true
        }
        guard let paneId = paneId(forPanelId: panelId),
              let tabId = surfaceIdFromPanelId(panelId) else { return false }
        let tabs = bonsplitController.tabs(inPane: paneId)
        guard let currentIndex = tabs.firstIndex(where: { $0.id == tabId }), !tabs.isEmpty else { return false }
        let finalIndex = min(max(currentIndex + offset, tabs.startIndex), tabs.index(before: tabs.endIndex))
        guard finalIndex != currentIndex else { return true }
        let insertionIndex = finalIndex > currentIndex ? finalIndex + 1 : finalIndex
        return reorderSurface(panelId: panelId, toIndex: insertionIndex)
    }

    /// Select a surface by index in the currently focused split pane, or in
    /// workspace Canvas order when Canvas layout is active.
    func selectSurface(at index: Int) {
        if layoutMode == .canvas {
            _ = selectCanvasTab(at: index)
            return
        }
        guard let focusedPaneId = bonsplitController.focusedPaneId else { return }
        let tabs = bonsplitController.tabs(inPane: focusedPaneId)
        guard tabs.indices.contains(index) else { return }
        bonsplitController.selectTab(tabs[index].id)

        if let tabId = bonsplitController.selectedTab(inPane: focusedPaneId)?.id {
            applyTabSelection(tabId: tabId, inPane: focusedPaneId)
        }
    }

    /// Select the last surface in the currently focused split pane, or in
    /// workspace Canvas order when Canvas layout is active.
    func selectLastSurface() {
        if layoutMode == .canvas {
            _ = selectLastCanvasTab()
            return
        }
        guard let focusedPaneId = bonsplitController.focusedPaneId else { return }
        let tabs = bonsplitController.tabs(inPane: focusedPaneId)
        guard let last = tabs.last else { return }
        bonsplitController.selectTab(last.id)

        if let tabId = bonsplitController.selectedTab(inPane: focusedPaneId)?.id {
            applyTabSelection(tabId: tabId, inPane: focusedPaneId)
        }
    }

    @discardableResult
    func reorderSurface(panelId: UUID, toIndex index: Int, focus: Bool = true) -> Bool {
        guard let tabId = surfaceIdFromPanelId(panelId) else { return false }
        guard bonsplitController.reorderTab(tabId, toIndex: index) else { return false }
        if focus, let paneId = paneId(forPanelId: panelId) {
            applyTabSelection(tabId: tabId, inPane: paneId)
        } else {
            scheduleFocusReconcile()
        }
        scheduleTerminalGeometryReconcile()
        return true
    }

    func repairDraggedTabPlaceholder(in originalPane: PaneID, movedTabPane: PaneID, orientation: SplitOrientation) {
        _ = (movedTabPane, orientation)
        let controller = bonsplitController
        let originalTabs = controller.tabs(inPane: originalPane)
        let placeholderTabs = originalTabs.filter { panelIdFromSurfaceId($0.id) == nil }
        if let replacementTab = placeholderTabs.first {
            let inheritedConfig = inheritedTerminalConfig(inPane: originalPane)
            let replacementPanel = TerminalPanel(
                workspaceId: id,
                context: GHOSTTY_SURFACE_CONTEXT_SPLIT,
                configTemplate: inheritedConfig,
                portOrdinal: portOrdinal,
                additionalEnvironment: startupEnvironmentMergingWorkspaceEnvironment([:])
            )
            configureNewTerminalPanel(replacementPanel)
            panels[replacementPanel.id] = replacementPanel
            panelTitles[replacementPanel.id] = replacementPanel.displayTitle
            bindSurface(replacementTab.id, toPanelId: replacementPanel.id)

            bonsplitController.updateTab(
                replacementTab.id,
                title: replacementPanel.displayTitle,
                icon: .some(replacementPanel.displayIcon),
                iconImageData: .some(nil),
                kind: .some(SurfaceKind.terminal.rawValue),
                hasCustomTitle: false,
                isDirty: replacementPanel.isDirty,
                showsNotificationBadge: false,
                isLoading: false,
                isPinned: false
            )
            rememberTerminalConfigInheritanceSource(replacementPanel)
            publishCmuxSurfaceCreated(replacementPanel.id, paneId: originalPane, kind: "terminal", origin: "placeholder_repair", focused: false)

            for extraPlaceholder in placeholderTabs.dropFirst() {
                bonsplitController.closeTab(extraPlaceholder.id)
            }
        } else {
            _ = newTerminalSurface(inPane: originalPane, focus: false)
            for tab in controller.tabs(inPane: originalPane) {
                if panelIdFromSurfaceId(tab.id) == nil {
                    bonsplitController.closeTab(tab.id)
                }
            }
        }
    }
}
