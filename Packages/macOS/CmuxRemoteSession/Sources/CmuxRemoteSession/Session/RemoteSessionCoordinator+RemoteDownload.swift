internal import CmuxCore
internal import CmuxFoundation
internal import Foundation

// Direct remote download of `cmuxd-remote` from GitHub Releases on the target
// SSH host, with strict SHA-256 verification and automatic fallback to the
// existing local download/build + SSH stdin upload path when the remote host
// cannot reach GitHub or lacks curl/wget.
extension RemoteSessionCoordinator {
    static let remoteDirectDownloadTimeout: TimeInterval = 90
    private static let remoteDirectDownloadExitStatusKey = "cmuxRemoteDirectDownloadExitStatus"

    /// Installs `cmuxd-remote` on the remote host.
    ///
    /// When no explicit local binary override is forced, attempts a direct
    /// HTTPS download from GitHub Releases on the remote host first (verified by
    /// SHA-256 before atomic promotion), trying primary and upstream fallback
    /// candidates when a release lacks assets. If the remote host cannot reach
    /// GitHub or lacks download/hash tooling, transparently falls back to
    /// downloading the SHA-256-verified release binary on the local Mac (using
    /// the shared cache) and uploading it over SSH stdin, and finally to the
    /// manifest/dev-override `buildLocalDaemonBinary` path.
    func installRemoteDaemonLocked(
        platform: RemotePlatform,
        version: String,
        location: RemoteDaemonInstallLocation,
        forceExplicitOverrideInstall: Bool
    ) throws {
        let candidates: [RemoteDaemonGitHubReleaseTarget] = forceExplicitOverrideInstall
            ? []
            : RemoteDaemonGitHubReleaseTarget.resolveCandidates(
                manifest: buildInfo.embeddedDaemonManifest(),
                version: version,
                goOS: platform.goOS,
                goArch: platform.goArch
            )

        if !candidates.isEmpty {
            for target in candidates {
                do {
                    try downloadRemoteDaemonDirectlyLocked(target: target, location: location)
                    return
                } catch {
                    debugLog(
                        "remote.bootstrap.directDownload.fallback url=\(target.downloadURL.absoluteString) " +
                        "error=\(error.localizedDescription)"
                    )
                    if !Self.shouldTryNextRemoteDownloadCandidate(after: error) {
                        break
                    }
                }
            }

            if let localBinary = downloadVerifiedLocalDaemonFromGitHubReleaseLocked(
                candidates: candidates,
                platform: platform,
                version: version
            ) {
                try uploadRemoteDaemonBinaryLocked(localBinary: localBinary, location: location)
                return
            }
        }

        let localBinary = try buildLocalDaemonBinary(
            goOS: platform.goOS,
            goArch: platform.goArch,
            version: version
        )
        try uploadRemoteDaemonBinaryLocked(localBinary: localBinary, location: location)
    }

    static func shouldTryNextRemoteDownloadCandidate(after error: any Error) -> Bool {
        let nsError = error as NSError
        guard let exitStatus = nsError.userInfo[remoteDirectDownloadExitStatusKey] as? Int32 else {
            return true
        }
        // curl 22 = HTTP 4xx/5xx (e.g. 404 Not Found), wget 8 = server error response,
        // script 74 = empty download / missing asset in checksums / checksum mismatch.
        // Any other status (DNS/connect/timeout/TLS/missing curl+wget/missing sha256)
        // means the remote host itself cannot complete direct GitHub downloads, so
        // stop trying remote candidates and fall back to Mac-side download + upload.
        return exitStatus == 22 || exitStatus == 8 || exitStatus == 74
    }

    private func downloadVerifiedLocalDaemonFromGitHubReleaseLocked(
        candidates: [RemoteDaemonGitHubReleaseTarget],
        platform: RemotePlatform,
        version: String
    ) -> URL? {
        for target in candidates {
            guard RemoteDaemonGitHubReleaseTarget.isAllowedDownloadURL(target.downloadURL) else {
                continue
            }
            let expectedSHA: String
            if let pinned = target.expectedSHA256?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
               pinned.count == 64, pinned.allSatisfy(\.isHexDigit) {
                expectedSHA = pinned
            } else if let checksumsURL = target.checksumsURL,
                      RemoteDaemonGitHubReleaseTarget.isAllowedDownloadURL(checksumsURL),
                      let checksumsText = Self.fetchChecksumsText(from: checksumsURL, version: version),
                      let parsed = RemoteDaemonGitHubReleaseTarget.parseSHA256FromChecksums(
                          checksumsText,
                          assetName: target.assetName
                      ) {
                expectedSHA = parsed
            } else {
                debugLog("remote.localGitHubDownload.checksumsUnavailable url=\(target.checksumsURL?.absoluteString ?? "nil")")
                continue
            }

            let entry = WorkspaceRemoteDaemonManifest.Entry(
                goOS: platform.goOS,
                goArch: platform.goArch,
                assetName: target.assetName,
                downloadURL: target.downloadURL.absoluteString,
                sha256: expectedSHA
            )
            do {
                if let cached = try manifestRepository.validatedCachedBinary(entry: entry, version: version) {
                    debugLog("remote.localGitHubDownload.cached path=\(cached.path)")
                    return cached
                }
                let download = try manifestRepository.downloadBinary(entry: entry, version: version)
                debugLog("remote.localGitHubDownload.downloaded url=\(target.downloadURL.absoluteString) path=\(download.binaryURL.path)")
                return download.binaryURL
            } catch {
                debugLog(
                    "remote.localGitHubDownload.failed url=\(target.downloadURL.absoluteString) " +
                    "error=\(error.localizedDescription)"
                )
            }
        }
        return nil
    }

    private static func fetchChecksumsText(from url: URL, version: String) -> String? {
        var request = URLRequest(url: url)
        request.timeoutInterval = 20
        request.setValue("cmux/\(version)", forHTTPHeaderField: "User-Agent")

        let session = URLSession(configuration: .ephemeral)
        let semaphore = DispatchSemaphore(value: 0)
        nonisolated(unsafe) var resultText: String?
        session.dataTask(with: request) { data, response, error in
            defer { semaphore.signal() }
            guard error == nil,
                  let http = response as? HTTPURLResponse,
                  (200..<300).contains(http.statusCode),
                  let data,
                  !data.isEmpty,
                  let text = String(data: data, encoding: .utf8) else {
                return
            }
            resultText = text
        }.resume()

        let waited = semaphore.wait(timeout: .now() + 25)
        session.finishTasksAndInvalidate()
        guard waited == .success else { return nil }
        return resultText
    }

    func downloadRemoteDaemonDirectlyLocked(
        target: RemoteDaemonGitHubReleaseTarget,
        location: RemoteDaemonInstallLocation
    ) throws {
        guard RemoteDaemonGitHubReleaseTarget.isAllowedDownloadURL(target.downloadURL) else {
            throw NSError(domain: "cmux.remote.daemon", code: 34, userInfo: [
                NSLocalizedDescriptionKey: "remote daemon download URL host is not allowlisted",
            ])
        }
        debugLog(
            "remote.directDownload.begin url=\(target.downloadURL.absoluteString) " +
            "remote=\(location.absolutePath) pinnedSHA=\(target.expectedSHA256 != nil ? 1 : 0)"
        )

        let script = Self.remoteDaemonDirectDownloadScript(target: target, location: location)
        let command = RemotePOSIXShellCommand(script: script).commandLine
        let result = try sshExec(
            arguments: daemonBootstrapSSHArguments() + ["--", configuration.destination, command],
            timeout: Self.remoteDirectDownloadTimeout
        )
        guard result.status == 0 else {
            let detail = Self.bestErrorLine(stderr: result.stderr, stdout: result.stdout)
                ?? "ssh exited \(result.status)"
            throw NSError(domain: "cmux.remote.daemon", code: 35, userInfo: [
                NSLocalizedDescriptionKey: "direct remote daemon download failed: \(detail)",
                Self.remoteDirectDownloadExitStatusKey: result.status,
            ])
        }
        debugLog("remote.directDownload.ready remote=\(location.absolutePath)")
    }

    /// Builds a POSIX `/bin/sh` script that downloads `cmuxd-remote` directly
    /// from GitHub Releases on the remote host, verifies its SHA-256 digest
    /// (fail-closed), and atomically promotes it into `location.absolutePath`.
    static func remoteDaemonDirectDownloadScript(
        target: RemoteDaemonGitHubReleaseTarget,
        location: RemoteDaemonInstallLocation
    ) -> String {
        let remoteDir = location.directory.shellSingleQuoted
        let finalPath = location.absolutePath.shellSingleQuoted
        let downloadURL = target.downloadURL.absoluteString.shellSingleQuoted
        let checksumsURL = (target.checksumsURL?.absoluteString ?? "").shellSingleQuoted
        let assetName = target.assetName.shellSingleQuoted
        let expectedSHA = (target.expectedSHA256 ?? "").shellSingleQuoted

        return """
        remote_dir=\(remoteDir)
        final_path=\(finalPath)
        download_url=\(downloadURL)
        checksums_url=\(checksumsURL)
        asset_name=\(assetName)
        expected_sha=\(expectedSHA)

        fetch_file() {
          _url="$1"
          _dest="$2"
          if command -v curl >/dev/null 2>&1; then
            curl -fsSL --proto '=https' --connect-timeout 15 --max-time 60 -o "$_dest" "$_url"
            return $?
          elif command -v wget >/dev/null 2>&1; then
            wget -q --https-only --timeout=60 -O "$_dest" "$_url"
            return $?
          else
            return 77
          fi
        }

        compute_sha256() {
          _file="$1"
          if command -v sha256sum >/dev/null 2>&1; then
            set -- $(sha256sum "$_file" 2>/dev/null)
            printf '%s' "${1:-}"
            return 0
          elif command -v shasum >/dev/null 2>&1; then
            set -- $(shasum -a 256 "$_file" 2>/dev/null)
            printf '%s' "${1:-}"
            return 0
          elif command -v openssl >/dev/null 2>&1; then
            openssl dgst -sha256 "$_file" 2>/dev/null | awk '{print $NF}'
            return 0
          else
            return 75
          fi
        }

        mkdir -p "$remote_dir" || exit 30
        temp_path="${final_path}.dl-$$"
        checksums_path="${final_path}.sha-$$"
        trap 'rm -f -- "$temp_path" "$checksums_path"' EXIT HUP INT TERM

        fetch_file "$download_url" "$temp_path" || exit $?
        if [ ! -s "$temp_path" ]; then
          exit 74
        fi

        if [ -z "$expected_sha" ]; then
          if [ -z "$checksums_url" ]; then
            exit 74
          fi
          fetch_file "$checksums_url" "$checksums_path" || exit $?
          expected_sha="$(awk -v name="$asset_name" '{
            f=$2
            sub(/^\\*/, "", f)
            sub(/^.*\\//, "", f)
            if (f == name) { print tolower($1); exit }
          }' "$checksums_path" 2>/dev/null)"
          if [ -z "$expected_sha" ]; then
            exit 74
          fi
        fi

        actual_sha="$(compute_sha256 "$temp_path" | awk '{print tolower($1)}')" || exit 75
        if [ -z "$actual_sha" ] || [ "$actual_sha" != "$expected_sha" ]; then
          exit 74
        fi

        chmod 755 "$temp_path" && mv -f "$temp_path" "$final_path" || exit 32
        rm -f -- "$checksums_path"
        trap - EXIT HUP INT TERM
        """
    }
}
