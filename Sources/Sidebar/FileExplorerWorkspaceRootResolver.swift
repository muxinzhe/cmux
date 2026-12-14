import Foundation

/// Resolves the Files & Git sidebar root for local and native SSH workspaces,
/// following the active terminal's reported directory and preserving it when
/// focus temporarily moves to a non-terminal tab (File Preview, Git Graph, Diff).
@MainActor
struct FileExplorerWorkspaceRootResolver {
    init() {}

    func resolve(
        _ workspace: Workspace,
        lastActiveTerminalDirectory: String? = nil
    ) -> FileExplorerWorkspaceRoot {
        if workspace.usesRemoteDirectoryProvenance || workspace.cloudVMBinding?.vmID.hasPrefix("ssh:") == true {
            guard let configuration = workspace.remoteConfiguration,
                  configuration.transport == .ssh else { return .none }
            let resolvedRemoteDir = resolveRemoteDirectory(
                in: workspace,
                lastActiveTerminalDirectory: lastActiveTerminalDirectory
            )
            return .remoteSSH(
                workspaceId: workspace.id,
                connection: SSHFileExplorerConnection(
                    destination: configuration.destination,
                    port: configuration.port,
                    identityFile: configuration.identityFile,
                    sshOptions: configuration.fileOperationSSHOptions
                ),
                displayTarget: configuration.displayTarget,
                rootPath: resolvedRemoteDir,
                isAvailable: workspace.remoteConnectionState == .connected,
                unavailableDetail: workspace.remoteConnectionDetail ?? workspace.remoteDaemonStatus.detail
            )
        }

        let resolvedLocalDir = resolveLocalDirectory(
            in: workspace,
            lastActiveTerminalDirectory: lastActiveTerminalDirectory
        )
        return .local(workspaceId: workspace.id, path: resolvedLocalDir)
    }

    private func resolveRemoteDirectory(
        in workspace: Workspace,
        lastActiveTerminalDirectory: String?
    ) -> String? {
        // 1. If the currently focused panel is a terminal with a live reported directory, trust it first.
        if let focusedId = workspace.focusedPanelId,
           workspace.terminalPanel(for: focusedId) != nil,
           let focusedDir = normalizedNonEmpty(workspace.reportedPanelDirectory(panelId: focusedId)) {
            return focusedDir
        }

        // 2. Next prefer Workspace's consensus trusted remote directory.
        if let trusted = normalizedNonEmpty(workspace.trustedRemoteCurrentDirectory) {
            return trusted
        }

        // 3. When focus moved to a non-terminal tab (File Preview / Git Graph / Diff),
        //    keep the last active terminal's remote directory instead of jumping back to $HOME.
        if let focusedId = workspace.focusedPanelId,
           workspace.terminalPanel(for: focusedId) == nil,
           let remembered = normalizedNonEmpty(lastActiveTerminalDirectory) {
            return remembered
        }

        // 4. Fallback: pick any remote terminal panel that has already reported a directory.
        for panelId in workspace.panels.keys where workspace.terminalPanel(for: panelId) != nil {
            if let dir = normalizedNonEmpty(workspace.reportedPanelDirectory(panelId: panelId)) {
                return dir
            }
        }

        // 5. On initial SSH open/restore before the remote shell emits a fresh OSC 7,
        //    use persisted/observed remote panelDirectories or workspace.currentDirectory
        //    (excluding local macOS home paths so we never leak /Users/... onto Linux).
        if let focusedId = workspace.focusedPanelId,
           workspace.terminalPanel(for: focusedId) != nil,
           let rawDir = normalizedRemoteCandidate(workspace.panelDirectories[focusedId]) {
            return rawDir
        }
        for panelId in workspace.panels.keys where workspace.terminalPanel(for: panelId) != nil {
            if let rawDir = normalizedRemoteCandidate(workspace.panelDirectories[panelId]) {
                return rawDir
            }
        }
        if let rawWorkspaceDir = normalizedRemoteCandidate(workspace.currentDirectory) {
            return rawWorkspaceDir
        }

        // 6. Parse remote directory from terminal title (e.g. "user@host: ~/code/attrtl"),
        //    which many remote shells set via PS1 even without OSC 7 shell integration.
        if let focusedId = workspace.focusedPanelId,
           let terminal = workspace.terminalPanel(for: focusedId),
           let titleDir = Self.extractRemoteDirectoryFromTerminalTitle(
               workspace.panelTitles[focusedId] ?? terminal.displayTitle
           ) {
            return titleDir
        }
        for (panelId, panel) in workspace.panels where panel is TerminalPanel {
            if let titleDir = Self.extractRemoteDirectoryFromTerminalTitle(
                workspace.panelTitles[panelId] ?? panel.displayTitle
            ) {
                return titleDir
            }
        }

        return normalizedNonEmpty(lastActiveTerminalDirectory)
    }

    private func normalizedRemoteCandidate(_ path: String?) -> String? {
        guard let trimmed = normalizedNonEmpty(path) else { return nil }
        let localHome = FileManager.default.homeDirectoryForCurrentUser.path
        if trimmed == localHome || trimmed.hasPrefix(localHome + "/") {
            return nil
        }
        return trimmed
    }

    /// Extracts a remote path (absolute `/...` or tilde `~/...`) from common SSH
    /// prompt titles such as `"user@host: ~/code/project"` or `"host:/srv/app"`.
    private static func extractRemoteDirectoryFromTerminalTitle(_ title: String) -> String? {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        let candidate: String
        if let colonIndex = trimmed.firstIndex(of: ":") {
            let afterColon = trimmed[trimmed.index(after: colonIndex)...]
                .trimmingCharacters(in: .whitespacesAndNewlines)
            candidate = afterColon
        } else {
            candidate = trimmed
        }

        guard candidate == "~" || candidate.hasPrefix("~/") || candidate.hasPrefix("/") else {
            return nil
        }
        // Reject obvious local macOS paths.
        let localHome = FileManager.default.homeDirectoryForCurrentUser.path
        if candidate == localHome || candidate.hasPrefix(localHome + "/") {
            return nil
        }
        return candidate
    }

    private func resolveLocalDirectory(
        in workspace: Workspace,
        lastActiveTerminalDirectory: String?
    ) -> String {
        // 1. If the focused panel is a local terminal with a reported directory, follow it directly.
        if let focusedId = workspace.focusedPanelId,
           workspace.terminalPanel(for: focusedId) != nil,
           !workspace.isRemoteTerminalSurface(focusedId) {
            if let panelDir = normalizedNonEmpty(workspace.reportedPanelDirectory(panelId: focusedId)) {
                return panelDir
            }
            if let requested = normalizedNonEmpty(workspace.terminalPanel(for: focusedId)?.requestedWorkingDirectory) {
                return requested
            }
        }

        // 2. When focus is on a non-terminal tab (File Preview / Git Graph / Diff), keep the
        //    last active terminal's directory if it still exists on disk.
        if let focusedId = workspace.focusedPanelId,
           workspace.terminalPanel(for: focusedId) == nil,
           let remembered = normalizedNonEmpty(lastActiveTerminalDirectory),
           FileManager.default.fileExists(atPath: remembered) {
            return remembered
        }

        // 3. Fallback to workspace.currentDirectory (or home).
        if let workspaceDir = normalizedNonEmpty(workspace.currentDirectory) {
            return workspaceDir
        }

        return FileManager.default.homeDirectoryForCurrentUser.path
    }

    private func normalizedNonEmpty(_ path: String?) -> String? {
        guard let path else { return nil }
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}
