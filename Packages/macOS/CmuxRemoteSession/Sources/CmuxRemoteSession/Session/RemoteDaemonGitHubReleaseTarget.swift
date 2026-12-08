public import CmuxCore
public import Foundation

/// Resolved GitHub Release download target for installing `cmuxd-remote`
/// directly on a remote SSH host.
public struct RemoteDaemonGitHubReleaseTarget: Equatable, Sendable {
    /// Default GitHub repository hosting `cmuxd-remote` release assets.
    public static let defaultGitHubRepository = "muxinzhe/cmux"

    /// Allowed HTTPS hosts for direct remote downloads.
    public static let allowedDownloadHosts: Set<String> = [
        "github.com",
        "objects.githubusercontent.com",
        "release-assets.githubusercontent.com",
    ]

    /// Release asset filename (for example `cmuxd-remote-linux-amd64`).
    public let assetName: String

    /// Direct HTTPS URL for the `cmuxd-remote` binary.
    public let downloadURL: URL

    /// Optional HTTPS URL for the release SHA-256 checksums file when no pinned
    /// digest was embedded in the app manifest.
    public let checksumsURL: URL?

    /// Pinned lowercase 64-character SHA-256 digest from an embedded manifest,
    /// or `nil` when verification must consult `checksumsURL`.
    public let expectedSHA256: String?

    /// Creates a remote GitHub Release download target.
    ///
    /// - Parameters:
    ///   - assetName: Release asset filename.
    ///   - downloadURL: HTTPS download URL for the binary.
    ///   - checksumsURL: Optional HTTPS checksums file URL.
    ///   - expectedSHA256: Optional pinned SHA-256 hex digest.
    public init(
        assetName: String,
        downloadURL: URL,
        checksumsURL: URL? = nil,
        expectedSHA256: String? = nil
    ) {
        self.assetName = assetName
        self.downloadURL = downloadURL
        self.checksumsURL = checksumsURL
        self.expectedSHA256 = expectedSHA256
    }

    /// Returns whether `url` uses HTTPS and points to an allowlisted GitHub
    /// release host.
    ///
    /// - Parameter url: Candidate download URL.
    /// - Returns: `true` when the scheme is `https` and the host is allowlisted.
    public static func isAllowedDownloadURL(_ url: URL) -> Bool {
        guard url.scheme?.lowercased() == "https",
              let host = url.host?.lowercased(),
              allowedDownloadHosts.contains(host) else {
            return false
        }
        return true
    }

    /// Validates a `owner/repo` slug before interpolating it into a release URL.
    ///
    /// - Parameter repository: Candidate repository slug.
    /// - Returns: Normalized `owner/repo`, or `nil` if malformed.
    public static func normalizedRepositorySlug(_ repository: String?) -> String? {
        guard let raw = repository?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty else {
            return nil
        }
        let parts = raw.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 2 else { return nil }
        for part in parts {
            guard !part.isEmpty, part != ".", part != "..",
                  part.utf8.allSatisfy({ byte in
                      (byte >= 65 && byte <= 90) ||
                          (byte >= 97 && byte <= 122) ||
                          (byte >= 48 && byte <= 57) ||
                          byte == 45 || byte == 46 || byte == 95
                  }) else {
                return nil
            }
        }
        return raw
    }

    /// Resolves the primary remote GitHub Release download target for a platform
    /// and daemon version.
    ///
    /// - Parameters:
    ///   - manifest: Optional embedded app manifest.
    ///   - version: Desired `cmuxd-remote` version string.
    ///   - goOS: Normalized target `GOOS` (e.g. `linux`, `darwin`).
    ///   - goArch: Normalized target `GOARCH` (e.g. `amd64`, `arm64`).
    ///   - environment: Environment dictionary for overrides.
    /// - Returns: The highest-priority validated download target, or `nil` when
    ///   remote download is disabled or cannot form a valid allowlisted URL.
    public static func resolve(
        manifest: WorkspaceRemoteDaemonManifest?,
        version: String,
        goOS: String,
        goArch: String,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> RemoteDaemonGitHubReleaseTarget? {
        resolveCandidates(
            manifest: manifest,
            version: version,
            goOS: goOS,
            goArch: goArch,
            environment: environment
        ).first
    }

    /// Resolves ordered GitHub Release download candidates for a platform and
    /// daemon version.
    ///
    /// Prefers a pinned entry from the app's embedded manifest when available.
    /// Otherwise resolves against the configured GitHub repository
    /// (`CMUX_REMOTE_DAEMON_GITHUB_REPO`, defaulting to `muxinzhe/cmux`),
    /// trying the versioned release tag first and then `releases/latest`.
    ///
    /// - Parameters:
    ///   - manifest: Optional embedded app manifest.
    ///   - version: Desired `cmuxd-remote` version string.
    ///   - goOS: Normalized target `GOOS` (e.g. `linux`, `darwin`).
    ///   - goArch: Normalized target `GOARCH` (e.g. `amd64`, `arm64`).
    ///   - environment: Environment dictionary for overrides.
    /// - Returns: Ordered, deduplicated allowlisted download targets.
    public static func resolveCandidates(
        manifest: WorkspaceRemoteDaemonManifest?,
        version: String,
        goOS: String,
        goArch: String,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> [RemoteDaemonGitHubReleaseTarget] {
        guard environment["CMUX_REMOTE_DAEMON_DISABLE_REMOTE_GITHUB_DOWNLOAD"] != "1" else {
            return []
        }

        if let manifest,
           manifest.appVersion == version,
           let entry = manifest.entry(goOS: goOS, goArch: goArch),
           let downloadURL = URL(string: entry.downloadURL),
           isAllowedDownloadURL(downloadURL) {
            let sha = entry.sha256.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard sha.count == 64, sha.allSatisfy(\.isHexDigit) else { return [] }
            let checksumsURL = URL(string: manifest.checksumsURL).flatMap {
                isAllowedDownloadURL($0) ? $0 : nil
            }
            return [
                RemoteDaemonGitHubReleaseTarget(
                    assetName: entry.assetName,
                    downloadURL: downloadURL,
                    checksumsURL: checksumsURL,
                    expectedSHA256: sha
                ),
            ]
        }

        let repo = normalizedRepositorySlug(environment["CMUX_REMOTE_DAEMON_GITHUB_REPO"])
            ?? defaultGitHubRepository
        let assetName = "cmuxd-remote-\(goOS)-\(goArch)"
        let trimmedVersion = version.trimmingCharacters(in: .whitespacesAndNewlines)
        let releaseVersion: String = {
            if let range = trimmedVersion.range(of: "-dev-") {
                return String(trimmedVersion[..<range.lowerBound])
            }
            return trimmedVersion
        }()
        let isUnversionedDev = releaseVersion.isEmpty || releaseVersion == "dev"

        var candidates: [RemoteDaemonGitHubReleaseTarget] = []
        func appendCandidate(basePath: String) {
            guard let downloadURL = URL(string: "\(basePath)/\(assetName)"),
                  let checksumsURL = URL(string: "\(basePath)/cmuxd-remote-checksums.txt"),
                  isAllowedDownloadURL(downloadURL),
                  isAllowedDownloadURL(checksumsURL) else {
                return
            }
            let target = RemoteDaemonGitHubReleaseTarget(
                assetName: assetName,
                downloadURL: downloadURL,
                checksumsURL: checksumsURL,
                expectedSHA256: nil
            )
            if !candidates.contains(target) {
                candidates.append(target)
            }
        }

        if !isUnversionedDev {
            let tag = releaseVersion.hasPrefix("v") ? releaseVersion : "v\(releaseVersion)"
            appendCandidate(basePath: "https://github.com/\(repo)/releases/download/\(tag)")
        } else {
            appendCandidate(basePath: "https://github.com/\(repo)/releases/latest/download")
        }

        return candidates
    }

    /// Parses a `sha256sum`-style checksums file and returns the lowercase
    /// 64-character SHA-256 hex digest for `assetName`, if present and valid.
    ///
    /// - Parameters:
    ///   - checksumsText: Contents of `cmuxd-remote-checksums.txt`.
    ///   - assetName: Expected release asset filename.
    /// - Returns: Validated lowercase 64-char hex digest, or `nil`.
    public static func parseSHA256FromChecksums(
        _ checksumsText: String,
        assetName: String
    ) -> String? {
        for rawLine in checksumsText.split(whereSeparator: \.isNewline) {
            let parts = rawLine.split(whereSeparator: \.isWhitespace)
            guard parts.count >= 2 else { continue }
            let digest = String(parts[0]).lowercased()
            guard digest.count == 64, digest.allSatisfy(\.isHexDigit) else { continue }
            var name = String(parts[1])
            if name.hasPrefix("*") {
                name.removeFirst()
            }
            if let slash = name.lastIndex(of: "/") {
                name = String(name[name.index(after: slash)...])
            }
            if name == assetName {
                return digest
            }
        }
        return nil
    }
}
