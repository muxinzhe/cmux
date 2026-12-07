import CmuxCore
import Foundation
import Testing
@testable import CmuxRemoteSession

@Suite("Remote daemon GitHub Release download target")
struct RemoteDaemonGitHubReleaseTargetTests {
    @Test("uses pinned manifest URL and digest when embedded manifest matches version")
    func resolvesPinnedManifestEntry() throws {
        let sha = String(repeating: "a", count: 64)
        let manifestJSON = """
        {
          "schemaVersion": 1,
          "appVersion": "1.2.3",
          "releaseTag": "v1.2.3",
          "releaseURL": "https://github.com/muxinzhe/cmux/releases/tag/v1.2.3",
          "checksumsAssetName": "cmuxd-remote-checksums.txt",
          "checksumsURL": "https://github.com/muxinzhe/cmux/releases/download/v1.2.3/cmuxd-remote-checksums.txt",
          "entries": [
            {
              "goOS": "linux",
              "goArch": "amd64",
              "assetName": "cmuxd-remote-linux-amd64",
              "downloadURL": "https://github.com/muxinzhe/cmux/releases/download/v1.2.3/cmuxd-remote-linux-amd64",
              "sha256": "\(sha)"
            }
          ]
        }
        """
        let manifest = try JSONDecoder().decode(
            WorkspaceRemoteDaemonManifest.self,
            from: Data(manifestJSON.utf8)
        )

        let target = try #require(
            RemoteDaemonGitHubReleaseTarget.resolve(
                manifest: manifest,
                version: "1.2.3",
                goOS: "linux",
                goArch: "amd64",
                environment: [:]
            )
        )
        #expect(target.assetName == "cmuxd-remote-linux-amd64")
        #expect(target.downloadURL.absoluteString == "https://github.com/muxinzhe/cmux/releases/download/v1.2.3/cmuxd-remote-linux-amd64")
        #expect(target.expectedSHA256 == sha)
    }

    @Test("falls back to muxinzhe/cmux GitHub Releases when no manifest is embedded")
    func resolvesDefaultForkReleaseURL() throws {
        let releaseTarget = try #require(
            RemoteDaemonGitHubReleaseTarget.resolve(
                manifest: nil,
                version: "0.9.1",
                goOS: "linux",
                goArch: "arm64",
                environment: [:]
            )
        )
        #expect(releaseTarget.downloadURL.absoluteString == "https://github.com/muxinzhe/cmux/releases/download/v0.9.1/cmuxd-remote-linux-arm64")
        #expect(releaseTarget.checksumsURL?.absoluteString == "https://github.com/muxinzhe/cmux/releases/download/v0.9.1/cmuxd-remote-checksums.txt")
        #expect(releaseTarget.expectedSHA256 == nil)

        let devTarget = try #require(
            RemoteDaemonGitHubReleaseTarget.resolve(
                manifest: nil,
                version: "dev",
                goOS: "linux",
                goArch: "amd64",
                environment: [:]
            )
        )
        #expect(devTarget.downloadURL.absoluteString == "https://github.com/muxinzhe/cmux/releases/latest/download/cmuxd-remote-linux-amd64")
    }

    @Test("rejects non-HTTPS or non-GitHub hosts and respects disable toggle")
    func enforcesAllowlistAndDisableFlag() {
        #expect(!RemoteDaemonGitHubReleaseTarget.isAllowedDownloadURL(URL(string: "http://github.com/muxinzhe/cmux")!))
        #expect(!RemoteDaemonGitHubReleaseTarget.isAllowedDownloadURL(URL(string: "https://evil.example.com/cmuxd-remote")!))
        #expect(RemoteDaemonGitHubReleaseTarget.isAllowedDownloadURL(URL(string: "https://github.com/muxinzhe/cmux/releases/latest/download/cmuxd-remote-linux-amd64")!))

        let disabled = RemoteDaemonGitHubReleaseTarget.resolve(
            manifest: nil,
            version: "1.0.0",
            goOS: "linux",
            goArch: "amd64",
            environment: ["CMUX_REMOTE_DAEMON_DISABLE_REMOTE_GITHUB_DOWNLOAD": "1"]
        )
        #expect(disabled == nil)
    }
}
