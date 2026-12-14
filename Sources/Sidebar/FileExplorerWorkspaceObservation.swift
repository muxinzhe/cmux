import Combine
import Foundation

/// Observes a workspace's active terminal directory and SSH connection state so
/// Files, Git Source Control, and Git Graph stay synced with `cd`, tab/split
/// focus switches, and SSH connection transitions.
@MainActor
final class FileExplorerWorkspaceObservation {
    weak var workspace: Workspace?
    private let resolver: FileExplorerWorkspaceRootResolver
    private let apply: (FileExplorerWorkspaceRoot) -> Void
    private var previous: FileExplorerWorkspaceRoot?
    private var lastActiveTerminalDirectory: String?
    private var catalogObserver: NSObjectProtocol?
    private var directoryObserver: NSObjectProtocol?
    private var workspaceStateCancellable: AnyCancellable?
    private var bindingChangesTask: Task<Void, Never>?

    init(workspace: Workspace, resolver: FileExplorerWorkspaceRootResolver,
         apply: @escaping (FileExplorerWorkspaceRoot) -> Void) {
        self.workspace = workspace
        self.resolver = resolver
        self.apply = apply

        directoryObserver = NotificationCenter.default.addObserver(
            forName: .workspaceCurrentDirectoryDidChange,
            object: nil,
            queue: .main
        ) { [weak self, weak workspace] notification in
            MainActor.assumeIsolated {
                guard let self, let workspace,
                      (notification.object as? Workspace) === workspace ||
                        (notification.userInfo?["workspaceId"] as? UUID) == workspace.id else { return }
                self.refresh()
            }
        }

        catalogObserver = NotificationCenter.default.addObserver(
            forName: SurfaceCatalog.didChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self, weak workspace] notification in
            MainActor.assumeIsolated {
                guard let self, let workspace,
                      let machine = workspace.cloudVMBinding?.vmID else { return }
                if let changedMachines = notification.userInfo?["machines"] as? [String],
                   !changedMachines.contains(machine) { return }
                self.refresh()
            }
        }

        // Observe live per-panel directory reports, workspace directory updates, and
        // SSH connection state transitions so Files & Git follow `cd` and SSH connect immediately.
        workspaceStateCancellable = Publishers.MergeMany(
            workspace.$panelDirectories.map { _ in () }.eraseToAnyPublisher(),
            workspace.$panelTitles.map { _ in () }.eraseToAnyPublisher(),
            workspace.$currentDirectory.map { _ in () }.eraseToAnyPublisher(),
            workspace.$activeRemoteTerminalSessionCount.map { _ in () }.eraseToAnyPublisher(),
            workspace.$remoteConfiguration.map { _ in () }.eraseToAnyPublisher(),
            workspace.$remoteConnectionState.map { _ in () }.eraseToAnyPublisher(),
            workspace.$remoteConnectionDetail.map { _ in () }.eraseToAnyPublisher(),
            workspace.$remoteDaemonStatus.map { _ in () }.eraseToAnyPublisher()
        )
        .receive(on: RunLoop.main)
        .sink { [weak self] _ in
            self?.refresh()
        }

        observeFocusedPanelChanges()

        bindingChangesTask = Task { @MainActor [weak self, weak workspace] in
            guard let workspace else { return }
            for await _ in workspace.cloudBindingState.changes() {
                guard let self, self.workspace === workspace else { return }
                self.refresh()
            }
        }
    }

    private func observeFocusedPanelChanges() {
        guard let workspace else { return }
        withObservationTracking {
            _ = workspace.surfaceList.focusedPanelId
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, self.workspace != nil else { return }
                self.refresh()
                self.observeFocusedPanelChanges()
            }
        }
    }

    func refresh(force: Bool = false) {
        guard let workspace else { return }
        // Remember the focused terminal's live directory before resolving, so
        // focusing a FilePreview / GitGraph / Diff tab preserves that folder.
        if let focusedId = workspace.focusedPanelId,
           workspace.terminalPanel(for: focusedId) != nil,
           let dir = workspace.reportedPanelDirectory(panelId: focusedId)?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !dir.isEmpty {
            lastActiveTerminalDirectory = dir
        }

        let root = resolver.resolve(
            workspace,
            lastActiveTerminalDirectory: lastActiveTerminalDirectory
        )
        guard force || previous != root else { return }
        previous = root
        apply(root)
    }

    func stop() {
        bindingChangesTask?.cancel()
        bindingChangesTask = nil
        workspaceStateCancellable?.cancel()
        workspaceStateCancellable = nil
        if let directoryObserver {
            NotificationCenter.default.removeObserver(directoryObserver)
            self.directoryObserver = nil
        }
        if let catalogObserver {
            NotificationCenter.default.removeObserver(catalogObserver)
            self.catalogObserver = nil
        }
        workspace = nil
    }

    deinit {
        bindingChangesTask?.cancel()
        workspaceStateCancellable?.cancel()
        if let directoryObserver { NotificationCenter.default.removeObserver(directoryObserver) }
        if let catalogObserver { NotificationCenter.default.removeObserver(catalogObserver) }
    }
}
