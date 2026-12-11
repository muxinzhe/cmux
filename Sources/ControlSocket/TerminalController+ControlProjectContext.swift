import AppKit
import Bonsplit
import CmuxControlSocket
import Foundation

/// The project-domain witnesses: the byte-faithful bodies of the former
/// `v2ProjectOpen` / `v2ProjectSet*` / `v2ProjectGetState` /
/// `v2MarkdownOpen` / `v2FileOpen` main-actor blocks (the pure path
/// validation moved into the coordinator), minus the per-read `v2MainSync`
/// hops.
extension TerminalController: ControlProjectContext {

    // MARK: - routing probe

    func controlProjectRoutingResolvesTabManager(routing: ControlRoutingSelectors) -> Bool {
        resolveTabManager(routing: routing) != nil
    }

    // MARK: - project.open

    func controlProjectOpen(
        routing: ControlRoutingSelectors,
        path: String,
        requestedFocus: Bool
    ) -> ControlProjectOpenResolution {
        _ = (routing, path, requestedFocus)
        return .createFailed
    }

    // MARK: - project.set_* / get_state

    func controlProjectSetTab(
        routing: ControlRoutingSelectors,
        surfaceID: UUID?,
        tabRaw: String?
    ) -> ControlProjectSetTabResolution {
        _ = (routing, surfaceID, tabRaw)
        return .panelNotFound
    }

    func controlProjectSetScheme(
        routing: ControlRoutingSelectors,
        surfaceID: UUID?,
        name: String?
    ) -> ControlProjectUpdateResolution {
        _ = (routing, surfaceID, name)
        return .panelNotFound
    }

    func controlProjectSetConfiguration(
        routing: ControlRoutingSelectors,
        surfaceID: UUID?,
        name: String?
    ) -> ControlProjectUpdateResolution {
        _ = (routing, surfaceID, name)
        return .panelNotFound
    }

    func controlProjectSetSelectedTarget(
        routing: ControlRoutingSelectors,
        surfaceID: UUID?,
        name: String?
    ) -> ControlProjectTargetResolution {
        _ = (routing, surfaceID, name)
        return .panelNotFound
    }

    func controlProjectSetSelectedFile(
        routing: ControlRoutingSelectors,
        surfaceID: UUID?,
        path: String?
    ) -> ControlProjectUpdateResolution {
        _ = (routing, surfaceID, path)
        return .panelNotFound
    }

    func controlProjectSetSettingsFilter(
        routing: ControlRoutingSelectors,
        surfaceID: UUID?,
        text: String
    ) -> ControlProjectUpdateResolution {
        _ = (routing, surfaceID, text)
        return .panelNotFound
    }

    func controlProjectGetState(
        routing: ControlRoutingSelectors,
        surfaceID: UUID?
    ) -> ControlProjectStateResolution {
        _ = (routing, surfaceID)
        return .panelNotFound
    }

    // MARK: - markdown.open

    func controlMarkdownOpen(
        routing: ControlRoutingSelectors,
        surfaceID: UUID?,
        filePath: String,
        directionRaw: String,
        fontSize: Double?,
        fontSizeInvalid: Bool,
        requestedFocus: Bool
    ) -> ControlMarkdownOpenResolution {
        guard let tabManager = resolveTabManager(routing: routing) else {
            return .workspaceNotFound
        }
        guard let ws = controlProjectResolveWorkspace(routing: routing, tabManager: tabManager) else {
            return .workspaceNotFound
        }
        v2MaybeFocusWindow(for: tabManager)
        v2MaybeSelectWorkspace(tabManager, workspace: ws)

        let sourceSurfaceId = surfaceID ?? ws.focusedPanelId
        guard let sourceSurfaceId else {
            return .noFocusedSurface
        }
        guard ws.panels[sourceSurfaceId] != nil else {
            return .sourceSurfaceNotFound(sourceSurfaceId)
        }

        let sourcePaneUUID = ws.paneId(forPanelId: sourceSurfaceId)?.id

        guard let direction = parseSplitDirection(directionRaw) else {
            return .invalidDirection
        }
        let orientation: SplitOrientation = direction.isHorizontal ? .horizontal : .vertical
        let insertFirst = (direction == .left || direction == .up)

        if fontSizeInvalid {
            return .invalidFontSize
        }
        let clampedFontSize = fontSize.map { MarkdownFontSizeSettings.clamp($0) }

        let createdPanel = ws.newMarkdownSplit(
            from: sourceSurfaceId,
            orientation: orientation,
            insertFirst: insertFirst,
            filePath: filePath,
            focus: v2FocusAllowed(requested: requestedFocus),
            fontSize: clampedFontSize
        )

        guard let markdownPanelId = createdPanel?.id else {
            return .createFailed
        }

        let targetPaneUUID = ws.paneId(forPanelId: markdownPanelId)?.id
        return .opened(ControlMarkdownOpenResolution.Created(
            windowID: v2ResolveWindowId(tabManager: tabManager),
            workspaceID: ws.id,
            targetPaneID: targetPaneUUID,
            surfaceID: markdownPanelId,
            sourceSurfaceID: sourceSurfaceId,
            sourcePaneID: sourcePaneUUID
        ))
    }

    // MARK: - file.open

    /// `file.open` forwards to the single shared `v2FileOpen` body (also driven
    /// directly by cmuxTests), bridging its Foundation result — one source of
    /// truth, byte-identical wire output.
    func controlFileOpen(params: [String: JSONValue]) -> ControlCallResult {
        switch v2FileOpen(params: params.mapValues(\.foundationObject)) {
        case let .ok(payload):
            return .ok(JSONValue(foundationObject: payload) ?? .object([:]))
        case let .err(code, message, data):
            return .err(code: code, message: message, data: data.flatMap { JSONValue(foundationObject: $0) })
        }
    }

    // MARK: - Resolution helpers (private, file-scoped)

    /// The routing-driven twin of the legacy `v2ResolveWorkspace(params:tabManager:)`.
    private func controlProjectResolveWorkspace(
        routing: ControlRoutingSelectors,
        tabManager: TabManager
    ) -> Workspace? {
        if let wsId = routing.workspaceID {
            return tabManager.tabs.first(where: { $0.id == wsId })
        }
        if let surfaceId = routing.surfaceID {
            return tabManager.tabs.first(where: { $0.panels[surfaceId] != nil })
        }
        if let paneId = routing.paneID, let located = v2LocatePane(paneId) {
            guard located.tabManager === tabManager else { return nil }
            return located.workspace
        }
        guard let wsId = tabManager.selectedTabId else { return nil }
        return tabManager.tabs.first(where: { $0.id == wsId })
    }
}
