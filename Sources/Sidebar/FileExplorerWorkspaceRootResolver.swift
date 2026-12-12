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
        // 1. If the currently focused panel is a terminal with a reported directory, trust it first.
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

        return normalizedNonEmpty(lastActiveTerminalDirectory)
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
