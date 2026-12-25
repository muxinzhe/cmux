import AppKit
import CmuxSettings
import Foundation
import UserNotifications

/// Minimal, in-memory notification store for cmuxlite.
///
/// Receives notifications from local terminals (Ghostty OSC 9/99/777),
/// CLI/ControlSocket (`cmux notify`), and SSH relay sessions, delivers them
/// via macOS `UNUserNotificationCenter` + system sound, and drives sidebar
/// unread badges, terminal attention rings, and the Dock badge.
@MainActor
final class TerminalNotificationStore: ObservableObject {
    static let shared = TerminalNotificationStore()

    static let authorizationStatusDidChangeNotification = Notification.Name(
        "com.cmuxlite.notificationAuthorizationStatusDidChange"
    )
    static let categoryIdentifier = "CMUX_TERMINAL_NOTIFICATION"
    static let userInfoNotificationIdKey = "cmux.notificationId"
    static let userInfoTabIdKey = "cmux.tabId"
    static let userInfoSurfaceIdKey = "cmux.surfaceId"
    static let userInfoRetargetsKey = "cmux.retargetsToLiveSurfaceOwner"

    private static let maxInMemoryNotifications = 200
    private static let mutedWorkspacesDefaultsKey = "cmux.mutedNotificationWorkspaceIDs"
    private static let notificationsSettings = NotificationsCatalogSection()

    @Published private(set) var notifications: [TerminalNotification] = []
    @Published private(set) var notificationMenuSnapshot: NotificationMenuSnapshot = NotificationMenuSnapshotBuilder.make(notifications: [])
    @Published private(set) var authorizationState: TerminalNotificationAuthorizationState = .unknown

    let sidebarUnread = SidebarUnreadModel()

    private var manualUnreadWorkspaceIds: Set<UUID> = []
    private var manualUnreadSurfacesByOwner: [UUID: Set<UUID>] = [:]
    private var restoredUnreadWorkspaceIds: Set<UUID> = []
    private var panelDerivedUnreadWorkspaceIds: Set<UUID> = []
    private var focusedReadIndicatorByWorkspaceId: [UUID: UUID] = [:]
    private var mutedWorkspaceIds: Set<UUID> = []
    private var cooldownTimestamps: [String: Date] = [:]

    /// Optional focus query wired by AppDelegate so notifications for the
    /// pane currently in focus stay quiet without redundant desktop banners.
    var isTargetFocused: ((UUID, UUID?) -> Bool)?
    /// Optional workspace reorder hook when `reorderOnNotification` is enabled.
    var onWorkspaceNotificationActivity: ((UUID) -> Void)?

    private var hasConfiguredCenter = false

    nonisolated static func notificationSortPrecedes(
        _ lhs: TerminalNotification,
        _ rhs: TerminalNotification
    ) -> Bool {
        if lhs.createdAt != rhs.createdAt {
            return lhs.createdAt > rhs.createdAt
        }
        return lhs.id.uuidString > rhs.id.uuidString
    }

    init() {
        loadMutedWorkspaces()
    }

    // MARK: - UNUserNotificationCenter Setup & Authorization

    func configureUserNotifications(delegate: UNUserNotificationCenterDelegate) {
        guard !hasConfiguredCenter else { return }
        hasConfiguredCenter = true
        let center = UNUserNotificationCenter.current()
        center.delegate = delegate
        let category = UNNotificationCategory(
            identifier: Self.categoryIdentifier,
            actions: [],
            intentIdentifiers: [],
            options: [.customDismissAction]
        )
        center.setNotificationCategories([category])
        refreshAuthorizationStatus()
    }

    func refreshAuthorizationStatus() {
        UNUserNotificationCenter.current().getNotificationSettings { settings in
            let state = TerminalNotificationAuthorizationState(status: settings.authorizationStatus)
            Task { @MainActor [weak self] in
                guard let self else { return }
                if self.authorizationState != state {
                    self.authorizationState = state
                    NotificationCenter.default.post(
                        name: Self.authorizationStatusDidChangeNotification,
                        object: self
                    )
                }
            }
        }
    }

    func requestAuthorizationFromSettings() {
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge]) { [weak self] _, _ in
            Task { @MainActor [weak self] in
                self?.refreshAuthorizationStatus()
            }
        }
    }

    func openNotificationSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension") {
            NSWorkspace.shared.open(url)
        }
    }

    func sendSettingsTestNotification() {
        let content = UNMutableNotificationContent()
        content.title = "cmuxlite"
        content.body = String(
            localized: "notifications.test.body",
            defaultValue: "Desktop notifications are working."
        )
        content.sound = NotificationSoundSettings.nativeNotificationSound()
        content.categoryIdentifier = Self.categoryIdentifier
        let request = UNNotificationRequest(
            identifier: "cmux.test.\(UUID().uuidString)",
            content: content,
            trigger: nil
        )
        UNUserNotificationCenter.current().add(request) { error in
            if error != nil {
                Task { @MainActor in
                    _ = NotificationSoundSettings.playSelectedSound()
                }
            }
        }
    }

    // MARK: - Adding Notifications

    @discardableResult
    func addDesktopNotificationResolvingHooks(
        tabId: UUID,
        surfaceId: UUID?,
        hookDirectory: String? = nil,
        title: String,
        body: String,
        subtitle: String = "",
        origin: TerminalNotificationOrigin = .local,
        retargetsToLiveSurfaceOwner: Bool = true
    ) async -> UUID {
        _ = hookDirectory
        return addNotification(
            tabId: tabId,
            surfaceId: surfaceId,
            title: title,
            subtitle: subtitle,
            body: body,
            origin: origin,
            retargetsToLiveSurfaceOwner: retargetsToLiveSurfaceOwner
        )
    }

    @discardableResult
    func addNotification(
        tabId: UUID,
        surfaceId: UUID? = nil,
        panelId: UUID? = nil,
        title: String,
        subtitle: String = "",
        body: String = "",
        origin: TerminalNotificationOrigin = .local,
        retargetsToLiveSurfaceOwner: Bool = true,
        effectsPatch: NotificationPolicyEffectsPatch? = nil,
        replyShape: TerminalNotificationReplyShape = .none,
        scrollPosition: TerminalNotificationScrollPosition? = nil,
        clickAction: TerminalNotificationClickAction? = nil,
        cooldownKey: String? = nil,
        cooldownInterval: TimeInterval = 0
    ) -> UUID {
        if let cooldownKey, cooldownInterval > 0 {
            let now = Date()
            if let last = cooldownTimestamps[cooldownKey], now.timeIntervalSince(last) < cooldownInterval {
                return UUID()
            }
            cooldownTimestamps[cooldownKey] = now
        }
        let baseEffects = NotificationPolicyEffects.default
        var effects = effectsPatch?.applied(to: baseEffects) ?? baseEffects

        let isMuted = mutedWorkspaceIds.contains(tabId)
        if isMuted {
            effects.desktop = false
            effects.sound = false
        }

        let appActive = AppFocusState.isAppActive()
        let isFocusedPane = appActive && (isTargetFocused?(tabId, surfaceId) ?? false)
        let suppressBannerWhenFocused = UserDefaultsSettingsClient(defaults: .standard)
            .value(for: Self.notificationsSettings.suppressWhenAppFocused)

        if isFocusedPane {
            effects = effects.keepingFocusedPaneQuiet(
                soundWhenFocused: NotificationSoundSettings.soundWhenFocused()
            )
        } else if appActive && suppressBannerWhenFocused {
            effects.desktop = false
        }

        let markUnread = effects.markUnread && !isFocusedPane
        let notification = TerminalNotification(
            tabId: tabId,
            surfaceId: surfaceId,
            panelId: panelId ?? surfaceId,
            title: title,
            subtitle: subtitle,
            body: body,
            isRead: !markUnread,
            origin: origin,
            retargetsToLiveSurfaceOwner: retargetsToLiveSurfaceOwner,
            requiresPaneFlash: markUnread,
            scrollPosition: scrollPosition,
            replyShape: replyShape,
            clickAction: clickAction,
            correlationKey: cooldownKey
        )

        if effects.record {
            // Supersede prior unread notifications for the same surface to avoid spam.
            if let surfaceId {
                let supersededIds = notifications
                    .filter { $0.tabId == tabId && $0.surfaceId == surfaceId && !$0.isRead }
                    .map(\.id.uuidString)
                if !supersededIds.isEmpty {
                    UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: supersededIds)
                }
                notifications.removeAll { $0.tabId == tabId && $0.surfaceId == surfaceId && !$0.isRead }
            }
            notifications.insert(notification, at: 0)
            if notifications.count > Self.maxInMemoryNotifications {
                notifications.removeLast(notifications.count - Self.maxInMemoryNotifications)
            }
            if markUnread, let surfaceId {
                focusedReadIndicatorByWorkspaceId.removeValue(forKey: tabId)
                _ = surfaceId
            }
            publishDerivedState()
        }

        if effects.reorderWorkspace && !isFocusedPane {
            onWorkspaceNotificationActivity?(tabId)
        }

        if effects.desktop {
            deliverSystemNotification(notification, includeSound: effects.sound)
        } else if effects.sound {
            _ = NotificationSoundSettings.playSelectedSound()
        }

        return notification.id
    }

    private func deliverSystemNotification(_ notification: TerminalNotification, includeSound: Bool) {
        let center = UNUserNotificationCenter.current()
        let content = UNMutableNotificationContent()
        content.title = notification.title.isEmpty ? "cmuxlite" : notification.title
        if !notification.subtitle.isEmpty {
            content.subtitle = notification.subtitle
        }
        content.body = notification.body
        content.categoryIdentifier = Self.categoryIdentifier
        content.sound = includeSound ? NotificationSoundSettings.nativeNotificationSound() : nil

        var userInfo: [AnyHashable: Any] = [
            Self.userInfoNotificationIdKey: notification.id.uuidString,
            Self.userInfoTabIdKey: notification.tabId.uuidString,
            Self.userInfoRetargetsKey: notification.retargetsToLiveSurfaceOwner,
        ]
        if let surfaceId = notification.surfaceId {
            userInfo[Self.userInfoSurfaceIdKey] = surfaceId.uuidString
        }
        content.userInfo = userInfo

        let request = UNNotificationRequest(
            identifier: notification.id.uuidString,
            content: content,
            trigger: nil
        )
        center.getNotificationSettings { settings in
            switch settings.authorizationStatus {
            case .authorized, .provisional, .ephemeral:
                center.add(request) { error in
                    if error != nil && includeSound {
                        Task { @MainActor in _ = NotificationSoundSettings.playSelectedSound() }
                    }
                }
            case .notDetermined:
                center.requestAuthorization(options: [.alert, .sound, .badge]) { granted, _ in
                    Task { @MainActor [weak self] in
                        self?.refreshAuthorizationStatus()
                        if granted {
                            center.add(request, withCompletionHandler: nil)
                        } else if includeSound {
                            _ = NotificationSoundSettings.playSelectedSound()
                        }
                    }
                }
            default:
                if includeSound {
                    Task { @MainActor in _ = NotificationSoundSettings.playSelectedSound() }
                }
            }
        }
    }

    // MARK: - Reading, Clearing, Unread Indicators

    func handleApplicationDidBecomeActive() {
        refreshAuthorizationStatus()
    }

    func latestNotification(forTabId tabId: UUID) -> TerminalNotification? {
        notifications.first(where: { $0.tabId == tabId })
    }

    func notifications(forTabIds tabIds: [UUID]) -> [TerminalNotification] {
        let idSet = Set(tabIds)
        return notifications.filter { idSet.contains($0.tabId) }
    }

    func notifications(forTabId tabId: UUID, surfaceId: UUID? = nil) -> [TerminalNotification] {
        notifications.filter { n in
            n.tabId == tabId && (surfaceId == nil || n.surfaceId == surfaceId || n.panelId == surfaceId)
        }
    }

    func focusedReadIndicatorSurfaceId(forTabId tabId: UUID) -> UUID? {
        focusedReadIndicatorByWorkspaceId[tabId]
    }

    func restoreUnreadIndicator(forTabId tabId: UUID) {
        setRestoredUnreadIndicator(forTabId: tabId, active: true)
    }

    func setPanelDerivedUnread(_ active: Bool, forTabId tabId: UUID) {
        let changed = active
            ? panelDerivedUnreadWorkspaceIds.insert(tabId).inserted
            : (panelDerivedUnreadWorkspaceIds.remove(tabId) != nil)
        if changed { publishDerivedState() }
    }

    func unreadCount(forTabId tabId: UUID) -> Int {
        let count = notifications.reduce(0) { $0 + ($1.tabId == tabId && !$1.isRead ? 1 : 0) }
        if count > 0 { return count }
        if manualUnreadWorkspaceIds.contains(tabId)
            || restoredUnreadWorkspaceIds.contains(tabId)
            || !(manualUnreadSurfacesByOwner[tabId]?.isEmpty ?? true) {
            return 1
        }
        return 0
    }

    var workspaceUnreadIndicatorIds: Set<UUID> {
        manualUnreadWorkspaceIds.union(restoredUnreadWorkspaceIds)
    }

    var windowDockUnreadTargets: [WindowDockUnreadTarget] {
        var result: [WindowDockUnreadTarget] = []
        for (ownerId, surfaces) in manualUnreadSurfacesByOwner {
            for surfaceId in surfaces {
                result.append(WindowDockUnreadTarget(windowId: ownerId, surfaceId: surfaceId))
            }
        }
        return result
    }

    func hasUnreadNotification(forTabId tabId: UUID, surfaceId: UUID? = nil) -> Bool {
        notifications.contains { n in
            !n.isRead && n.tabId == tabId && (surfaceId == nil || n.surfaceId == surfaceId || n.panelId == surfaceId)
        }
    }

    func hasUnreadNotificationRequiringPaneFlash(forTabId tabId: UUID, surfaceId: UUID? = nil) -> Bool {
        notifications.contains { n in
            !n.isRead && n.requiresPaneFlash && n.tabId == tabId
                && (surfaceId == nil || n.surfaceId == surfaceId || n.panelId == surfaceId)
        }
    }

    func hasPendingNotification(forTabId tabId: UUID, surfaceId: UUID? = nil) -> Bool {
        _ = (tabId, surfaceId)
        return false
    }

    func hasVisibleNotificationIndicator(forTabId tabId: UUID, surfaceId: UUID? = nil) -> Bool {
        if hasUnreadNotification(forTabId: tabId, surfaceId: surfaceId) { return true }
        if let surfaceId {
            if manualUnreadSurfacesByOwner[tabId]?.contains(surfaceId) == true { return true }
            if focusedReadIndicatorByWorkspaceId[tabId] == surfaceId { return true }
            return false
        }
        return manualUnreadWorkspaceIds.contains(tabId) || restoredUnreadWorkspaceIds.contains(tabId)
    }

    func hasDismissibleState(forTabId tabId: UUID) -> Bool {
        hasUnreadNotification(forTabId: tabId)
            || manualUnreadWorkspaceIds.contains(tabId)
            || restoredUnreadWorkspaceIds.contains(tabId)
            || focusedReadIndicatorByWorkspaceId[tabId] != nil
            || !(manualUnreadSurfacesByOwner[tabId]?.isEmpty ?? true)
    }

    func hasManualUnread(forTabId tabId: UUID) -> Bool {
        manualUnreadWorkspaceIds.contains(tabId)
    }

    func hasManualUnread(forTabId tabId: UUID, surfaceId: UUID) -> Bool {
        manualUnreadSurfacesByOwner[tabId]?.contains(surfaceId) == true
    }

    func hasRestoredUnreadIndicator(forTabId tabId: UUID) -> Bool {
        restoredUnreadWorkspaceIds.contains(tabId)
    }

    func workspaceIsUnread(forTabId tabId: UUID) -> Bool {
        unreadCount(forTabId: tabId) > 0
    }

    func canMarkWorkspaceRead(forTabIds tabIds: [UUID]) -> Bool {
        tabIds.contains { unreadCount(forTabId: $0) > 0 }
    }

    func canMarkWorkspaceUnread(forTabIds tabIds: [UUID]) -> Bool {
        tabIds.contains { unreadCount(forTabId: $0) == 0 }
    }

    func markRead(id: UUID) {
        guard let idx = notifications.firstIndex(where: { $0.id == id }) else { return }
        notifications[idx].isRead = true
        notifications[idx].requiresPaneFlash = false
        UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: [id.uuidString])
        publishDerivedState()
    }

    func markUnread(id: UUID) {
        guard let idx = notifications.firstIndex(where: { $0.id == id }) else { return }
        notifications[idx].isRead = false
        publishDerivedState()
    }

    func markRead(forTabId tabId: UUID, surfaceId: UUID? = nil) {
        var removedIds: [String] = []
        var changed = false
        for i in notifications.indices {
            guard notifications[i].tabId == tabId else { continue }
            if let surfaceId, notifications[i].surfaceId != surfaceId, notifications[i].panelId != surfaceId {
                continue
            }
            if !notifications[i].isRead {
                notifications[i].isRead = true
                notifications[i].requiresPaneFlash = false
                removedIds.append(notifications[i].id.uuidString)
                changed = true
            }
        }
        if surfaceId == nil {
            if manualUnreadWorkspaceIds.remove(tabId) != nil { changed = true }
            if restoredUnreadWorkspaceIds.remove(tabId) != nil { changed = true }
            if manualUnreadSurfacesByOwner.removeValue(forKey: tabId) != nil { changed = true }
        } else if let surfaceId {
            if manualUnreadSurfacesByOwner[tabId]?.remove(surfaceId) != nil { changed = true }
        }
        if !removedIds.isEmpty {
            UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: removedIds)
        }
        if changed { publishDerivedState() }
    }

    func markWorkspaceLevelNotificationsRead(forTabId tabId: UUID) {
        var removedIds: [String] = []
        var changed = false
        for i in notifications.indices where notifications[i].tabId == tabId && notifications[i].surfaceId == nil {
            if !notifications[i].isRead {
                notifications[i].isRead = true
                notifications[i].requiresPaneFlash = false
                removedIds.append(notifications[i].id.uuidString)
                changed = true
            }
        }
        if !removedIds.isEmpty {
            UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: removedIds)
        }
        if changed { publishDerivedState() }
    }

    func markUnread(forTabId tabId: UUID) {
        manualUnreadWorkspaceIds.insert(tabId)
        publishDerivedState()
    }

    func markWindowDockSurfaceUnread(windowId: UUID, surfaceId: UUID) {
        manualUnreadSurfacesByOwner[windowId, default: []].insert(surfaceId)
        publishDerivedState()
    }

    func clearWindowDockSurfaceUnread(windowId: UUID, surfaceId: UUID) {
        markRead(forTabId: windowId, surfaceId: surfaceId)
        clearFocusedReadIndicator(forTabId: windowId, surfaceId: surfaceId)
    }

    @discardableResult
    func clearManualUnread(forTabId tabId: UUID) -> Bool {
        let removed = manualUnreadWorkspaceIds.remove(tabId) != nil
        if removed { publishDerivedState() }
        return removed
    }

    @discardableResult
    func clearManualUnread(forTabId tabId: UUID, surfaceId: UUID) -> Bool {
        guard manualUnreadSurfacesByOwner[tabId]?.remove(surfaceId) != nil else { return false }
        if manualUnreadSurfacesByOwner[tabId]?.isEmpty == true {
            manualUnreadSurfacesByOwner.removeValue(forKey: tabId)
        }
        publishDerivedState()
        return true
    }

    @discardableResult
    func clearRestoredUnreadIndicator(forTabId tabId: UUID) -> Bool {
        let removed = restoredUnreadWorkspaceIds.remove(tabId) != nil
        if removed { publishDerivedState() }
        return removed
    }

    func setRestoredUnreadIndicator(forTabId tabId: UUID, active: Bool) {
        let changed = active
            ? restoredUnreadWorkspaceIds.insert(tabId).inserted
            : (restoredUnreadWorkspaceIds.remove(tabId) != nil)
        if changed { publishDerivedState() }
    }

    func clearFocusedReadIndicator(forTabId tabId: UUID, surfaceId: UUID? = nil) {
        guard let current = focusedReadIndicatorByWorkspaceId[tabId] else { return }
        if surfaceId == nil || surfaceId == current {
            focusedReadIndicatorByWorkspaceId.removeValue(forKey: tabId)
            publishDerivedState()
        }
    }

    func markAllRead() {
        var removedIds: [String] = []
        for i in notifications.indices where !notifications[i].isRead {
            notifications[i].isRead = true
            notifications[i].requiresPaneFlash = false
            removedIds.append(notifications[i].id.uuidString)
        }
        manualUnreadWorkspaceIds.removeAll()
        manualUnreadSurfacesByOwner.removeAll()
        restoredUnreadWorkspaceIds.removeAll()
        focusedReadIndicatorByWorkspaceId.removeAll()
        if !removedIds.isEmpty {
            UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: removedIds)
        }
        publishDerivedState()
    }

    func remove(id: UUID) {
        notifications.removeAll { $0.id == id }
        UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: [id.uuidString])
        publishDerivedState()
    }

    func clearLatestNotification(forTabId tabId: UUID) {
        guard let first = notifications.first(where: { $0.tabId == tabId }) else { return }
        remove(id: first.id)
    }

    @discardableResult
    func clearAgentAttentionNotification(
        forTabId tabId: UUID,
        surfaceId: UUID,
        suppressFutureSupersession: Bool = false
    ) -> Bool {
        _ = suppressFutureSupersession
        let hadUnread = hasUnreadNotification(forTabId: tabId, surfaceId: surfaceId)
        if hadUnread {
            markRead(forTabId: tabId, surfaceId: surfaceId)
        }
        return hadUnread
    }

    /// Removes stale notifications for a surface that just began active work
    /// (for example, an OSC 7501 `working` report starting a new turn after a
    /// prior turn's completion notification). Preserves remote-host connection
    /// error alerts and notifications belonging to other surfaces.
    func clearStaleNotificationsOnSurfaceActivity(
        forTabId tabId: UUID,
        surfaceId: UUID,
        clearUnread: Bool,
        includeUnscopedWorkspaceNotifications: Bool = false
    ) {
        let shouldRemove: (TerminalNotification) -> Bool = { notification in
            guard notification.tabId == tabId else { return false }
            if let key = notification.correlationKey,
               key.hasPrefix("remote-host:") || key.hasPrefix("remote-proxy:") {
                return false
            }
            if !clearUnread && !notification.isRead {
                return false
            }
            if notification.surfaceId == surfaceId || notification.panelId == surfaceId {
                return true
            }
            return includeUnscopedWorkspaceNotifications
                && notification.surfaceId == nil
                && notification.panelId == nil
        }

        let idsToRemove = notifications.filter(shouldRemove).map(\.id.uuidString)
        let hadManualUnread = clearUnread && (manualUnreadSurfacesByOwner[tabId]?.remove(surfaceId) != nil)
        if manualUnreadSurfacesByOwner[tabId]?.isEmpty == true {
            manualUnreadSurfacesByOwner.removeValue(forKey: tabId)
        }
        let hadFocusedIndicator = clearUnread && (focusedReadIndicatorByWorkspaceId[tabId] == surfaceId)
        if hadFocusedIndicator {
            focusedReadIndicatorByWorkspaceId.removeValue(forKey: tabId)
        }
        guard !idsToRemove.isEmpty || hadManualUnread || hadFocusedIndicator else { return }

        notifications.removeAll(where: shouldRemove)
        if !idsToRemove.isEmpty {
            UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: idsToRemove)
        }
        publishDerivedState()
    }

    func clearNotifications(forTabId tabId: UUID, surfaceId: UUID? = nil, correlationKey: String? = nil) {
        if let correlationKey {
            cooldownTimestamps.removeValue(forKey: correlationKey)
            let idsToRemove = notifications
                .filter { $0.tabId == tabId && $0.correlationKey == correlationKey }
                .map(\.id.uuidString)
            notifications.removeAll { $0.tabId == tabId && $0.correlationKey == correlationKey }
            if !idsToRemove.isEmpty {
                UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: idsToRemove)
                publishDerivedState()
            }
            return
        }
        let idsToRemove = notifications
            .filter { $0.tabId == tabId && (surfaceId == nil || $0.surfaceId == surfaceId || $0.panelId == surfaceId) }
            .map(\.id.uuidString)
        notifications.removeAll {
            $0.tabId == tabId && (surfaceId == nil || $0.surfaceId == surfaceId || $0.panelId == surfaceId)
        }
        if surfaceId == nil {
            manualUnreadWorkspaceIds.remove(tabId)
            restoredUnreadWorkspaceIds.remove(tabId)
            manualUnreadSurfacesByOwner.removeValue(forKey: tabId)
            focusedReadIndicatorByWorkspaceId.removeValue(forKey: tabId)
        } else if let surfaceId {
            manualUnreadSurfacesByOwner[tabId]?.remove(surfaceId)
            if focusedReadIndicatorByWorkspaceId[tabId] == surfaceId {
                focusedReadIndicatorByWorkspaceId.removeValue(forKey: tabId)
            }
        }
        if !idsToRemove.isEmpty {
            UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: idsToRemove)
        }
        publishDerivedState()
    }

    func clearAll() {
        notifications.removeAll()
        manualUnreadWorkspaceIds.removeAll()
        manualUnreadSurfacesByOwner.removeAll()
        restoredUnreadWorkspaceIds.removeAll()
        focusedReadIndicatorByWorkspaceId.removeAll()
        UNUserNotificationCenter.current().removeAllDeliveredNotifications()
        publishDerivedState()
    }

    func rebindSurfaceNotifications(fromTabId: UUID, toTabId: UUID, surfaceId: UUID) {
        rebindSurfaceNotifications(surfaceId: surfaceId, fromTabId: fromTabId, toTabId: toTabId)
    }

    func rebindSurfaceNotifications(surfaceId: UUID, fromTabId: UUID, toTabId: UUID) {
        guard fromTabId != toTabId else { return }
        var changed = false
        for i in notifications.indices where notifications[i].tabId == fromTabId
            && (notifications[i].surfaceId == surfaceId || notifications[i].panelId == surfaceId) {
            notifications[i].tabId = toTabId
            changed = true
        }
        if manualUnreadSurfacesByOwner[fromTabId]?.remove(surfaceId) != nil {
            manualUnreadSurfacesByOwner[toTabId, default: []].insert(surfaceId)
            changed = true
        }
        if changed { publishDerivedState() }
    }

    func restoreSessionNotifications(_ restored: [TerminalNotification], forTabId tabId: UUID) {
        notifications.removeAll { $0.tabId == tabId }
        var seen = Set(notifications.map(\.id))
        let unique = restored.filter { seen.insert($0.id).inserted }
        notifications.append(contentsOf: unique)
        notifications.sort { $0.createdAt > $1.createdAt }
        publishDerivedState()
    }

    func restoreSessionNotifications(
        _ restored: [TerminalNotification],
        manualUnreadTabIds: Set<UUID> = [],
        restoredUnreadTabIds: Set<UUID> = []
    ) {
        var seen = Set<UUID>()
        notifications = restored.filter { seen.insert($0.id).inserted }
        manualUnreadWorkspaceIds = manualUnreadTabIds
        restoredUnreadWorkspaceIds = restoredUnreadTabIds
        publishDerivedState()
    }

    // MARK: - Per-Workspace Muting

    func isWorkspaceNotificationsMuted(forTabId tabId: UUID) -> Bool {
        mutedWorkspaceIds.contains(tabId)
    }

    func allWorkspaceNotificationsMuted(forTabIds tabIds: [UUID]) -> Bool {
        !tabIds.isEmpty && tabIds.allSatisfy { mutedWorkspaceIds.contains($0) }
    }

    @discardableResult
    func setWorkspaceNotificationsMuted(_ muted: Bool, forTabIds tabIds: [UUID]) -> Bool {
        var changed = false
        for id in tabIds {
            if muted {
                if mutedWorkspaceIds.insert(id).inserted { changed = true }
            } else {
                if mutedWorkspaceIds.remove(id) != nil { changed = true }
            }
        }
        if changed { persistMutedWorkspaces() }
        return changed
    }

    private func loadMutedWorkspaces() {
        let raw = UserDefaults.standard.stringArray(forKey: Self.mutedWorkspacesDefaultsKey) ?? []
        mutedWorkspaceIds = Set(raw.compactMap(UUID.init(uuidString:)))
    }

    private func persistMutedWorkspaces() {
        UserDefaults.standard.set(
            mutedWorkspaceIds.map(\.uuidString).sorted(),
            forKey: Self.mutedWorkspacesDefaultsKey
        )
    }

    // MARK: - Derived Projections & Dock Badge

    private func publishDerivedState() {
        var summaryByWorkspaceId: [UUID: SidebarWorkspaceUnreadSummary] = [:]
        var unreadSurfaceKeys: Set<SidebarSurfaceUnreadKey> = []

        for notification in notifications {
            var summary = summaryByWorkspaceId[notification.tabId] ?? SidebarWorkspaceUnreadSummary(
                unreadCount: 0,
                latestNotificationText: nil
            )
            if !notification.isRead {
                summary.unreadCount += 1
                unreadSurfaceKeys.insert(
                    SidebarSurfaceUnreadKey(workspaceId: notification.tabId, surfaceId: notification.surfaceId)
                )
            }
            if summary.latestNotificationId == nil {
                summary.latestNotificationId = notification.id
                summary.latestNotificationText = notification.displayBodyText
                summary.latestNotificationCreatedAt = notification.createdAt
                summary.hasLatestNotification = true
            }
            summaryByWorkspaceId[notification.tabId] = summary
        }

        let extraUnreadWorkspaces = manualUnreadWorkspaceIds
            .union(restoredUnreadWorkspaceIds)
            .union(panelDerivedUnreadWorkspaceIds)
        for wsId in extraUnreadWorkspaces {
            var summary = summaryByWorkspaceId[wsId] ?? SidebarWorkspaceUnreadSummary(
                unreadCount: 0,
                latestNotificationText: nil
            )
            if summary.unreadCount == 0 {
                summary.unreadCount = 1
            }
            summaryByWorkspaceId[wsId] = summary
        }

        let totalUnread = summaryByWorkspaceId.values.reduce(0) { $0 + $1.unreadCount }

        let snapshot = SidebarUnreadSnapshot(
            totalUnreadCount: totalUnread,
            summaryByWorkspaceId: summaryByWorkspaceId,
            unreadSurfaceKeys: unreadSurfaceKeys,
            focusedReadIndicatorByWorkspaceId: focusedReadIndicatorByWorkspaceId,
            manualUnreadWorkspaceIds: manualUnreadWorkspaceIds
        )
        sidebarUnread.replace(with: snapshot, manualUnreadSurfacesByOwner: manualUnreadSurfacesByOwner)

        let extraIndicatorCount = extraUnreadWorkspaces.filter { wsId in
            !notifications.contains { $0.tabId == wsId && !$0.isRead }
        }.count
        notificationMenuSnapshot = NotificationMenuSnapshotBuilder.make(
            notifications: notifications,
            workspaceUnreadIndicatorCount: extraIndicatorCount
        )

        NSApp?.dockTile.badgeLabel = (totalUnread > 0 && NotificationBadgeSettings.isDockBadgeEnabled())
            ? String(totalUnread)
            : nil
    }
}
