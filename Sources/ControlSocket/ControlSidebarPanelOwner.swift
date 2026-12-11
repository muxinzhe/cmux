import CmuxSidebar
import Darwin
import Foundation

/// The current owner of panel-scoped sidebar and agent runtime mutations.
@MainActor
enum ControlSidebarPanelOwner {
    case workspace(Workspace)
    case dock(DockSplitStore)

    var id: UUID {
        switch self {
        case .workspace(let workspace): workspace.id
        case .dock(let dock): dock.workspaceId
        }
    }

    func statusEntry(key: String, panelId: UUID?) -> SidebarStatusEntry? {
        switch self {
        case .workspace(let workspace):
            // A pane compares against its own last report, so its first report
            // is recorded even when another pane already wrote the same text.
            if let panelId, workspace.panels[panelId] != nil {
                return workspace.agentStatusEntry(key: key, panelId: panelId)
            } else {
                return workspace.statusEntries[key]
            }
        case .dock:
            return nil
        }
    }

    func setStatusEntry(_ entry: SidebarStatusEntry, key: String, panelId: UUID?) {
        switch self {
        case .workspace(let workspace): workspace.setStatusEntry(entry, key: key, panelId: panelId)
        case .dock:
            _ = (entry, key, panelId)
        }
    }

    func clearStatusEntry(key: String, panelId: UUID?) {
        switch self {
        case .workspace(let workspace):
            workspace.clearStatusEntry(key: key, panelId: panelId)
        case .dock:
            _ = (key, panelId)
        }
    }

    @discardableResult
    func recordAgentPID(key: String, pid: pid_t, panelId: UUID?) -> Bool {
        switch self {
        case .workspace(let workspace):
            return workspace.recordAgentPID(key: key, pid: pid, panelId: panelId)
        case .dock:
            _ = (key, pid, panelId)
            return false
        }
    }

    func setAgentLifecycle(
        key: String,
        panelId: UUID?,
        lifecycle: AgentHibernationLifecycleState
    ) {
        switch self {
        case .workspace(let workspace):
            workspace.setAgentLifecycle(key: key, panelId: panelId, lifecycle: lifecycle)
        case .dock(let dock):
            guard let panelId else { return }
            dock.setAgentLifecycle(key: key, panelId: panelId, lifecycle: lifecycle)
        }
    }

    @discardableResult
    func clearAgentLifecycle(key: String, panelId: UUID?) -> Bool {
        switch self {
        case .workspace(let workspace):
            return workspace.clearAgentLifecycle(key: key, panelId: panelId)
        case .dock(let dock):
            guard let panelId else { return false }
            return dock.clearAgentLifecycle(key: key, panelId: panelId)
        }
    }

    func clearAgentPID(
        key: String,
        panelId: UUID?,
        clearStatus: Bool,
        requireOwnedKey: Bool = false
    ) {
        switch self {
        case .workspace(let workspace):
            workspace.clearAgentPID(
                key: key,
                panelId: panelId,
                clearStatus: clearStatus,
                requireOwnedKey: requireOwnedKey
            )
        case .dock:
            _ = (key, panelId, clearStatus, requireOwnedKey)
        }
    }

    private static func normalizedOptionValue(_ value: String?) -> String? {
        guard let value else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}
