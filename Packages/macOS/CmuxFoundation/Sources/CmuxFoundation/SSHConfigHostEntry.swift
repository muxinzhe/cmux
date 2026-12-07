public import Foundation

/// A concrete SSH host alias discovered from an OpenSSH client configuration file.
///
/// Wildcard patterns (`*`, `?`), negated patterns (`!host`), and `Match` blocks are
/// excluded from discovery, while options inherited from matching wildcard blocks are
/// merged using OpenSSH first-value-wins precedence.
public struct SSHConfigHostEntry: Identifiable, Hashable, Sendable {
    /// Stable case-folded identifier for SwiftUI lists and deduplication.
    public var id: String { alias.lowercased() }

    /// The `Host` alias as written in `~/.ssh/config` (for example `prod-web`).
    public let alias: String

    /// Resolved `HostName` from the config, with `%h` and `%%` expanded, if present.
    public let hostName: String?

    /// Configured `User`, if present.
    public let user: String?

    /// Configured TCP `Port` in `1...65535`, if present.
    public let port: Int?

    /// First configured `IdentityFile` path (excluding `none`), if present.
    public let identityFile: String?

    /// Configured `ProxyJump` target (excluding `none`), if present.
    public let proxyJump: String?

    /// Configured `ProxyCommand` (excluding `none`), if present.
    public let proxyCommand: String?

    /// Creates a discovered SSH config host entry.
    ///
    /// - Parameters:
    ///   - alias: Concrete `Host` alias from the SSH config.
    ///   - hostName: Resolved `HostName`, or `nil` when omitted.
    ///   - user: Configured `User`, or `nil` when omitted.
    ///   - port: Configured `Port`, or `nil` when omitted.
    ///   - identityFile: Configured `IdentityFile`, or `nil` when omitted or `none`.
    ///   - proxyJump: Configured `ProxyJump`, or `nil` when omitted or `none`.
    ///   - proxyCommand: Configured `ProxyCommand`, or `nil` when omitted or `none`.
    public init(
        alias: String,
        hostName: String? = nil,
        user: String? = nil,
        port: Int? = nil,
        identityFile: String? = nil,
        proxyJump: String? = nil,
        proxyCommand: String? = nil
    ) {
        self.alias = alias
        self.hostName = hostName
        self.user = user
        self.port = port
        self.identityFile = identityFile
        self.proxyJump = proxyJump
        self.proxyCommand = proxyCommand
    }

    /// A concise connection summary such as `alice@10.0.0.5:2222` or `10.0.0.5`.
    public var displaySummary: String {
        let targetHost = hostName?.isEmpty == false ? hostName! : alias
        var result = ""
        if let user, !user.isEmpty {
            result += "\(user)@"
        }
        result += targetHost
        if let port, port != 22 {
            result += ":\(port)"
        }
        return result
    }

    /// Returns whether the entry matches a case-insensitive search query across
    /// alias, hostname, user, and proxy jump.
    ///
    /// - Parameter query: Raw user search text.
    /// - Returns: `true` when `query` is empty or matches any searchable field.
    public func matches(query: String) -> Bool {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return true }
        let terms = trimmed.lowercased().split(whereSeparator: \.isWhitespace)
        let haystack = [
            alias,
            hostName ?? "",
            user ?? "",
            port.map(String.init) ?? "",
            proxyJump ?? "",
        ]
        .joined(separator: " ")
        .lowercased()
        return terms.allSatisfy { haystack.contains($0) }
    }
}
