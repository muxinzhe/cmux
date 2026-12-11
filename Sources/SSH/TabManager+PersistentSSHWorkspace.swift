import CmuxRemoteTuiLink
import CmuxCore
import CmuxFoundation
import Foundation
import Security

@MainActor
extension TabManager {
    /// Opens or focuses a persistent `cmuxd-remote`-backed SSH workspace for `destination`.
    ///
    /// Every terminal created inside the workspace attaches to the workspace's
    /// persistent `cmuxd-remote` daemon slot (`preserveAfterTerminalExit = true`),
    /// so tasks continue running across disconnects, sleep, and app restarts.
    ///
    /// - Parameters:
    ///   - destination: An `~/.ssh/config` host alias or `user@host` target.
    ///   - title: Optional workspace title; defaults to `destination`.
    ///   - port: Optional explicit TCP port; `nil` defers to `~/.ssh/config`.
    ///   - identityFile: Optional explicit identity file; `nil` defers to `~/.ssh/config`.
    ///   - reuseExisting: When `true`, focuses (and reconnects if disconnected) an
    ///     existing SSH workspace targeting the same destination.
    /// - Returns: The opened or reused ``Workspace``, or `nil` when remote connections
    ///   are disabled or `destination` is invalid.
    @discardableResult
    func openPersistentSSHWorkspace(
        destination: String,
        title: String? = nil,
        port: Int? = nil,
        identityFile: String? = nil,
        reuseExisting: Bool = true
    ) -> Workspace? {
        guard ManagedRemoteConnectionsPolicy.isEnabled else { return nil }
        let normalizedDestination = destination.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalizedDestination.isEmpty,
              !normalizedDestination.hasPrefix("-") else {
            return nil
        }

        if reuseExisting,
           let existing = tabs.first(where: { workspace in
               guard let remote = workspace.remoteConfiguration,
                     remote.transport == .ssh,
                     !workspace.isManagedCloudVMWorkspace else {
                   return false
               }
               return remote.destination.caseInsensitiveCompare(normalizedDestination) == .orderedSame
                   && remote.port == port
           }) {
            selectWorkspace(existing)
            if existing.remoteControllerConnectionState != .connected {
                _ = existing.reconnectRemoteConnection()
            }
            return existing
        }

        let workspaceID = UUID()
        let persistentDaemonSlot = "ssh-\(workspaceID.uuidString.lowercased())"
        let relayPort = Self.allocatePersistentSSHRelayPort(avoiding: tabs)
        let relayID = UUID().uuidString.lowercased()
        let relayToken = Self.generateHexToken(byteCount: 32)
        let localSocketPath = TerminalController.shared.currentSocketPathForRemoteRestore()
        let effectiveRelayPort = localSocketPath == nil ? nil : relayPort
        let startupCommand = Self.persistentSSHStartupCommand(relayPort: effectiveRelayPort)
        let workspaceTitle = title?.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedTitle = (workspaceTitle?.isEmpty == false) ? workspaceTitle! : normalizedDestination

        let workspace = addWorkspace(
            id: workspaceID,
            title: resolvedTitle,
            initialTerminalCommand: startupCommand,
            inheritWorkingDirectory: false,
            select: true,
            eagerLoadTerminal: true,
            autoWelcomeIfNeeded: false
        )

        let configuration = WorkspaceRemoteConfiguration(
            transport: .ssh,
            terminalTransport: .ssh,
            terminalProfile: .shell,
            destination: normalizedDestination,
            port: port,
            identityFile: identityFile?.isEmpty == true ? nil : identityFile,
            sshOptions: [],
            localProxyPort: nil,
            relayPort: effectiveRelayPort,
            relayID: localSocketPath == nil ? nil : relayID,
            relayToken: localSocketPath == nil ? nil : relayToken,
            localSocketPath: localSocketPath,
            managedCloudVMID: nil,
            terminalStartupCommand: startupCommand,
            configuredRemoteCommand: nil,
            foregroundAuthToken: nil,
            agentSocketPath: nil,
            agentSocketPathOverrideIsSet: false,
            daemonWebSocketEndpoint: nil,
            preserveAfterTerminalExit: true,
            persistentDaemonSlot: persistentDaemonSlot,
            skipDaemonBootstrap: false
        )

        guard workspace.configureRemoteConnection(configuration, autoConnect: true) else {
            return workspace
        }
        TerminalController.shared.notifyRemotePTYControllerAvailabilityChanged()
        return workspace
    }

    static func persistentSSHStartupCommand(relayPort: Int?) -> String {
        let remoteShellCommand = relayPort.map {
            SSHPTYAttachStartupCommandBuilder.restoredRemoteShellCommand(
                relayPort: $0,
                configuredRemoteCommand: nil
            )
        }
        return SSHPTYAttachStartupCommandBuilder.command(
            sessionID: nil,
            foregroundAuth: nil,
            remoteCommand: remoteShellCommand,
            requireExisting: false
        )
    }

    private static func allocatePersistentSSHRelayPort(avoiding workspaces: [Workspace]) -> Int {
        let usedPorts = Set(workspaces.compactMap { $0.remoteConfiguration?.relayPort })
        for _ in 0..<64 {
            let candidate = Int.random(in: 49152...64999)
            if !usedPorts.contains(candidate) {
                return candidate
            }
        }
        return Int.random(in: 49152...64999)
    }

    private static func generateHexToken(byteCount: Int) -> String {
        var bytes = [UInt8](repeating: 0, count: byteCount)
        let status = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        if status != errSecSuccess {
            for index in bytes.indices {
                bytes[index] = UInt8.random(in: 0...255)
            }
        }
        return bytes.map { String(format: "%02x", $0) }.joined()
    }
}
