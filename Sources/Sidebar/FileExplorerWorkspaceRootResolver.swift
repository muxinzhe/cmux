import Foundation

/// Resolves the Files & Git sidebar root for local and native SSH workspaces,
/// following the active terminal's reported directory and preserving it when
/// focus temporarily moves to a non-terminal tab (File Preview, Git Graph, Diff).
@MainActor
struct FileExplorerWorkspaceRootResolver {
    init() {}

    func resolve(
        _ workspace: Workspace,
        lastActiveTerminalDirectory: String? = nil,
        liveRemoteTitleDirectory: String? = nil
    ) -> FileExplorerWorkspaceRoot {
        if workspace.usesRemoteDirectoryProvenance || workspace.cloudVMBinding?.vmID.hasPrefix("ssh:") == true {
            guard let configuration = workspace.remoteConfiguration,
                  configuration.transport == .ssh else { return .none }
            let resolvedRemoteDir = resolveRemoteDirectory(
                in: workspace,
                lastActiveTerminalDirectory: lastActiveTerminalDirectory,
                liveRemoteTitleDirectory: liveRemoteTitleDirectory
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
        lastActiveTerminalDirectory: String?,
        liveRemoteTitleDirectory: String?
    ) -> String? {
        // 0. If the focused terminal's prompt title live-changed to a new directory
        //    more recently than any trusted report (e.g. an already-running persistent
        //    SSH shell whose reverse relay rotated/dropped, or a subshell/tmux), follow it.
        if let focusedId = workspace.focusedPanelId,
           workspace.terminalPanel(for: focusedId) != nil,
           let liveTitleDir = normalizedRemoteCandidate(liveRemoteTitleDirectory) {
            return liveTitleDir
        }

        // 1. If the currently focused panel is a terminal with a live reported directory, trust it first.
        if let focusedId = workspace.focusedPanelId,
           workspace.terminalPanel(for: focusedId) != nil,
           let focusedDir = normalizedNonEmpty(workspace.reportedPanelDirectory(panelId: focusedId)) {
            return focusedDir
        }

        // 2. If the focused panel is a terminal without a live trusted report yet, check its
        //    own prompt title and persisted panel directory before falling back to other terminals.
        if let focusedId = workspace.focusedPanelId,
           let terminal = workspace.terminalPanel(for: focusedId) {
            if let titleDir = Self.extractRemoteDirectoryFromTerminalTitle(
                workspace.panelTitles[focusedId] ?? terminal.displayTitle
            ) {
                return titleDir
            }
            if let rawDir = normalizedRemoteCandidate(workspace.panelDirectories[focusedId]) {
                return rawDir
            }
        }

        // 3. When focus moved to a non-terminal tab (File Preview / Git Graph / Diff),
        //    keep the last active terminal's remote directory instead of jumping back to $HOME.
        if let focusedId = workspace.focusedPanelId,
           workspace.terminalPanel(for: focusedId) == nil,
           let remembered = normalizedNonEmpty(lastActiveTerminalDirectory) {
            return remembered
        }

        // 4. Next prefer Workspace's consensus trusted remote directory.
        if let trusted = normalizedNonEmpty(workspace.trustedRemoteCurrentDirectory) {
            return trusted
        }

        // 5. Fallback: pick a remote terminal panel in deterministic sidebar order.
        let orderedPanels = workspace.sidebarOrderedPanelIds()
        for panelId in orderedPanels where workspace.terminalPanel(for: panelId) != nil {
            if let dir = normalizedNonEmpty(workspace.reportedPanelDirectory(panelId: panelId)) {
                return dir
            }
        }
        for panelId in orderedPanels where workspace.terminalPanel(for: panelId) != nil {
            if let rawDir = normalizedRemoteCandidate(workspace.panelDirectories[panelId]) {
                return rawDir
            }
        }
        if let rawWorkspaceDir = normalizedRemoteCandidate(workspace.currentDirectory) {
            return rawWorkspaceDir
        }
        for panelId in orderedPanels {
            if let terminal = workspace.terminalPanel(for: panelId),
               let titleDir = Self.extractRemoteDirectoryFromTerminalTitle(
                   workspace.panelTitles[panelId] ?? terminal.displayTitle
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
    static func extractRemoteDirectoryFromTerminalTitle(
        _ title: String,
        strictPrompt: Bool = false
    ) -> String? {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        let candidate: String
        if let colonIndex = trimmed.firstIndex(of: ":") {
            let prefix = trimmed[..<colonIndex].trimmingCharacters(in: .whitespacesAndNewlines)
            if strictPrompt, (prefix.isEmpty || prefix.contains(where: \.isWhitespace)) {
                return nil
            }
            let afterColon = trimmed[trimmed.index(after: colonIndex)...]
                .trimmingCharacters(in: .whitespacesAndNewlines)
            candidate = afterColon
        } else {
            candidate = trimmed
        }

        guard candidate == "~" || candidate.hasPrefix("~/") || candidate.hasPrefix("/") else {
            return nil
        }
        guard !candidate.contains("…"),
              !candidate.split(separator: "/").contains("..."),
              !candidate.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7F }) else {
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
