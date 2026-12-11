import Bonsplit
import Foundation

enum IMessageModeSettings {
    static let key = "app.iMessageMode"
    static let defaultValue = false

    static func isEnabled(defaults: UserDefaults = .standard) -> Bool {
        if defaults.object(forKey: key) == nil {
            return defaultValue
        }
        return defaults.bool(forKey: key)
    }
}

/// Per-workspace-group behavior knobs for sidebar iMessage mode.
///
/// - `sortInsideGroups` (default true): when iMessage mode floats workspaces
///   by latest unread, members within a group sort by unread while the group
///   section position stays put.
/// - `floatGroups` (default false): when true, the group section itself
///   reorders by its most-recent unread member.
///
/// Both knobs are persisted to UserDefaults via the keys below and mirrored
/// in `~/.config/cmux/cmux.json` under `sidebar.imessageMode.*`. The sort
/// path treats the current build as passthrough until the broader iMessage
/// sort logic exists; the knobs land here so user-set values survive the
/// upgrade that activates the behavior.
enum IMessageModeGroupSortSettings {
    static let sortInsideGroupsKey = "app.iMessageMode.sortInsideGroups"
    static let floatGroupsKey = "app.iMessageMode.floatGroups"
    static let sortInsideGroupsDefault = true
    static let floatGroupsDefault = false

    static func sortInsideGroups(defaults: UserDefaults = .standard) -> Bool {
        if defaults.object(forKey: sortInsideGroupsKey) == nil {
            return sortInsideGroupsDefault
        }
        return defaults.bool(forKey: sortInsideGroupsKey)
    }

    static func floatGroups(defaults: UserDefaults = .standard) -> Bool {
        if defaults.object(forKey: floatGroupsKey) == nil {
            return floatGroupsDefault
        }
        return defaults.bool(forKey: floatGroupsKey)
    }

    static func setSortInsideGroups(_ value: Bool, defaults: UserDefaults = .standard) {
        if value == sortInsideGroupsDefault {
            defaults.removeObject(forKey: sortInsideGroupsKey)
        } else {
            defaults.set(value, forKey: sortInsideGroupsKey)
        }
    }

    static func setFloatGroups(_ value: Bool, defaults: UserDefaults = .standard) {
        if value == floatGroupsDefault {
            defaults.removeObject(forKey: floatGroupsKey)
        } else {
            defaults.set(value, forKey: floatGroupsKey)
        }
    }
}

extension TabManager {
    private enum ConversationMessageKind {
        case promptSubmission
        case assistantFinal
    }

    @discardableResult
    func handlePromptSubmit(
        workspaceId: UUID,
        message: String?,
        submittedLength: Int? = nil,
        iMessageModeEnabled: Bool = IMessageModeSettings.isEnabled(),
        surfaceId: String? = nil
    ) -> (messageRecorded: Bool, reordered: Bool, index: Int)? {
        handleConversationMessage(
            workspaceId: workspaceId,
            message: message,
            submittedLength: submittedLength,
            iMessageModeEnabled: iMessageModeEnabled,
            kind: .promptSubmission,
            reorderWithoutMessage: true,
            surfaceId: surfaceId
        )
    }

    @discardableResult
    func handleAssistantFinalMessage(
        workspaceId: UUID,
        message: String?,
        iMessageModeEnabled: Bool = IMessageModeSettings.isEnabled()
    ) -> (messageRecorded: Bool, reordered: Bool, index: Int)? {
        handleConversationMessage(
            workspaceId: workspaceId,
            message: message,
            iMessageModeEnabled: iMessageModeEnabled,
            kind: .assistantFinal,
            reorderWithoutMessage: false,
            surfaceId: nil
        )
    }

    private func handleConversationMessage(
        workspaceId: UUID,
        message: String?,
        submittedLength: Int? = nil,
        iMessageModeEnabled: Bool,
        kind: ConversationMessageKind,
        reorderWithoutMessage: Bool,
        surfaceId: String?
    ) -> (messageRecorded: Bool, reordered: Bool, index: Int)? {
        guard let originalIndex = tabs.firstIndex(where: { $0.id == workspaceId }) else {
            return nil
        }

        let workspace = tabs[originalIndex]
        let hasMessage = Workspace.conversationMessagePreview(from: message) != nil
        let messageRecorded: Bool
        switch kind {
        case .promptSubmission:
            messageRecorded = workspace.recordSubmittedMessage(
                message,
                panelId: Self.panelId(in: workspace, forSurfaceId: surfaceId)
            )
            if messageRecorded {
                CmuxEventBus.shared.publishWorkspacePromptSubmitted(
                    workspaceId: workspaceId,
                    message: message,
                    preview: Workspace.conversationMessagePreview(from: message),
                    submittedLength: submittedLength
                )
            }
        case .assistantFinal:
            guard iMessageModeEnabled else {
                return (false, false, originalIndex)
            }
            messageRecorded = workspace.recordConversationMessage(message)
        }
        guard iMessageModeEnabled else {
            return (messageRecorded, false, originalIndex)
        }
        guard messageRecorded || reorderWithoutMessage || hasMessage else {
            return (messageRecorded, false, originalIndex)
        }
        moveTabToTop(workspaceId)
        let newIndex = tabs.firstIndex(where: { $0.id == workspaceId }) ?? originalIndex
        return (messageRecorded, newIndex != originalIndex, newIndex)
    }

    /// Resolves a hook-reported surface id to the panel it belongs to.
    ///
    /// Hook payloads carry `CMUX_SURFACE_ID`, which is a surface id for split
    /// panes but already a panel id for the simple case, so both shapes are
    /// accepted the same way the focused-notification seam accepts them.
    private static func panelId(in workspace: Workspace, forSurfaceId surfaceId: String?) -> UUID? {
        guard let surfaceId,
              let uuid = UUID(uuidString: surfaceId.trimmingCharacters(in: .whitespacesAndNewlines))
        else { return nil }
        if workspace.panels[uuid] != nil { return uuid }
        return workspace.panelIdFromSurfaceId(TabID(uuid: uuid))
    }
}

extension Workspace {
    static func conversationMessagePreview(from message: String?, maxLength: Int = 240) -> String? {
        guard let message else { return nil }
        let collapsed = message
            .split(whereSeparator: { $0.isWhitespace })
            .joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !collapsed.isEmpty else { return nil }
        guard collapsed.count > maxLength else { return collapsed }
        return "\(collapsed.prefix(maxLength))..."
    }
}
