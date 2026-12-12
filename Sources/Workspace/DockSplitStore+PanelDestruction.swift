import Bonsplit
import Foundation

extension DockSplitStore {
    func setAgentLifecycle(key: String, panelId: UUID?, lifecycle: AgentHibernationLifecycleState) {
        _ = (key, panelId, lifecycle)
    }

    @discardableResult
    func clearAgentLifecycle(key: String, panelId: UUID? = nil) -> Bool {
        _ = (key, panelId)
        return false
    }

    func journalClosedAgentSessions(panelId: UUID) {
        _ = panelId
    }

    @discardableResult
    func discardPanelOwnershipAndClose(panelId: UUID) -> (any Panel)? {
        removeSurfaceMappings(forPanelId: panelId)
        return discardPanelStateAndClose(panelId: panelId)
    }

    @discardableResult
    func discardPanelStateAndClose(panelId: UUID) -> (any Panel)? {
        // A panel this Dock still owns is being closed, not handed to another
        // container (a transfer detaches it first).
        if panels[panelId] != nil {
            journalClosedAgentSessions(panelId: panelId)
        }
        panelCancellables[panelId]?.cancel()
        panelCancellables.removeValue(forKey: panelId)
        resolvedNotificationStore()?.clearNotifications(
            forTabId: workspaceId,
            surfaceId: panelId
        )
        TerminalController.shared.cleanupSurfaceState(
            surfaceIds: [panelId],
            workspaceID: workspaceId
        )
        removeDetachedSurfaceTransfer(forPanelID: panelId)
        terminalStartupRestoreCoordinator.discardPendingRestoreForPanelTeardown(
            panelID: panelId
        )
        manualUnreadPanelIds.remove(panelId)

        guard let panel = panels.removeValue(forKey: panelId) else { return nil }
        if let terminalPanel = panel as? TerminalPanel {
            terminalFontSizeChangeCoordinator?
                .terminalDidLeaveDock(
                    terminalPanel,
                    dock: self
                )
        }
        panel.close()
        return panel
    }

    @discardableResult
    func closePanel(
        _ panelId: UUID,
        force: Bool = false,
        recordsHistory: Bool = true
    ) -> Bool {
        guard let tabId = surfaceId(forPanelId: panelId) else { return false }
        if recordsHistory, !force {
            markDockCloseHistoryEligible(panelId: panelId)
        }
        if force { forceCloseDockTabIds.insert(tabId) }
        let closed = bonsplitController.closeTab(tabId)
        if force && !closed { forceCloseDockTabIds.remove(tabId) }
        if !closed,
           !pendingCloseConfirmDockTabIds.contains(tabId) {
            discardDockClosedPanelHistory(tabId: tabId)
        }
        return closed
    }
}

extension Workspace {
    func containsDockPane(_ paneId: UUID) -> Bool {
        _dockSplit?.containsPane(paneId) ?? false
    }

    func containsDockPanel(_ panelId: UUID) -> Bool {
        _dockSplit?.containsPanel(panelId) ?? false
    }

    var focusedDockPanelId: UUID? {
        _dockSplit?.focusedPanelId
    }

    @discardableResult
    func closeDockPanel(
        _ panelId: UUID,
        force: Bool = false,
        recordsHistory: Bool = true
    ) -> Bool {
        _dockSplit?.closePanel(
            panelId,
            force: force,
            recordsHistory: recordsHistory
        ) ?? false
    }

    @discardableResult
    func closeDockPanelAndClearNotifications(
        _ panelId: UUID,
        force: Bool = false,
        recordsHistory: Bool = true
    ) -> Bool {
        let closed = closeDockPanel(
            panelId,
            force: force,
            recordsHistory: recordsHistory
        )
        if closed {
            AppDelegate.shared?.notificationStore?.clearNotifications(
                forTabId: id,
                surfaceId: panelId
            )
        }
        return closed
    }
}
