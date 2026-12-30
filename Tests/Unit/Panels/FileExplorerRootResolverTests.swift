import XCTest

#if canImport(cmux_DEV)
@testable import cmux_DEV
#elseif canImport(cmux)
@testable import cmux
#endif

final class FileExplorerRootResolverTests: XCTestCase {

    // MARK: - Local home paths

    func testHomeDirectoryDisplaysAsTilde() {
        let result = FileExplorerRootResolver.displayPath(
            for: "/Users/alice",
            homePath: "/Users/alice"
        )
        XCTAssertEqual(result, "~")
    }

    func testSubdirectoryOfHomeDisplaysWithTilde() {
        let result = FileExplorerRootResolver.displayPath(
            for: "/Users/alice/Projects/myapp",
            homePath: "/Users/alice"
        )
        XCTAssertEqual(result, "~/Projects/myapp")
    }

    func testNonHomePathDisplaysVerbatim() {
        let result = FileExplorerRootResolver.displayPath(
            for: "/var/log",
            homePath: "/Users/alice"
        )
        XCTAssertEqual(result, "/var/log")
    }

    func testNilHomePathReturnsFullPath() {
        let result = FileExplorerRootResolver.displayPath(
            for: "/Users/alice/Documents",
            homePath: nil
        )
        XCTAssertEqual(result, "/Users/alice/Documents")
    }

    func testEmptyHomePathReturnsFullPath() {
        let result = FileExplorerRootResolver.displayPath(
            for: "/Users/alice/Documents",
            homePath: ""
        )
        XCTAssertEqual(result, "/Users/alice/Documents")
    }

    // MARK: - SSH home paths

    func testSSHHomePathDisplaysAsTilde() {
        let result = FileExplorerRootResolver.displayPath(
            for: "/home/deploy",
            homePath: "/home/deploy"
        )
        XCTAssertEqual(result, "~")
    }

    func testSSHSubdirectoryDisplaysWithTilde() {
        let result = FileExplorerRootResolver.displayPath(
            for: "/home/deploy/app/src",
            homePath: "/home/deploy"
        )
        XCTAssertEqual(result, "~/app/src")
    }

    func testSSHRootPathDisplaysVerbatim() {
        let result = FileExplorerRootResolver.displayPath(
            for: "/etc/nginx",
            homePath: "/root"
        )
        XCTAssertEqual(result, "/etc/nginx")
    }

    // MARK: - Trailing slash normalization

    func testTrailingSlashOnHomeIsNormalized() {
        let result = FileExplorerRootResolver.displayPath(
            for: "/Users/alice/",
            homePath: "/Users/alice/"
        )
        XCTAssertEqual(result, "~")
    }

    func testTrailingSlashOnPathIsNormalized() {
        let result = FileExplorerRootResolver.displayPath(
            for: "/Users/alice/Documents/",
            homePath: "/Users/alice"
        )
        XCTAssertEqual(result, "~/Documents")
    }

    // MARK: - Edge cases

    func testSimilarPrefixDoesNotMatch() {
        // "/Users/alicex" should NOT match home="/Users/alice"
        let result = FileExplorerRootResolver.displayPath(
            for: "/Users/alicex/Documents",
            homePath: "/Users/alice"
        )
        XCTAssertEqual(result, "/Users/alicex/Documents")
    }

    func testEmptyPathReturnsEmpty() {
        let result = FileExplorerRootResolver.displayPath(
            for: "",
            homePath: "/Users/alice"
        )
        XCTAssertEqual(result, "")
    }

    // MARK: - Remote terminal title parsing & SSH observation

    @MainActor
    func testExtractRemoteDirectoryFromTerminalTitleStrictPrompt() {
        XCTAssertEqual(
            FileExplorerWorkspaceRootResolver.extractRemoteDirectoryFromTerminalTitle(
                "dev@linux-box: ~/code/project",
                strictPrompt: true
            ),
            "~/code/project"
        )
        XCTAssertEqual(
            FileExplorerWorkspaceRootResolver.extractRemoteDirectoryFromTerminalTitle(
                "server01:/srv/app",
                strictPrompt: true
            ),
            "/srv/app"
        )
        XCTAssertEqual(
            FileExplorerWorkspaceRootResolver.extractRemoteDirectoryFromTerminalTitle(
                "~/code/project",
                strictPrompt: true
            ),
            "~/code/project"
        )
        XCTAssertNil(
            FileExplorerWorkspaceRootResolver.extractRemoteDirectoryFromTerminalTitle(
                "Working on: /srv/app",
                strictPrompt: true
            )
        )
        XCTAssertNil(
            FileExplorerWorkspaceRootResolver.extractRemoteDirectoryFromTerminalTitle(
                "dev@linux-box: …/code/project",
                strictPrompt: true
            )
        )
        XCTAssertNil(
            FileExplorerWorkspaceRootResolver.extractRemoteDirectoryFromTerminalTitle(
                "vim /etc/hosts",
                strictPrompt: true
            )
        )
    }

    @MainActor
    func testRemoteWorkspaceObservationFollowsLiveTitleChangeAfterStaleReport() throws {
        let workspace = Workspace()
        workspace.configureRemoteConnection(
            WorkspaceRemoteConfiguration(
                destination: "dev@example.com",
                port: nil,
                identityFile: nil,
                sshOptions: [],
                localProxyPort: nil,
                relayPort: 64021,
                relayID: String(repeating: "a", count: 16),
                relayToken: String(repeating: "b", count: 64),
                localSocketPath: "/tmp/cmux-test.sock",
                terminalStartupCommand: "ssh-pty-attach",
                preserveAfterTerminalExit: true
            ),
            autoConnect: false
        )
        let panelId = try XCTUnwrap(workspace.focusedTerminalPanel?.id)
        XCTAssertTrue(workspace.updateRemotePanelDirectory(panelId: panelId, directory: "/home/dev/projA"))
        _ = workspace.updatePanelTitle(panelId: panelId, title: "dev@example: ~/projA")

        var appliedRoots: [String?] = []
        let observation = FileExplorerWorkspaceObservation(
            workspace: workspace,
            resolver: FileExplorerWorkspaceRootResolver(),
            apply: { root in
                if case .remoteSSH(_, _, _, let path, _, _) = root {
                    appliedRoots.append(path)
                }
            }
        )
        defer { observation.stop() }

        observation.refresh()
        XCTAssertEqual(appliedRoots.last ?? nil, "/home/dev/projA")

        // Simulate cd in an already-running persistent SSH shell whose relay rotated/died:
        // title moves to ~/projB while panelDirectories stays frozen at /home/dev/projA.
        _ = workspace.updatePanelTitle(panelId: panelId, title: "dev@example: ~/projB")
        observation.refresh()
        XCTAssertEqual(appliedRoots.last ?? nil, "~/projB")

        // Running a foreground command without a directory title preserves ~/projB.
        _ = workspace.updatePanelTitle(panelId: panelId, title: "vim")
        observation.refresh()
        XCTAssertEqual(appliedRoots.last ?? nil, "~/projB")

        // A live trusted report (OSC 7 or relay RPC) supersedes the title fallback.
        XCTAssertTrue(workspace.updateRemotePanelDirectory(panelId: panelId, directory: "/home/dev/projC"))
        observation.refresh()
        XCTAssertEqual(appliedRoots.last ?? nil, "/home/dev/projC")
    }

    @MainActor
    func testRemoteWorkspaceResolverPrefersFocusedTerminalOverOtherTerminals() throws {
        let workspace = Workspace()
        workspace.configureRemoteConnection(
            WorkspaceRemoteConfiguration(
                destination: "dev@example.com",
                port: nil,
                identityFile: nil,
                sshOptions: [],
                localProxyPort: nil,
                relayPort: 64022,
                relayID: String(repeating: "c", count: 16),
                relayToken: String(repeating: "d", count: 64),
                localSocketPath: "/tmp/cmux-test.sock",
                terminalStartupCommand: "ssh-pty-attach",
                preserveAfterTerminalExit: true
            ),
            autoConnect: false
        )
        let firstPanelId = try XCTUnwrap(workspace.focusedTerminalPanel?.id)
        XCTAssertTrue(workspace.updateRemotePanelDirectory(panelId: firstPanelId, directory: "/home/dev/projA"))

        let paneId = try XCTUnwrap(workspace.bonsplitController.allPaneIds.first)
        let secondPanel = try XCTUnwrap(workspace.newTerminalSurface(
            inPane: paneId,
            focus: true,
            initialCommand: "ssh-pty-attach"
        ))
        _ = workspace.updatePanelTitle(panelId: secondPanel.id, title: "dev@example: ~/projB")

        let resolver = FileExplorerWorkspaceRootResolver()
        let resolved = resolver.resolve(workspace)
        guard case .remoteSSH(_, _, _, let path, _, _) = resolved else {
            XCTFail("Expected remoteSSH root, got \(resolved)")
            return
        }
        XCTAssertEqual(path, "~/projB")
    }
}
