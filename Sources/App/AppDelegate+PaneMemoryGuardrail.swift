import CmuxMemoryPressure
import Foundation

@MainActor
private final class UICacheMemoryPressureResponder: MemoryPressureResponder {
    let memoryPressureResponderID = "ui-icon-and-preview-caches"
    let memoryPressureMinimumSeverity: MemoryPressureSeverity = .warning
    let memoryPressurePriority = 15

    func shedMemory(for snapshot: MemoryPressureSnapshot) -> MemoryPressureShedResult {
        var count = 0
        count += VSCodeIconsRegistry.shared.clearBitmapCache()
        count += FileExplorerIconResolver.clearFinderIconCache()
        NativeMarkdownPreviewView.clearImageCache()
        return MemoryPressureShedResult(
            reclaimedItemCount: count,
            detail: "ui-icon-and-preview-caches"
        )
    }
}

extension AppDelegate {
    /// Starts the central memory-pressure monitor.
    ///
    /// The legacy per-pane runaway-memory guardrail timer (`PaneMemoryGuardrail`)
    /// had its user-facing UI removed in upstream #6614 and previously scanned
    /// every OS process every 4 seconds solely for DEBUG logs; cmuxlite skips
    /// starting that background poller to avoid constant CPU wakeups and ~1 MB
    /// of resident process-table cache.
    func startPaneMemoryGuardrailIfNeeded() {
        startMemoryPressureMonitorIfNeeded()
    }

    func paneMemoryGuardrailDescriptors() -> [PaneMemoryDescriptor] {
        paneMemoryGuardrailTabManagers().flatMap { manager in
            manager.tabs.flatMap { workspace in
                paneMemoryGuardrailDescriptors(in: workspace)
            }
        }
    }

    func startMemoryPressureMonitorIfNeeded() {
        let monitor = MemoryPressureMonitor.shared
        monitor.registry.register(
            RendererRealizationMemoryPressureResponder(
                controller: RendererRealizationController.shared
            )
        )
        if let notificationStore {
            monitor.registry.register(
                NotificationCacheMemoryPressureResponder(store: notificationStore)
            )
        }
        monitor.registry.register(UICacheMemoryPressureResponder())
        monitor.start()
    }

    private func paneMemoryGuardrailTabManagers() -> [TabManager] {
        var managers: [TabManager] = []
        var seen: Set<ObjectIdentifier> = []

        func append(_ manager: TabManager?) {
            guard let manager else { return }
            let id = ObjectIdentifier(manager)
            guard seen.insert(id).inserted else { return }
            managers.append(manager)
        }

        for context in mainWindowContexts.values {
            append(context.tabManager)
        }
        for route in recoverableMainWindowRoutes() {
            append(route.tabManager)
        }
        append(tabManager)
        return managers
    }

    private func paneMemoryGuardrailDescriptors(in workspace: Workspace) -> [PaneMemoryDescriptor] {
        workspace.panels.values.compactMap { panel in
            guard let terminalPanel = panel as? TerminalPanel else { return nil }
            let surface = terminalPanel.surface
            let hasLiveSurface = surface.hasLiveSurface
            let ttyName = hasLiveSurface ? surface.controllingTTYName()?
                .trimmingCharacters(in: .whitespacesAndNewlines)
                : nil
            return PaneMemoryDescriptor(
                workspaceId: workspace.id,
                panelId: terminalPanel.id,
                workspaceTitle: workspace.title,
                paneTitle: terminalPanel.displayTitle,
                ttyName: ttyName?.isEmpty == false ? ttyName : nil,
                foregroundPID: hasLiveSurface ? surface.foregroundProcessID() : nil
            )
        }
    }
}
