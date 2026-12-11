import CmuxRemoteTuiLink
import CmuxCore
import CmuxFoundation
import Foundation
import Observation

@MainActor
@Observable
final class SSHHostPickerViewModel {
    enum ExistingWorkspaceStatus: Equatable {
        case connected
        case connecting
        case disconnected
    }

    var searchQuery: String = ""
    var hosts: [SSHConfigHostEntry] = []
    var isLoading: Bool = false
    var errorMessage: String?

    private let discovery: SSHConfigHostDiscovery
    private weak var tabManager: TabManager?
    private var loadTask: Task<Void, Never>?

    init(
        tabManager: TabManager,
        discovery: SSHConfigHostDiscovery = SSHConfigHostDiscovery()
    ) {
        self.tabManager = tabManager
        self.discovery = discovery
    }

    var filteredHosts: [SSHConfigHostEntry] {
        hosts.filter { $0.matches(query: searchQuery) }
    }

    var customDestinationCandidate: String? {
        let trimmed = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              !trimmed.hasPrefix("-"),
              !trimmed.contains(where: \.isWhitespace) else {
            return nil
        }
        if hosts.contains(where: { $0.alias.caseInsensitiveCompare(trimmed) == .orderedSame }) {
            return nil
        }
        return trimmed
    }

    func reloadHosts() {
        loadTask?.cancel()
        isLoading = true
        errorMessage = nil
        let discovery = self.discovery
        loadTask = Task { [weak self] in
            let discovered = await Task.detached(priority: .userInitiated) {
                discovery.discoverHosts()
            }.value
            guard !Task.isCancelled, let self else { return }
            self.hosts = discovered
            self.isLoading = false
        }
    }

    func existingWorkspaceStatus(for destination: String) -> ExistingWorkspaceStatus? {
        guard let tabManager else { return nil }
        guard let workspace = tabManager.tabs.first(where: { workspace in
            guard let remote = workspace.remoteConfiguration,
                  remote.transport == .ssh,
                  !workspace.isManagedCloudVMWorkspace else {
                return false
            }
            return remote.destination.caseInsensitiveCompare(destination) == .orderedSame
        }) else {
            return nil
        }
        switch workspace.remoteControllerConnectionState {
        case .connected:
            return .connected
        case .connecting, .reconnecting:
            return .connecting
        case .disconnected, .error, .suspended:
            return .disconnected
        }
    }

    @discardableResult
    func connect(entry: SSHConfigHostEntry) -> Bool {
        connect(destination: entry.alias)
    }

    @discardableResult
    func connect(destination: String) -> Bool {
        guard ManagedRemoteConnectionsPolicy.isEnabled else {
            errorMessage = ManagedRemoteConnectionsPolicy.disabledMessage
            return false
        }
        guard let tabManager else { return false }
        let trimmed = destination.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.hasPrefix("-") else {
            errorMessage = String(
                localized: "sshHostPicker.error.invalidDestination",
                defaultValue: "Enter a valid SSH host alias or user@host destination."
            )
            return false
        }
        guard tabManager.openPersistentSSHWorkspace(destination: trimmed, reuseExisting: false) != nil else {
            errorMessage = String(
                localized: "sshHostPicker.error.launchFailed",
                defaultValue: "Could not start the SSH workspace for this host."
            )
            return false
        }
        errorMessage = nil
        return true
    }
}
