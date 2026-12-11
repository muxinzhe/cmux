import Foundation

/// Shared tab-title action for UI, socket, agent hooks, restore and daemon reconciliation.
extension Workspace {
    @discardableResult
    func setPanelCustomTitle(
        panelId: UUID,
        title: String?,
        source: CustomTitleSource = .user,
        propagateToRemoteTmux: Bool = true,
        propagateToCloud: Bool = true,
        catalog: SurfaceCatalog? = nil
    ) -> Bool {
        let catalog = catalog ?? SurfaceCatalog.shared
        guard panels[panelId] != nil else { return false }
        let previousWorkspaceTitle = self.title
        defer {
            if self.title != previousWorkspaceTitle {
                owningTabManager?.panelCustomTitleDidReconcileWorkspaceTitle(self)
            }
        }
        let trimmed = title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let previous = panelCustomTitles[panelId]
        let previousSource = panelCustomTitleSources[panelId]
        _ = (propagateToCloud, catalog)
        if source == .auto {
            guard !trimmed.isEmpty else { return false }
            if previous != nil, (previousSource ?? .user) != .auto { return false }
        }
        var sameText = false
        if trimmed.isEmpty {
            guard previous != nil else { return false }
            panelCustomTitles.removeValue(forKey: panelId)
            panelCustomTitleSources.removeValue(forKey: panelId)
        } else {
            if previous == trimmed {
                panelCustomTitleSources[panelId] = source
                sameText = true
            } else {
                panelCustomTitles[panelId] = trimmed
                panelCustomTitleSources[panelId] = source
            }
        }

        applyFocusedPanelTitle(panelId: panelId)

        if sameText, source == .remote { return true }

        guard let panel = panels[panelId], let tabId = surfaceIdFromPanelId(panelId) else { return true }
        let baseTitle = panelTitles[panelId] ?? panel.displayTitle
        bonsplitController.updateTab(
            tabId,
            title: resolvedPanelTitle(panelId: panelId, fallback: baseTitle),
            hasCustomTitle: panelCustomTitles[panelId] != nil
        )
        // A remote tmux mirror tab rename propagates to `rename-window`.
        if propagateToRemoteTmux, isRemoteTmuxMirror {
            AppDelegate.shared?.remoteTmuxController.handleMirrorWindowRenamed(
                workspaceId: id, panelId: panelId, title: trimmed
            )
        }
        return true
    }

}
