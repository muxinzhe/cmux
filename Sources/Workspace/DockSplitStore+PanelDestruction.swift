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
        if panels[panelId] is BrowserPanel {
            removeBrowserOpenTabSuggestion(panelId: panelId)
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
}
