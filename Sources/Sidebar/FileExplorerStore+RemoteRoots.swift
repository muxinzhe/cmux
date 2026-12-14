import Foundation

@MainActor
extension FileExplorerStore {
    func applyRemoteSSHWorkspaceRoot(
        workspaceId: UUID,
        connection: SSHFileExplorerConnection,
        displayTarget: String,
        rootPath requestedRootPath: String?,
        isAvailable: Bool,
        unavailableDetail: String?,
        sshTransport: SSHFileExplorerTransport
    ) {
        setWorkspaceRootIdentity(workspaceId)

        let existingProvider = provider as? SSHFileExplorerProvider
        let sshProvider: SSHFileExplorerProvider
        if let existingProvider,
           existingProvider.connection == connection,
           existingProvider.displayTarget == displayTarget {
            sshProvider = existingProvider
            sshProvider.updateAvailability(isAvailable, homePath: nil)
        } else {
            cancelRemoteHomeResolution()
            setRootPath("")
            sshProvider = SSHFileExplorerProvider(
                connection: connection,
                displayTarget: displayTarget,
                homePath: "",
                isAvailable: isAvailable,
                transport: sshTransport
            )
            setProvider(sshProvider, reloadIfAvailable: false)
        }

        guard isAvailable else {
            cancelRemoteHomeResolution()
            setRootPath("")
            let detail = unavailableDetail?.trimmingCharacters(in: .whitespacesAndNewlines)
            if let detail, !detail.isEmpty {
                setRootStatusMessage(
                    String(
                        format: String(localized: "fileExplorer.status.sshUnavailableWithDetail", defaultValue: "SSH files unavailable: %@"),
                        detail
                    )
                )
            } else {
                setRootStatusMessage(
                    String(localized: "fileExplorer.status.sshUnavailable", defaultValue: "SSH files unavailable")
                )
            }
            return
        }

        let requestedRootPath = Self.normalizedRootPath(requestedRootPath)
        let currentHomePath = sshProvider.homePath.trimmingCharacters(in: .whitespacesAndNewlines)
        if let requestedRootPath {
            if requestedRootPath == "~" || requestedRootPath.hasPrefix("~/") {
                if !currentHomePath.isEmpty {
                    let expanded = Self.expandTilde(requestedRootPath, withHome: currentHomePath)
                    cancelRemoteHomeResolution()
                    setRootStatusMessage(nil)
                    setRootPath(expanded)
                    return
                }
                resolveRemoteHome(
                    workspaceId: workspaceId,
                    provider: sshProvider,
                    providerKey: [
                        connection.destination,
                        connection.port.map(String.init) ?? "",
                        connection.identityFile ?? "",
                        connection.sshOptions.joined(separator: "\u{1f}"),
                        requestedRootPath
                    ].joined(separator: "\u{1e}"),
                    tildeTargetPath: requestedRootPath
                )
                return
            }
            cancelRemoteHomeResolution()
            setRootStatusMessage(nil)
            setRootPath(requestedRootPath)
            return
        }

        if !currentHomePath.isEmpty {
            setRootStatusMessage(nil)
            setRootPath(currentHomePath)
            return
        }

        resolveRemoteHome(
            workspaceId: workspaceId,
            provider: sshProvider,
            providerKey: [
                connection.destination,
                connection.port.map(String.init) ?? "",
                connection.identityFile ?? "",
                connection.sshOptions.joined(separator: "\u{1f}")
            ].joined(separator: "\u{1e}"),
            tildeTargetPath: nil
        )
    }

    func resolveRemoteHome(
        workspaceId: UUID,
        provider: any RemoteFileExplorerProvider,
        providerKey: String,
        tildeTargetPath: String? = nil
    ) {
        let resolutionKey = [
            workspaceId.uuidString,
            providerKey,
        ].joined(separator: "\u{1e}")

        guard remoteHomeResolutionKey != resolutionKey else { return }
        remoteHomeResolutionTask?.cancel()
        remoteHomeResolutionKey = resolutionKey
        setRootPath("")
        setRootStatusMessage(String(localized: "fileExplorer.status.remoteResolvingHome", defaultValue: "Resolving remote home..."))

        remoteHomeResolutionTask = Task { [weak self, weak provider] in
            guard let provider else { return }
            do {
                let homePath = try await provider.resolveHomePath()
                await MainActor.run { [weak self, weak provider] in
                    guard let self,
                          let provider,
                          self.remoteHomeResolutionKey == resolutionKey,
                          self.provider === provider else { return }
                    self.remoteHomeResolutionKey = nil
                    self.remoteHomeResolutionTask = nil
                    if let sshProvider = provider as? SSHFileExplorerProvider {
                        sshProvider.updateAvailability(true, homePath: homePath)
                    }
                    let finalRoot = tildeTargetPath.map { Self.expandTilde($0, withHome: homePath) } ?? homePath
                    self.setRootStatusMessage(nil)
                    self.setRootPath(finalRoot)
                }
            } catch {
                guard !Task.isCancelled else { return }
                await MainActor.run { [weak self, weak provider] in
                    guard let self,
                          let provider,
                          self.remoteHomeResolutionKey == resolutionKey,
                          self.provider === provider else { return }
                    self.remoteHomeResolutionKey = nil
                    self.remoteHomeResolutionTask = nil
                    self.setRootPath("")
                    self.setRootStatusMessage(
                        String(
                            format: String(localized: "fileExplorer.status.remoteHomeFailed", defaultValue: "Unable to resolve remote home: %@"),
                            error.localizedDescription
                        )
                    )
                }
            }
        }
    }

    func cancelRemoteHomeResolution() {
        remoteHomeResolutionTask?.cancel()
        remoteHomeResolutionTask = nil
        remoteHomeResolutionKey = nil
    }

    static func path(_ candidate: String, isContainedIn root: String) -> Bool {
        guard !root.isEmpty else { return false }
        var normalizedRoot = root
        while normalizedRoot.count > 1, normalizedRoot.hasSuffix("/") {
            normalizedRoot.removeLast()
        }
        var normalizedCandidate = candidate
        while normalizedCandidate.count > 1, normalizedCandidate.hasSuffix("/") {
            normalizedCandidate.removeLast()
        }
        if normalizedRoot == "/" {
            return normalizedCandidate.hasPrefix("/")
        }
        return normalizedCandidate == normalizedRoot || normalizedCandidate.hasPrefix(normalizedRoot + "/")
    }

    private static func expandTilde(_ path: String, withHome home: String) -> String {
        let cleanHome = home.hasSuffix("/") && home.count > 1 ? String(home.dropLast()) : home
        if path == "~" { return cleanHome }
        if path.hasPrefix("~/") {
            return cleanHome + String(path.dropFirst(1))
        }
        return path
    }

    private static func normalizedRootPath(_ path: String?) -> String? {
        guard let path else { return nil }
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        return trimmed
    }

}
