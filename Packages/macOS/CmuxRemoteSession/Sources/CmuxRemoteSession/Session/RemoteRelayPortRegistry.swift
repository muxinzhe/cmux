import Foundation

/// Tracks active reverse-relay listening ports per remote SSH target across all
/// live ``RemoteSessionCoordinator`` instances so host-wide port scans in one
/// workspace do not surface sibling workspaces' internal relay tunnels.
final class RemoteRelayPortRegistry: @unchecked Sendable {
    static let shared = RemoteRelayPortRegistry()

    private struct HostKey: Hashable {
        let destination: String
        let sshPort: Int?

        init(destination: String, sshPort: Int?) {
            self.destination = destination
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased()
            self.sshPort = sshPort
        }
    }

    private struct Entry {
        let hostKey: HostKey
        let relayPorts: Set<Int>
    }

    private let lock = NSLock()
    private var entries: [UUID: Entry] = [:]

    func register(id: UUID, destination: String, sshPort: Int?, relayPorts: Set<Int>) {
        let validPorts = Set(relayPorts.filter { $0 > 0 })
        lock.lock()
        defer { lock.unlock() }
        if validPorts.isEmpty {
            entries.removeValue(forKey: id)
        } else {
            entries[id] = Entry(
                hostKey: HostKey(destination: destination, sshPort: sshPort),
                relayPorts: validPorts
            )
        }
    }

    func unregister(id: UUID) {
        lock.lock()
        defer { lock.unlock() }
        entries.removeValue(forKey: id)
    }

    func relayPorts(forDestination destination: String, sshPort: Int?) -> Set<Int> {
        let targetKey = HostKey(destination: destination, sshPort: sshPort)
        guard !targetKey.destination.isEmpty else { return [] }
        lock.lock()
        defer { lock.unlock() }
        var result: Set<Int> = []
        for entry in entries.values where entry.hostKey == targetKey {
            result.formUnion(entry.relayPorts)
        }
        return result
    }
}
