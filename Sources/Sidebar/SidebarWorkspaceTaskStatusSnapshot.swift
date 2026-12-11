import CmuxWorkspaces
import Foundation

/// Status-menu inputs belong to the same cached workspace projection as its
/// visible row. Selection, hover and catalog updates must not re-walk panes.
struct SidebarWorkspaceTaskStatusSnapshot: Equatable {
    var inferred: WorkspaceTaskStatus = .todo
    var activeOverride: WorkspaceTaskStatus?
    var isHidden = false

    @MainActor
    static func capture(workspace: Workspace, orderedPanelIds: [UUID]) -> Self {
        _ = (workspace, orderedPanelIds)
        return Self(inferred: .todo, activeOverride: nil, isHidden: true)
    }
}
