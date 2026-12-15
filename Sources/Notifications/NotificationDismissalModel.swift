import Foundation

enum NotificationDismissalContext: Equatable, Sendable {
    case activeFocus
    case explicitWorkspaceResume
    case terminalInteraction
    case directInteraction
}

@MainActor
protocol NotificationDismissalHosting: AnyObject {
    func isNotificationTargetSelected(workspaceId: UUID, surfaceId: UUID?) -> Bool
    var isAppActive: Bool { get }
    var hasNotificationStore: Bool { get }
    func storeHasDismissibleState(workspaceId: UUID) -> Bool
    func workspaceHasDismissiblePanelState(workspaceId: UUID) -> Bool
    func focusedPanelId(in workspaceId: UUID) -> UUID?
    func focusedSurfaceId(in workspaceId: UUID) -> UUID?
    var suppressOnlyFocusedSurface: Bool { get }
    var paneFlashOnTyping: Bool { get }
    func panelId(forSurfaceOrPanelId surfaceId: UUID, in workspaceId: UUID) -> UUID?
    func workspaceHasManualPanelUnread(workspaceId: UUID, panelId: UUID) -> Bool
    func workspaceHasRestoredPanelUnread(workspaceId: UUID, panelId: UUID) -> Bool
    func storeHasManualUnread(workspaceId: UUID) -> Bool
    func storeHasManualUnread(workspaceId: UUID, surfaceId: UUID) -> Bool
    func storeHasRestoredUnreadIndicator(workspaceId: UUID) -> Bool
    func storeHasUnreadNotification(workspaceId: UUID, surfaceId: UUID?) -> Bool
    func storeHasPendingNotification(workspaceId: UUID, surfaceId: UUID?) -> Bool
    func storeHasVisibleNotificationIndicator(workspaceId: UUID, surfaceId: UUID?) -> Bool
    func storeMarkRead(workspaceId: UUID, surfaceId: UUID?)
    func storeMarkWorkspaceLevelNotificationsRead(workspaceId: UUID)
    @discardableResult func storeClearManualUnread(workspaceId: UUID) -> Bool
    @discardableResult func storeClearManualUnread(workspaceId: UUID, surfaceId: UUID) -> Bool
    @discardableResult func storeClearRestoredUnreadIndicator(workspaceId: UUID) -> Bool
    func storeClearFocusedReadIndicator(workspaceId: UUID, surfaceId: UUID?)
    func workspaceClearManualUnread(workspaceId: UUID, panelId: UUID)
    func workspaceClearRestoredUnreadIndicator(workspaceId: UUID, panelId: UUID)
    func workspaceTriggerNotificationDismissFlash(workspaceId: UUID, panelId: UUID)
    func workspaceTriggerUnreadIndicatorDismissFlash(workspaceId: UUID, panelId: UUID)
}

@MainActor
protocol NotificationDismissing: AnyObject {
    func attach(host: any NotificationDismissalHosting)
    func setPendingSelectionContext(_ context: NotificationDismissalContext?)
    func takePendingSelectionContext() -> NotificationDismissalContext?
    func setSuppressesFocusFlash(_ suppress: Bool)
    func dismissFocusedPanelNotificationIfActive(workspaceId: UUID, context: NotificationDismissalContext)
    func dismissPanelNotificationOnFocus(workspaceId: UUID, panelId: UUID?, explicitFocusIntent: Bool)
    @discardableResult
    func dismissNotificationOnDirectInteraction(workspaceId: UUID, surfaceId: UUID?) -> Bool
    @discardableResult
    func dismissNotificationOnTerminalInteraction(workspaceId: UUID, surfaceId: UUID?) -> Bool
    @discardableResult
    func dismissNotification(workspaceId: UUID, surfaceId: UUID?, context: NotificationDismissalContext, triggerFlash: Bool) -> Bool
}

@MainActor
extension NotificationDismissing {
    @discardableResult
    func dismissNotification(workspaceId: UUID, surfaceId: UUID?, context: NotificationDismissalContext) -> Bool {
        dismissNotification(workspaceId: workspaceId, surfaceId: surfaceId, context: context, triggerFlash: true)
    }
}

@MainActor
final class NotificationDismissalModel: NotificationDismissing {
    private weak var host: (any NotificationDismissalHosting)?
    private var pendingSelectionContext: NotificationDismissalContext?
    private var suppressesFocusFlash = false

    func attach(host: any NotificationDismissalHosting) {
        self.host = host
    }

    func setPendingSelectionContext(_ context: NotificationDismissalContext?) {
        pendingSelectionContext = context
    }

    func takePendingSelectionContext() -> NotificationDismissalContext? {
        defer { pendingSelectionContext = nil }
        return pendingSelectionContext
    }

    func setSuppressesFocusFlash(_ suppress: Bool) {
        suppressesFocusFlash = suppress
    }

    func dismissFocusedPanelNotificationIfActive(
        workspaceId: UUID,
        context: NotificationDismissalContext = .activeFocus
    ) {
        guard let host, host.isAppActive, host.hasNotificationStore else { return }
        guard host.storeHasDismissibleState(workspaceId: workspaceId)
            || host.workspaceHasDismissiblePanelState(workspaceId: workspaceId) else { return }
        let surfaceId = host.focusedSurfaceId(in: workspaceId) ?? host.focusedPanelId(in: workspaceId)
        _ = dismissNotification(
            workspaceId: workspaceId,
            surfaceId: surfaceId,
            context: context,
            triggerFlash: !suppressesFocusFlash
        )
    }

    func dismissPanelNotificationOnFocus(
        workspaceId: UUID,
        panelId: UUID?,
        explicitFocusIntent: Bool
    ) {
        guard let host, host.isAppActive else { return }
        _ = dismissNotification(
            workspaceId: workspaceId,
            surfaceId: panelId,
            context: explicitFocusIntent ? .explicitWorkspaceResume : .activeFocus,
            triggerFlash: !suppressesFocusFlash
        )
    }

    @discardableResult
    func dismissNotificationOnDirectInteraction(workspaceId: UUID, surfaceId: UUID?) -> Bool {
        dismissNotification(
            workspaceId: workspaceId,
            surfaceId: surfaceId,
            context: .directInteraction,
            triggerFlash: false
        )
    }

    @discardableResult
    func dismissNotificationOnTerminalInteraction(workspaceId: UUID, surfaceId: UUID?) -> Bool {
        guard let host else { return false }
        return dismissNotification(
            workspaceId: workspaceId,
            surfaceId: surfaceId,
            context: .terminalInteraction,
            triggerFlash: host.paneFlashOnTyping
        )
    }

    @discardableResult
    func dismissNotification(
        workspaceId: UUID,
        surfaceId: UUID?,
        context: NotificationDismissalContext,
        triggerFlash: Bool
    ) -> Bool {
        guard let host else { return false }
        let panelId = surfaceId.flatMap { host.panelId(forSurfaceOrPanelId: $0, in: workspaceId) }
            ?? host.focusedPanelId(in: workspaceId)

        let hadUnread = host.storeHasUnreadNotification(workspaceId: workspaceId, surfaceId: surfaceId)
        let hadManual = host.storeHasManualUnread(workspaceId: workspaceId)
            || (surfaceId.map { host.storeHasManualUnread(workspaceId: workspaceId, surfaceId: $0) } ?? false)
            || (panelId.map { host.workspaceHasManualPanelUnread(workspaceId: workspaceId, panelId: $0) } ?? false)
        let hadRestored = host.storeHasRestoredUnreadIndicator(workspaceId: workspaceId)
            || (panelId.map { host.workspaceHasRestoredPanelUnread(workspaceId: workspaceId, panelId: $0) } ?? false)
        let hadFocusedIndicator = host.storeHasVisibleNotificationIndicator(workspaceId: workspaceId, surfaceId: surfaceId)

        guard hadUnread || hadManual || hadRestored || hadFocusedIndicator else { return false }

        if let surfaceId {
            host.storeMarkRead(workspaceId: workspaceId, surfaceId: surfaceId)
            host.storeClearManualUnread(workspaceId: workspaceId, surfaceId: surfaceId)
            host.storeClearFocusedReadIndicator(workspaceId: workspaceId, surfaceId: surfaceId)
        } else {
            host.storeMarkRead(workspaceId: workspaceId, surfaceId: nil)
        }
        host.storeMarkWorkspaceLevelNotificationsRead(workspaceId: workspaceId)
        _ = host.storeClearManualUnread(workspaceId: workspaceId)
        _ = host.storeClearRestoredUnreadIndicator(workspaceId: workspaceId)

        if let panelId {
            host.workspaceClearManualUnread(workspaceId: workspaceId, panelId: panelId)
            host.workspaceClearRestoredUnreadIndicator(workspaceId: workspaceId, panelId: panelId)
            if triggerFlash {
                if hadUnread {
                    host.workspaceTriggerNotificationDismissFlash(workspaceId: workspaceId, panelId: panelId)
                } else if hadManual || hadRestored {
                    host.workspaceTriggerUnreadIndicatorDismissFlash(workspaceId: workspaceId, panelId: panelId)
                }
            }
        }
        return true
    }
}
