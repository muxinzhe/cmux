import AppKit
import Bonsplit
import Foundation

/// Resolves the live in-process source behind an opaque pane-transfer payload.
struct PaneTransferSourceResolver {
    enum Source: Equatable {
        case filePreview(FilePreviewDragEntry)
        /// A Cloud tree row: catalog resources (terminals, screens, browsers) on this Mac or a
        /// machine — one, or a whole workspace's worth.
        case surfaceResources(SurfaceResourceGroup)
        /// A sidebar workspace row: dropping it on a pane merges its tabs there.
        case workspaceMerge(UUID)
        case rightSidebarTool(RightSidebarMode)
        case surface
    }

    typealias TabTransferRegistry = @MainActor () -> TabDragTransferRegistry?
    typealias FilePreviewLookup = @MainActor (UUID) -> FilePreviewDragEntry?
    typealias SurfaceResourceLookup = @MainActor (UUID) -> SurfaceResourceGroup?
    typealias LivenessLookup = @MainActor (UUID) -> Bool
    typealias WorkspaceMergeLookup = @MainActor (UUID) -> UUID?

    private let tabTransferRegistry: TabTransferRegistry
    private let filePreview: FilePreviewLookup
    private let surfaceResource: SurfaceResourceLookup
    private let surfaceIsLive: LivenessLookup
    private let workspaceMerge: WorkspaceMergeLookup

    init(
        tabTransferRegistry: @escaping TabTransferRegistry = {
            AppDelegate.shared?.tabDragTransferRegistry
        },
        filePreview: @escaping FilePreviewLookup = { id in
            FilePreviewDragRegistry.shared.entry(id: id)
        },
        surfaceResource: @escaping SurfaceResourceLookup = { id in
            SurfaceResourceDragRegistry.shared.group(id: id)
        },
        surfaceIsLive: @escaping LivenessLookup = { id in
            AppDelegate.shared?.locateContainerSurface(tabId: id) != nil
        },
        workspaceMerge: @escaping WorkspaceMergeLookup = { id in
            WorkspaceMergeDragRegistry.shared.workspaceId(id: id)
        }
    ) {
        self.tabTransferRegistry = tabTransferRegistry
        self.filePreview = filePreview
        self.surfaceResource = surfaceResource
        self.surfaceIsLive = surfaceIsLive
        self.workspaceMerge = workspaceMerge
    }

    /// Resolves only an opaque live Bonsplit capability into one transfer model.
    ///
    /// A JSON payload from an earlier implementation can remain on AppKit's
    /// drag pasteboard after completion. Falling back to that payload would
    /// recreate a source from stale identity, so destination routing is gated
    /// exclusively by the injected live registry.
    @MainActor
    func transfer(from pasteboard: NSPasteboard) -> PaneDragTransfer? {
        let injectedRegistry = tabTransferRegistry()
        let transfer: TabDragTransfer?
        if let app = AppDelegate.shared,
           let injectedRegistry,
           injectedRegistry === app.tabDragTransferRegistry {
            transfer = app.liveTabDragCapabilityResolver.resolve(from: pasteboard)
        } else {
            transfer = injectedRegistry?.resolve(from: pasteboard)
        }
        guard let transfer else {
            return nil
        }
        return PaneDragTransfer(tabDragTransfer: transfer)
    }

    /// Captures the live source value so execution does not re-read mutable drag state.
    @MainActor
    func source(for transfer: PaneDragTransfer) -> Source? {
        guard transfer.isFromCurrentProcess else { return nil }
        if let mode = transfer.rightSidebarToolMode { return .rightSidebarTool(mode) }
        if let source = registeredSource(id: transfer.tabId) {
            return source
        }
        if surfaceIsLive(transfer.tabId) { return .surface }
        return nil
    }

    /// Resolves a synthetic source registered outside Bonsplit's live tab model.
    @MainActor
    func registeredSource(id: UUID, pasteboard: NSPasteboard = NSPasteboard(name: .drag)) -> Source? {
        if let transfer = transfer(from: pasteboard), transfer.tabId == id,
           let mode = transfer.rightSidebarToolMode { return .rightSidebarTool(mode) }
        if let entry = filePreview(id) { return .filePreview(entry) }
        if let group = surfaceResource(id) { return .surfaceResources(group) }
        if let workspaceId = workspaceMerge(id) { return .workspaceMerge(workspaceId) }
        return nil
    }

    /// Ends registry ownership only after the resolved source was handled.
    @MainActor
    func finish(_ source: Source, id: UUID) {
        switch source {
        case .filePreview:
            FilePreviewDragRegistry.shared.discard(id: id)
        case .surfaceResources:
            SurfaceResourceDragRegistry.shared.discard(id: id)
        case .workspaceMerge:
            WorkspaceMergeDragRegistry.shared.discard(id: id)
        case .surface, .rightSidebarTool:
            break
        }
    }

    /// Revokes routing for an accepted source while preserving native ownership.
    ///
    /// A live Bonsplit source is completed by its AppKit `endedAt` callback;
    /// this method only removes the capability used to route subsequent drops.
    @MainActor
    func finishAcceptedDrop(
        _ source: Source,
        id: UUID,
        pasteboard: NSPasteboard
    ) {
        switch source {
        case .surface, .rightSidebarTool:
            tabTransferRegistry()?.finish(from: pasteboard)
        case .filePreview, .surfaceResources, .workspaceMerge:
            finish(source, id: id)
        }
    }
}

@MainActor
final class SurfaceResourceDragRegistry {
    static let shared = SurfaceResourceDragRegistry()

    private enum State {
        case idle
        case active(id: UUID, group: SurfaceResourceGroup)
    }

    private var state: State = .idle

    func register(_ group: SurfaceResourceGroup) -> UUID {
        let id = UUID()
        state = .active(id: id, group: group)
        return id
    }

    func group(id: UUID) -> SurfaceResourceGroup? {
        guard case .active(let activeID, let group) = state, activeID == id else { return nil }
        return group
    }

    func discard(id: UUID) {
        guard group(id: id) != nil else { return }
        state = .idle
    }
}
