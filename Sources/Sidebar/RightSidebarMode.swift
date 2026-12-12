import AppKit

/// Mode shown in the right sidebar (the panel toggled by ⌘⌥B).
enum RightSidebarMode: String, CaseIterable, Codable, Sendable {
    case files
    case find
    case git
    case gitGraph = "git-graph"
    case sessions
    case feed
    case dock
    case machines
    case customSidebar = "custom-sidebar"

    var label: String {
        switch self {
        case .files: return String(localized: "rightSidebar.mode.files", defaultValue: "Files")
        case .find: return String(localized: "rightSidebar.mode.find", defaultValue: "Find")
        case .git: return String(localized: "rightSidebar.mode.git", defaultValue: "Git")
        case .gitGraph: return String(localized: "rightSidebar.mode.gitGraph", defaultValue: "Graph")
        case .sessions: return String(localized: "rightSidebar.mode.sessions", defaultValue: "Vault")
        case .feed: return String(localized: "rightSidebar.mode.feed", defaultValue: "Feed")
        case .dock: return String(localized: "rightSidebar.mode.dock", defaultValue: "Dock")
        case .machines: return String(localized: "rightSidebar.mode.machines", defaultValue: "Cloud")
        case .customSidebar: return String(localized: "rightSidebar.mode.customSidebar", defaultValue: "Custom")
        }
    }


    var symbolName: String {
        switch self {
        case .files: return "folder"
        case .find: return "magnifyingglass"
        case .git: return "arrow.triangle.branch"
        case .gitGraph: return "point.3.connected.trianglepath.dotted"
        case .sessions: return "books.vertical"
        case .feed: return "dot.radiowaves.left.and.right"
        case .dock: return "dock.rectangle"
        case .machines: return "cloud"
        case .customSidebar: return "wand.and.stars"
        }
    }

    var shortcutAction: KeyboardShortcutSettings.Action? {
        switch self {
        case .files: return .switchRightSidebarToFiles
        case .find: return .switchRightSidebarToFind
        case .git, .gitGraph: return nil
        case .sessions: return .switchRightSidebarToSessions
        case .feed: return .switchRightSidebarToFeed
        case .dock: return .switchRightSidebarToDock
        case .machines: return .switchRightSidebarToMachines
        case .customSidebar: return nil
        }
    }
}

extension RightSidebarMode {
    static let paneModes: [RightSidebarMode] = [.files, .find, .git, .gitGraph, .machines]

    var canOpenAsPane: Bool {
        Self.paneModes.contains(self)
    }

    /// True when this mode can be hosted as a main-window workspace pane tab.
    /// `.gitGraph` is pane-only (never shown as a right sidebar tab).
    var isAvailableAsPane: Bool {
        if self == .gitGraph { return true }
        return canOpenAsPane && isAvailable()
    }
}
