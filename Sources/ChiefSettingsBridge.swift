import AppKit
import Bonsplit
import CmuxControlSocket
import CmuxSettings
import Combine
import Foundation
import SwiftUI

/// Lightweight identifier preserved for persisted session decoding after Chief removal.
struct ConversationID: Hashable, Codable, Sendable {
    let rawValue: String
    init(_ rawValue: String) { self.rawValue = rawValue }
    init(rawValue: String) { self.rawValue = rawValue }
}

extension Notification.Name {
    static let cmuxOpenChiefHome = Notification.Name("cmux.chief.openHome")
    static let cmuxToggleChiefHome = Notification.Name("cmux.chief.toggleHome")
    static let cmuxChiefHomeDidActivate = Notification.Name("cmux.chief.homeDidActivate")
}

/// Chief is stripped in cmuxlite; settings bridge reports permanently unavailable/disabled.
enum ChiefSettings {
    static var isAvailable: Bool { false }
    static func isEnabled(in defaults: UserDefaults, isAvailable: Bool = false) -> Bool { false }
    static func harness(in defaults: UserDefaults) -> ChiefHarnessSetting { .defaultHarness }
    static func model(in defaults: UserDefaults) -> String? { nil }
    static func effort(in defaults: UserDefaults) -> String? { nil }
    static func dangerouslySkipPermissions(in defaults: UserDefaults) -> Bool { false }

    static var isEnabled: Bool { false }
    static var harness: ChiefHarnessSetting { .defaultHarness }
    static var model: String? { nil }
    static var effort: String? { nil }
    static var dangerouslySkipPermissions: Bool { false }

    static func setEnabled(_ enabled: Bool, in defaults: UserDefaults = .standard) {}
    static func setHarness(_ harness: ChiefHarnessSetting, in defaults: UserDefaults = .standard) {}
    static func setModel(_ model: String?, in defaults: UserDefaults = .standard) {}
    static func setEffort(_ effort: String?, in defaults: UserDefaults = .standard) {}
}

enum ChiefStrings {
    static let chiefName = "Chief"
    static let home = "Home"
    static let settingsDangerousPermissions = "Skip permission prompts"
}

@MainActor
final class ChiefService: ObservableObject {
    struct ConversationSummary: Identifiable {
        let id: ConversationID
        let title: String
    }
    static let shared = ChiefService()
    @Published private(set) var conversations: [ConversationSummary] = []
    private init() {}
    func start() {}
    func stopBecauseDisabled() {}
}

@MainActor
final class ChiefPaneDragRegistry {
    static let shared = ChiefPaneDragRegistry()
    private init() {}
    func contains(_ id: UUID) -> Bool { false }
    func conversationID(for id: UUID) -> ConversationID? { nil }
    func discard(_ id: UUID) {}
}

@MainActor
final class ChiefPanel: Panel {
    let id: UUID
    let stableSurfaceIdentity = PanelStableSurfaceIdentity()
    let panelType: PanelType = .chief
    let isHome: Bool
    var isProtectedHome: Bool { false }
    @Published var conversationID: ConversationID?
    @Published private(set) var focusRequestGeneration = 0

    var displayTitle: String { ChiefStrings.chiefName }
    var displayIcon: String? { Self.iconSystemName }

    static let iconSystemName = "bubble.left.and.bubble.right"
    static let iconAssetName = "ChiefAvatar"

    init(id: UUID = UUID(), conversationID: ConversationID? = nil, isHome: Bool = false) {
        self.id = id
        self.conversationID = conversationID
        self.isHome = isHome
    }

    func close() {}
    func focus() {}
    func unfocus() {}
    func triggerFlash(reason: WorkspaceAttentionFlashReason) {}
}

struct ChiefPanelView: View {
    let panel: ChiefPanel
    let tabManager: TabManager?
    let isFocused: Bool
    let isVisibleInUI: Bool
    var body: some View { EmptyView() }
}

@MainActor
struct ChiefHomeNavigation {
    static let homeGroupExternalID = "cmux.chief.home"
    static let hiddenConversationsKey = "chief.home.hiddenConversations"

    let sidebarSelectionState: SidebarSelectionState
    let tabManager: TabManager

    func open() {}
    func toggle() {}
    func leave() {
        if sidebarSelectionState.selection == .home { sidebarSelectionState.selection = .tabs }
    }

    @discardableResult
    static func ensureHome(in manager: TabManager) -> Workspace? { nil }
    static func removeHome(in manager: TabManager) {}
    static func newConversation(in manager: TabManager) {}
    static func restoreConversations(in manager: TabManager) {}
    static func notification(
        _ notification: Notification,
        targets window: NSWindow?,
        sidebarSelectionState: SidebarSelectionState
    ) -> Bool { false }
}

extension AppDelegate {
    @discardableResult
    func openChiefHome(preferredWindow: NSWindow? = nil, toggle: Bool = false, source: String) -> Bool { false }
    @discardableResult
    func openChiefInRightDock(conversationID: ConversationID, preferredWindow: NSWindow? = nil) -> Bool { false }
    func startChiefIfEnabled() {}
    func leaveChiefHome(in tabManager: TabManager?) {}
}

extension DockSplitStore {
    func removeChiefPanels() {}
    @discardableResult
    func openOrFocusChiefSurface(
        conversationID: ConversationID?,
        focus: Bool = true,
        preferredPane: PaneID? = nil
    ) -> UUID? { nil }
}

extension Workspace {
    var isChiefHome: Bool { false }
    var holdsChiefPane: Bool { false }
    var holdsChiefHomePane: Bool { false }

    @discardableResult
    func duplicateChiefSurface(
        _ home: ChiefPanel,
        inPane paneId: PaneID,
        atIndex index: Int? = nil,
        focus: Bool = true
    ) -> Bool { false }

    @discardableResult
    func newChiefSurface(
        inPane paneId: PaneID,
        conversationID: ConversationID? = nil,
        isHome: Bool = false,
        focus: Bool? = nil,
        targetIndex: Int? = nil
    ) -> ChiefPanel? { nil }

    func restoreChiefSurface(inPane paneId: PaneID, snapshot: SessionChiefPanelSnapshot) -> ChiefPanel? { nil }

    @discardableResult
    func openOrFocusChiefSurface(
        inPane paneId: PaneID,
        conversationID: ConversationID? = nil,
        focus: Bool = true
    ) -> ChiefPanel? { nil }

    @discardableResult
    func newChiefSplit(
        from panelId: UUID,
        orientation: SplitOrientation,
        insertFirst: Bool = false,
        conversationID: ConversationID? = nil,
        focus: Bool = true,
        initialDividerPosition: CGFloat? = nil
    ) -> ChiefPanel? { nil }
}

extension TerminalController {
    func chiefMobileResult(method: String, params: [String: Any]) async -> V2CallResult {
        .err(code: "unsupported", message: "Chief is disabled in cmuxlite", data: nil)
    }

    nonisolated func chiefResponse(_ request: ControlRequest) async -> String {
        Self.v2Encoder.response(
            id: request.id,
            Self.controlCallResult(fromLegacy: .err(code: "unsupported", message: "Chief is disabled in cmuxlite", data: nil))
        )
    }
}

