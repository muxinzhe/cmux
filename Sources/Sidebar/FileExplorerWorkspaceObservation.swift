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
    private var lastTrustedRemoteDirectoryByPanel: [UUID: String] = [:]
    private var lastObservedTitleDirectoryByPanel: [UUID: String] = [:]
    private var liveTitleDirectoryOverrideByPanel: [UUID: String] = [:]
    private var catalogObserver: NSObjectProtocol?
    private var directoryObserver: NSObjectProtocol?
    private var workspaceStateCancellable: AnyCancellable?
    private var bindingChangesTask: Task<Void, Never>?

    init(workspace: Workspace, resolver: FileExplorerWorkspaceRootResolver,
         apply: @escaping (FileExplorerWorkspaceRoot) -> Void) {
        self.workspace = workspace
        self.resolver = resolver
        self.apply = apply
        seedRemotePanelDirectoryBaselines(from: workspace)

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

        // Observe live per-panel directory reports, focused panel changes, workspace
        // directory updates, and SSH connection state transitions so Files & Git follow
        // `cd`, tab/split switches, and SSH connect immediately.
        workspaceStateCancellable = Publishers.MergeMany(
            workspace.$panelDirectories.map { _ in () }.eraseToAnyPublisher(),
            workspace.$panelTitles.map { _ in () }.eraseToAnyPublisher(),
            workspace.focusedPanelIdPublisher.map { _ in () }.eraseToAnyPublisher(),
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

    private func seedRemotePanelDirectoryBaselines(from workspace: Workspace) {
        guard workspace.usesRemoteDirectoryProvenance || workspace.cloudVMBinding?.vmID.hasPrefix("ssh:") == true else {
            return
        }
        for (panelId, panel) in workspace.panels {
            guard let terminal = panel as? TerminalPanel else { continue }
            if let trusted = workspace.reportedPanelDirectory(panelId: panelId)?
                .trimmingCharacters(in: .whitespacesAndNewlines),
               !trusted.isEmpty {
                lastTrustedRemoteDirectoryByPanel[panelId] = trusted
            }
            if let titleDir = FileExplorerWorkspaceRootResolver.extractRemoteDirectoryFromTerminalTitle(
                workspace.panelTitles[panelId] ?? terminal.displayTitle,
                strictPrompt: true
            ) {
                lastObservedTitleDirectoryByPanel[panelId] = titleDir
            }
        }
    }

    private func updateRemotePanelTitleTracking(in workspace: Workspace) {
        guard workspace.usesRemoteDirectoryProvenance || workspace.cloudVMBinding?.vmID.hasPrefix("ssh:") == true else {
            return
        }
        let validPanelIds = Set(workspace.panels.keys)
        lastTrustedRemoteDirectoryByPanel = lastTrustedRemoteDirectoryByPanel.filter { validPanelIds.contains($0.key) }
        lastObservedTitleDirectoryByPanel = lastObservedTitleDirectoryByPanel.filter { validPanelIds.contains($0.key) }
        liveTitleDirectoryOverrideByPanel = liveTitleDirectoryOverrideByPanel.filter { validPanelIds.contains($0.key) }

        for (panelId, panel) in workspace.panels {
            guard let terminal = panel as? TerminalPanel else { continue }
            let trustedRaw = workspace.reportedPanelDirectory(panelId: panelId)?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let trusted = (trustedRaw?.isEmpty == false) ? trustedRaw : nil
            let titleDir = FileExplorerWorkspaceRootResolver.extractRemoteDirectoryFromTerminalTitle(
                workspace.panelTitles[panelId] ?? terminal.displayTitle,
                strictPrompt: true
            )

            if trusted != lastTrustedRemoteDirectoryByPanel[panelId] {
                if let trusted {
                    lastTrustedRemoteDirectoryByPanel[panelId] = trusted
                } else {
                    lastTrustedRemoteDirectoryByPanel.removeValue(forKey: panelId)
                }
                // A live trusted OSC 7 / relay report supersedes any title-derived fallback.
                liveTitleDirectoryOverrideByPanel.removeValue(forKey: panelId)
                if let titleDir {
                    lastObservedTitleDirectoryByPanel[panelId] = titleDir
                }
            } else if let titleDir, titleDir != lastObservedTitleDirectoryByPanel[panelId] {
                // Terminal prompt title moved to a new remote directory without a newer
                // trusted report (e.g. rotated/dead reverse relay or subshell/tmux).
                lastObservedTitleDirectoryByPanel[panelId] = titleDir
                if titleDir != trusted {
                    liveTitleDirectoryOverrideByPanel[panelId] = titleDir
                }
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
        updateRemotePanelTitleTracking(in: workspace)

        let liveTitleDir: String?
        if let focusedId = workspace.focusedPanelId,
           workspace.terminalPanel(for: focusedId) != nil {
            liveTitleDir = liveTitleDirectoryOverrideByPanel[focusedId]
        } else {
            liveTitleDir = nil
        }

        let root = resolver.resolve(
            workspace,
            lastActiveTerminalDirectory: lastActiveTerminalDirectory,
            liveRemoteTitleDirectory: liveTitleDir
        )

        // Remember the focused terminal's resolved directory so focusing a
        // FilePreview / GitGraph / Diff tab preserves that exact folder.
        if let focusedId = workspace.focusedPanelId,
           workspace.terminalPanel(for: focusedId) != nil {
            switch root {
            case .local(_, let path) where !path.isEmpty:
                lastActiveTerminalDirectory = path
            case .remoteSSH(_, _, _, let path?, _, _) where !path.isEmpty:
                lastActiveTerminalDirectory = path
            default:
                break
            }
        }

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
