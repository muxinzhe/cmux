import AppKit
import CmuxControlSocket
import CmuxTerminalCore
import Foundation
import GhosttyKit
import UserNotifications

// MARK: - Origin

enum TerminalNotificationOrigin: Hashable, Sendable {
    case local
    case sshRelay(ownerWorkspaceID: UUID)

    var isRemote: Bool {
        if case .local = self { return false }
        return true
    }

    var debugLabel: String {
        switch self {
        case .local: return "local"
        case .sshRelay: return "ssh-relay"
        }
    }
}

// MARK: - Reply shape (wire compatibility for ControlSocket)

enum TerminalNotificationReplyShape: String, Codable, Hashable, Sendable {
    case none
    case enterText = "enter_text"

    init(wire: String?) {
        switch wire?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "enter_text": self = .enterText
        default: self = .none
        }
    }
}

// MARK: - Scroll position & replay context (lightweight structs for Ghostty scroll helper)

struct TerminalNotificationScrollPosition: Codable, Hashable, Sendable {
    let row: Int
    let totalRows: Int?
    let rowSpaceRevision: UInt64?

    init(row: Int, totalRows: Int? = nil, rowSpaceRevision: UInt64? = nil) {
        self.row = row
        self.totalRows = totalRows
        self.rowSpaceRevision = rowSpaceRevision
    }
}

struct NotificationScrollRestoreGeometry: Sendable {
    let scrollbar: GhosttyScrollbar
    let rowSpaceRevision: UInt64

    init(scrollbar: GhosttyScrollbar, rowSpaceRevision: UInt64) {
        self.scrollbar = scrollbar
        self.rowSpaceRevision = rowSpaceRevision
    }

    init(c: ghostty_surface_scrollbar_s) {
        scrollbar = GhosttyScrollbar(total: c.total, offset: c.offset, len: c.len)
        rowSpaceRevision = c.row_space_revision
    }
}

enum NotificationReplayRestoreContext {
    case provisional(NotificationScrollRestoreGeometry)
    case stable(NotificationScrollRestoreGeometry)

    var geometry: NotificationScrollRestoreGeometry {
        switch self {
        case .provisional(let geometry), .stable(let geometry): geometry
        }
    }
}

enum NotificationScrollReplayPhase {
    case inactive
    case armed(expectedStartBoundary: String, expectedEndBoundary: String)
    case armedAfterExplicitInput(expectedStartBoundary: String, expectedEndBoundary: String)
    case replaying(expectedEndBoundary: String)
    case replayingAfterExplicitInput(expectedEndBoundary: String)
    case completedAwaitingGeometry
    case completed(NotificationScrollRestoreGeometry)
}

enum NotificationScrollRequestPhase {
    case idle
    case waitingForReplay(position: TerminalNotificationScrollPosition, attemptsRemaining: Int)
    case awaitingInitialGeometry(position: TerminalNotificationScrollPosition, attemptsRemaining: Int)
    case awaitingPostReplayRestore(
        position: TerminalNotificationScrollPosition,
        attemptsRemaining: Int,
        replayContext: NotificationReplayRestoreContext
    )

    var position: TerminalNotificationScrollPosition? {
        switch self {
        case .idle: nil
        case .waitingForReplay(let position, _),
             .awaitingInitialGeometry(let position, _),
             .awaitingPostReplayRestore(let position, _, _): position
        }
    }
}

struct NotificationScrollRestoreState {
    var replay: NotificationScrollReplayPhase = .inactive
    var request: NotificationScrollRequestPhase = .idle

    var pendingPosition: TerminalNotificationScrollPosition? {
        request.position
    }
}

// MARK: - Effects

struct NotificationPolicyEffects: Codable, Equatable, Sendable {
    var record: Bool
    var desktop: Bool
    var sound: Bool
    var command: Bool
    var reorderWorkspace: Bool
    var markUnread: Bool

    static let `default` = NotificationPolicyEffects(
        record: true,
        desktop: true,
        sound: true,
        command: false,
        reorderWorkspace: true,
        markUnread: true
    )

    static let none = NotificationPolicyEffects(
        record: false,
        desktop: false,
        sound: false,
        command: false,
        reorderWorkspace: false,
        markUnread: false
    )

    func keepingFocusedPaneQuiet(soundWhenFocused: Bool) -> NotificationPolicyEffects {
        var copy = self
        copy.desktop = false
        if !soundWhenFocused {
            copy.sound = false
        }
        return copy
    }
}

struct NotificationPolicyEffectsPatch: Codable, Equatable, Sendable {
    var record: Bool?
    var desktop: Bool?
    var sound: Bool?
    var command: Bool?
    var reorderWorkspace: Bool?
    var markUnread: Bool?
    var paneFlash: Bool?

    init(
        record: Bool? = nil,
        markUnread: Bool? = nil,
        reorderWorkspace: Bool? = nil,
        desktop: Bool? = nil,
        sound: Bool? = nil,
        command: Bool? = nil,
        paneFlash: Bool? = nil
    ) {
        self.record = record
        self.desktop = desktop
        self.sound = sound
        self.command = command
        self.reorderWorkspace = reorderWorkspace
        self.markUnread = markUnread
        self.paneFlash = paneFlash
    }

    func applied(to base: NotificationPolicyEffects) -> NotificationPolicyEffects {
        NotificationPolicyEffects(
            record: record ?? base.record,
            desktop: desktop ?? base.desktop,
            sound: sound ?? base.sound,
            command: command ?? base.command,
            reorderWorkspace: reorderWorkspace ?? base.reorderWorkspace,
            markUnread: markUnread ?? base.markUnread
        )
    }
}

typealias TerminalNotificationPolicyEffects = NotificationPolicyEffects
typealias TerminalNotificationPolicyEffectsPatch = NotificationPolicyEffectsPatch

// MARK: - Core Notification Model

struct TerminalNotification: Identifiable, Equatable, Sendable {
    let id: UUID
    var tabId: UUID
    var surfaceId: UUID?
    var panelId: UUID?
    var title: String
    var subtitle: String
    var body: String
    let createdAt: Date
    var isRead: Bool
    var origin: TerminalNotificationOrigin
    var retargetsToLiveSurfaceOwner: Bool
    var requiresPaneFlash: Bool
    var paneFlash: Bool {
        get { requiresPaneFlash }
        set { requiresPaneFlash = newValue }
    }
    var scrollPosition: TerminalNotificationScrollPosition?
    var replyShape: TerminalNotificationReplyShape
    var clickAction: TerminalNotificationClickAction?
    var correlationKey: String?

    init(
        id: UUID = UUID(),
        tabId: UUID,
        surfaceId: UUID? = nil,
        panelId: UUID? = nil,
        title: String,
        subtitle: String = "",
        body: String = "",
        createdAt: Date = Date(),
        isRead: Bool = false,
        origin: TerminalNotificationOrigin = .local,
        retargetsToLiveSurfaceOwner: Bool = true,
        requiresPaneFlash: Bool = false,
        paneFlash: Bool? = nil,
        scrollPosition: TerminalNotificationScrollPosition? = nil,
        replyShape: TerminalNotificationReplyShape = .none,
        clickAction: TerminalNotificationClickAction? = nil,
        correlationKey: String? = nil
    ) {
        self.id = id
        self.tabId = tabId
        self.surfaceId = surfaceId
        self.panelId = panelId ?? surfaceId
        self.title = title
        self.subtitle = subtitle
        self.body = body
        self.createdAt = createdAt
        self.isRead = isRead
        self.origin = origin
        self.retargetsToLiveSurfaceOwner = retargetsToLiveSurfaceOwner
        self.requiresPaneFlash = paneFlash ?? requiresPaneFlash
        self.scrollPosition = scrollPosition
        self.replyShape = replyShape
        self.clickAction = clickAction
        self.correlationKey = correlationKey
    }

    var displayBodyText: String? {
        let trimmedBody = body.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedBody.isEmpty { return trimmedBody }
        let trimmedSubtitle = subtitle.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedSubtitle.isEmpty { return trimmedSubtitle }
        let trimmedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmedTitle.isEmpty ? nil : trimmedTitle
    }

    var clipboardText: String {
        [title, subtitle, body]
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: "\n")
    }
}

// MARK: - App Focus & Authorization State

@MainActor
enum AppFocusState {
    static var overrideIsFocused: Bool?

    static func isAppActive() -> Bool {
        if let overrideIsFocused { return overrideIsFocused }
        return NSApp?.isActive ?? false
    }

    static func isAppFocused() -> Bool {
        if let overrideIsFocused { return overrideIsFocused }
        guard NSApp?.isActive == true else { return false }
        guard let keyWindow = NSApp.keyWindow, keyWindow.isKeyWindow else { return false }
        if let raw = keyWindow.identifier?.rawValue {
            return raw == "cmux.main" || raw.hasPrefix("cmux.main.")
        }
        return false
    }
}

enum NotificationAuthorizationState: Equatable, Sendable {
    case unknown
    case notDetermined
    case denied
    case authorized
    case provisional
    case ephemeral

    init(status: UNAuthorizationStatus) {
        switch status {
        case .notDetermined: self = .notDetermined
        case .denied: self = .denied
        case .authorized: self = .authorized
        case .provisional: self = .provisional
        case .ephemeral: self = .ephemeral
        @unknown default: self = .unknown
        }
    }

    var statusLabel: String {
        switch self {
        case .unknown, .notDetermined: return "Not Requested"
        case .authorized: return "Allowed"
        case .denied: return "Denied"
        case .provisional: return "Deliver Quietly"
        case .ephemeral: return "Temporary"
        }
    }

    var allowsDelivery: Bool {
        switch self {
        case .authorized, .provisional, .ephemeral: return true
        case .unknown, .notDetermined, .denied: return false
        }
    }
}

typealias TerminalNotificationAuthorizationState = NotificationAuthorizationState

// MARK: - Helper Types

enum NotificationMuteMenuOption {
    case muteWorkspace
    case unmuteWorkspace
    case muteWorkspaces
    case unmuteWorkspaces

    var title: String {
        switch self {
        case .muteWorkspace:
            return String(localized: "notifications.muteWorkspace", defaultValue: "Mute Notifications")
        case .unmuteWorkspace:
            return String(localized: "notifications.unmuteWorkspace", defaultValue: "Unmute Notifications")
        case .muteWorkspaces:
            return String(localized: "notifications.muteWorkspaces", defaultValue: "Mute Notifications")
        case .unmuteWorkspaces:
            return String(localized: "notifications.unmuteWorkspaces", defaultValue: "Unmute Notifications")
        }
    }
}

struct NotificationListShortcutDigit {
    let rowCount: Int

    func digit(forRowIndex index: Int) -> Int? {
        guard index >= 0, index < min(rowCount, 9) else { return nil }
        return index + 1
    }

    static func digit(forKeyEvent event: NSEvent) -> Int? {
        guard let chars = event.charactersIgnoringModifiers, chars.count == 1,
              let value = Int(chars), (1...9).contains(value) else {
            return nil
        }
        return value
    }

    static func item<T, ID: Hashable>(
        forDigit digit: Int,
        displayed: [ID],
        current items: [T],
        id keyPath: KeyPath<T, ID>
    ) -> T? {
        let index = digit - 1
        guard index >= 0, index < displayed.count else { return nil }
        let targetId = displayed[index]
        return items.first { $0[keyPath: keyPath] == targetId }
    }
}

enum TerminalNotificationClipboard {
    @MainActor
    static func copy(_ notification: TerminalNotification, workspaceTitle: String? = nil) {
        let header = [workspaceTitle, notification.title]
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: " — ")
        let text = [header, notification.subtitle, notification.body]
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: "\n")
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }
}

struct RestoredPanelUnreadIndicator: Equatable, Hashable, Sendable {
    var contributesToWorkspaceUnread: Bool

    init(contributesToWorkspaceUnread: Bool = true) {
        self.contributesToWorkspaceUnread = contributesToWorkspaceUnread
    }
}

struct WindowDockUnreadTarget: Hashable, Sendable {
    let windowId: UUID
    let surfaceId: UUID
}

enum TerminalNotificationClickAction: Codable, Equatable, Hashable, Sendable {
    case openNotification(tabId: UUID, surfaceId: UUID?)
    case revealFile(URL)

    static func revealInFinder(path: String) -> Self {
        .revealFile(URL(fileURLWithPath: (path as NSString).expandingTildeInPath))
    }
}

/// Coalesces repeated main-thread UI signals into one callback after a short delay.
@MainActor
final class NotificationBurstCoalescer {
    typealias Cancellation = @MainActor () -> Void
    typealias Scheduler = @MainActor (TimeInterval, @escaping @MainActor () -> Void) -> Cancellation

    private var delay: TimeInterval
    private let schedule: Scheduler
    private var cancelScheduledFlush: Cancellation?
    private var pendingAction: (@MainActor () -> Void)?

    init(
        delay: TimeInterval = 1.0 / 30.0,
        schedule: @escaping Scheduler = { delay, action in
            let boundedDelay = max(0, delay)
            let maximumDelay = Double(Int.max) / 1_000_000_000.0
            let nanoseconds = Int((min(boundedDelay, maximumDelay) * 1_000_000_000.0).rounded(.up))
            let timer = DispatchSource.makeTimerSource(queue: .main)
            timer.schedule(deadline: .now() + .nanoseconds(nanoseconds))
            timer.setEventHandler { MainActor.assumeIsolated { action() } }
            timer.resume()
            return {
                timer.setEventHandler {}
                timer.cancel()
            }
        }
    ) {
        self.delay = max(0, delay)
        self.schedule = schedule
    }

    func signal(delay newDelay: TimeInterval? = nil, _ action: @escaping @MainActor () -> Void) {
        let previousDelay = delay
        if let newDelay { delay = max(0, newDelay) }
        pendingAction = action
        if cancelScheduledFlush != nil, delay != previousDelay {
            cancelScheduledFlush?()
            cancelScheduledFlush = nil
        }
        scheduleFlushIfNeeded()
    }

    func flushNow() {
        cancelScheduledFlush?()
        cancelScheduledFlush = nil
        flush()
    }

    private func scheduleFlushIfNeeded() {
        guard cancelScheduledFlush == nil else { return }
        let scheduledDelay = delay
        cancelScheduledFlush = schedule(scheduledDelay) { [weak self] in
            self?.flush()
        }
    }

    private func flush() {
        cancelScheduledFlush = nil
        guard let action = pendingAction else { return }
        pendingAction = nil
        action()
        if pendingAction != nil {
            scheduleFlushIfNeeded()
        }
    }
}
