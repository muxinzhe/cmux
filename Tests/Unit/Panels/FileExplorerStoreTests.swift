import AppKit
import CmuxFoundation
import Testing

#if canImport(cmux_DEV)
@testable import cmux_DEV
#elseif canImport(cmux)
@testable import cmux
#endif

// MARK: - Mock Provider

private final class MockFileExplorerProvider: FileExplorerProvider {
    var homePath: String
    var isAvailable: Bool
    var listings: [String: Result<[FileExplorerEntry], Error>] = [:]
    var listCallCount = 0
    var listCallPaths: [String] = []
    /// Optional delay (seconds) before returning results
    var delay: TimeInterval = 0

    init(homePath: String = "/home/user", isAvailable: Bool = true) {
        self.homePath = homePath
        self.isAvailable = isAvailable
    }

    func listDirectory(path: String, showHidden: Bool) async throws -> [FileExplorerEntry] {
        listCallCount += 1
        listCallPaths.append(path)

        if delay > 0 {
            try await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
        }

        guard isAvailable else {
            throw FileExplorerError.providerUnavailable
        }

        if let result = listings[path] {
            return try result.get()
        }
        return []
    }

    func createFile(path: String) async throws { throw FileExplorerError.mutationFailed }
    func createDirectory(path: String) async throws { throw FileExplorerError.mutationFailed }
    func rename(path: String, to destinationPath: String) async throws { throw FileExplorerError.mutationFailed }
    func delete(path: String) async throws { throw FileExplorerError.mutationFailed }
}

private final class MockSSHFileExplorerTransport: SSHFileExplorerTransport {
    var homePath: Result<String, Error>
    var listings: [String: Result<[FileExplorerEntry], Error>] = [:]
    var downloads: [String: Result<Data, Error>] = [:]
    private(set) var resolvedHomeConnections: [SSHFileExplorerConnection] = []
    private(set) var listedPaths: [String] = []
    private(set) var downloadedPaths: [String] = []
    private(set) var mutationOperations: [String] = []

    init(homePath: Result<String, Error> = .success("/home/dev")) {
        self.homePath = homePath
    }

    func resolveHomePath(connection: SSHFileExplorerConnection) async throws -> String {
        resolvedHomeConnections.append(connection)
        return try homePath.get()
    }

    func listDirectory(
        path: String,
        connection: SSHFileExplorerConnection,
        showHidden: Bool
    ) async throws -> [FileExplorerEntry] {
        listedPaths.append(path)
        if let result = listings[path] {
            return try result.get()
        }
        return []
    }

    func downloadFile(
        path: String,
        connection: SSHFileExplorerConnection,
        to localURL: URL
    ) async throws {
        downloadedPaths.append(path)
        let data = try downloads[path, default: .success(Data())].get()
        try FileManager.default.createDirectory(
            at: localURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try data.write(to: localURL)
    }

    func createFile(path: String, connection: SSHFileExplorerConnection) async throws {
        mutationOperations.append("create-file:\(path)")
    }

    func createDirectory(path: String, connection: SSHFileExplorerConnection) async throws {
        mutationOperations.append("create-directory:\(path)")
    }

    func rename(
        path: String,
        to destinationPath: String,
        connection: SSHFileExplorerConnection
    ) async throws {
        mutationOperations.append("rename:\(path)->\(destinationPath)")
    }

    func delete(path: String, connection: SSHFileExplorerConnection) async throws {
        mutationOperations.append("delete:\(path)")
    }

    func copy(
        path: String,
        to destinationPath: String,
        connection: SSHFileExplorerConnection
    ) async throws {
        mutationOperations.append("copy:\(path)->\(destinationPath)")
    }
}

/// Records removals for a provider without Trash support (SSH/Cloud shape).
private final class RecordingRemovalFileExplorerProvider: FileExplorerProvider {
    var homePath = "/home/dev"
    var isAvailable = true
    private(set) var operations: [String] = []

    func listDirectory(path: String, showHidden: Bool) async throws -> [FileExplorerEntry] {
        []
    }

    func delete(path: String) async throws {
        operations.append("delete:\(path)")
    }

    func moveToTrash(path: String) async throws {
        operations.append("trash:\(path)")
    }
}

private final class DeferredListFileExplorerProvider: FileExplorerProvider {
    var homePath = "/home/dev"
    var isAvailable = true
    private(set) var listCallPaths: [String] = []
    /// Set the instant `listDirectory` hands its resumed value back to the store's
    /// load task. Because that value is delivered on the same MainActor-isolated
    /// continuation that then runs the store's synchronous post-`await` tail
    /// (cancellation check + error handling), observing this flag from any other
    /// MainActor work means the resumed load task has fully run. This lets the
    /// cancelled-load test wait on the real completion signal instead of sleeping.
    private(set) var didCompleteListing = false
    private var continuation: CheckedContinuation<[FileExplorerEntry], Error>?

    func listDirectory(path: String, showHidden: Bool) async throws -> [FileExplorerEntry] {
        listCallPaths.append(path)
        let entries = try await withCheckedThrowingContinuation { continuation in
            self.continuation = continuation
        }
        didCompleteListing = true
        return entries
    }

    func createFile(path: String) async throws { throw FileExplorerError.mutationFailed }
    func createDirectory(path: String) async throws { throw FileExplorerError.mutationFailed }
    func rename(path: String, to destinationPath: String) async throws { throw FileExplorerError.mutationFailed }
    func delete(path: String) async throws { throw FileExplorerError.mutationFailed }

    func resumeListing(returning entries: [FileExplorerEntry]) {
        continuation?.resume(returning: entries)
        continuation = nil
    }
}

// MARK: - Store Tests

/// The store's `@Published` state is driven by unstructured `Task { ... }` calls that
/// hop to `@MainActor`. Pinning the test class to `@MainActor` keeps observations on
/// the same actor as the mutations, so reads see a consistent snapshot.
@MainActor
@Suite(.serialized)
struct FileExplorerStoreTests {

    struct WaitTimeout: Error, CustomStringConvertible {
        let description: String
    }

    /// Poll until `condition` holds or `timeout` elapses.
    /// The timeout runs off the main actor so a wedged main-actor load fails the
    /// specific test instead of consuming the whole CI job timeout.
    private nonisolated func waitFor(
        _ description: String,
        timeout: TimeInterval = 5.0,
        file: StaticString = #filePath,
        line: UInt = #line,
        _ condition: @MainActor @escaping @Sendable () -> Bool
    ) async throws {
        do {
            try await withThrowingTaskGroup(of: Void.self) { group in
                group.addTask {
                    while !Task.isCancelled {
                        if await MainActor.run(body: condition) {
                            return
                        }
                        try await Task.sleep(nanoseconds: 10_000_000)
                    }
                }
                group.addTask {
                    try await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
                    throw WaitTimeout(description: description)
                }

                _ = try await group.next()
                group.cancelAll()
            }
        } catch {
            await MainActor.run {
                Issue.record("Timed out waiting for: \(description)")
            }
            throw error
        }
    }

    // MARK: - Basic loading

    @Test
    func testLoadRootPopulatesNodes() async throws {
        let provider = MockFileExplorerProvider()
        provider.listings["/home/user/project"] = .success([
            FileExplorerEntry(name: "src", path: "/home/user/project/src", isDirectory: true),
            FileExplorerEntry(name: "README.md", path: "/home/user/project/README.md", isDirectory: false),
        ])

        let store = FileExplorerStore()
        store.setProviderForTesting(provider)
        store.setRootPath("/home/user/project")

        try await waitFor("root nodes loaded") { store.rootNodes.count == 2 }

        // Directories should sort before files
        #expect(store.rootNodes[0].name == "src")
        #expect(store.rootNodes[0].isDirectory)
        #expect(store.rootNodes[1].name == "README.md")
        #expect(!(store.rootNodes[1].isDirectory))
    }

    @Test
    func testDisplayRootPathUsesTilde() {
        let provider = MockFileExplorerProvider(homePath: "/home/user")
        let store = FileExplorerStore()
        store.setProviderForTesting(provider)
        store.rootPath = "/home/user/project"
        #expect(store.displayRootPath == "~/project")
    }

    @Test
    func testRemoteShellPathWordKeepsASCIIPathsSingleQuoted() {
        #expect(ProcessSSHFileExplorerTransport.remoteShellPathWord("/tmp/it's.md") == #"'/tmp/it'\''s.md'"#)
    }

    @Test
    func testRemoteShellPathWordPreservesNFCBytesThroughProcessArguments() throws {
        // https://github.com/manaflow-ai/cmux/issues/14891: Process decomposes
        // argv to NFD, so a precomposed remote name must not appear literally.
        for name in ["モデル.md", "보고서.md", "résumé.md", "отчёт.md", "it's é.md"] {
            let path = "/tmp/nfd/" + name.precomposedStringWithCanonicalMapping
            let word = ProcessSSHFileExplorerTransport.remoteShellPathWord(path)
            let wordIsASCII = word.unicodeScalars.allSatisfy { $0.isASCII }
            #expect(wordIsASCII)

            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/bin/sh")
            process.arguments = ["-c", "printf '%s' \(word)"]
            let pipe = Pipe()
            process.standardOutput = pipe
            try process.run()
            let output = pipe.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            #expect(process.terminationStatus == 0)
            #expect(output == Data(path.utf8))
        }
    }

    @Test
    func testRemoteProviderSupportsFilesystemMutations() async throws {
        let transport = MockSSHFileExplorerTransport()
        let connection = SSHFileExplorerConnection(
            destination: "dev@example.com",
            port: nil,
            identityFile: nil,
            sshOptions: []
        )
        let provider = SSHFileExplorerProvider(
            connection: connection,
            displayTarget: "dev@example.com",
            homePath: "/home/dev",
            isAvailable: true,
            transport: transport
        )

        try await provider.createDirectory(path: "/home/dev/new-folder")
        try await provider.createFile(path: "/home/dev/new-folder/new-file")
        try await provider.rename(
            path: "/home/dev/new-folder/new-file",
            to: "/home/dev/new-folder/renamed-file"
        )
        try await provider.copy(
            path: "/home/dev/new-folder/renamed-file",
            to: "/home/dev/new-folder/renamed-file copy"
        )
        try await provider.delete(path: "/home/dev/new-folder")

        #expect(!provider.supportsTrash)
        #expect(transport.mutationOperations == [
            "create-directory:/home/dev/new-folder",
            "create-file:/home/dev/new-folder/new-file",
            "rename:/home/dev/new-folder/new-file->/home/dev/new-folder/renamed-file",
            "copy:/home/dev/new-folder/renamed-file->/home/dev/new-folder/renamed-file copy",
            "delete:/home/dev/new-folder",
        ])
    }

    @Test
    func testStoreRemovalWithoutTrashDeletesPermanently() async throws {
        let provider = RecordingRemovalFileExplorerProvider()
        let store = FileExplorerStore()
        store.setProviderForTesting(provider, reloadIfAvailable: false)
        store.rootPath = "/home/dev/project"

        #expect(!store.removesToTrash)
        try await store.removeEntries(paths: ["/home/dev/project/a", "/home/dev/project/a/b"])

        #expect(provider.operations == ["delete:/home/dev/project/a"])
    }

    @Test
    func testLocalStoreMutationsCreateRenameAndDeleteEntries() async throws {
        let rootURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("cmux-file-explorer-mutations-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: rootURL, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: rootURL) }

        let trashURL = try Self.makeTemporaryDirectory("cmux-file-explorer-trash")
        defer { try? FileManager.default.removeItem(at: trashURL) }
        let store = FileExplorerStore()
        store.setProviderForTesting(Self.trashRecordingProvider(trashURL: trashURL), reloadIfAvailable: false)
        store.rootPath = rootURL.path

        let folderPath = try await store.createEntry(
            kind: .directory,
            in: rootURL.path,
            named: "new-folder"
        )
        let filePath = try await store.createEntry(
            kind: .file,
            in: folderPath,
            named: "new-file.txt"
        )
        #expect(FileManager.default.fileExists(atPath: folderPath))
        #expect(FileManager.default.fileExists(atPath: filePath))

        let renamedPath = try await store.renameEntry(path: filePath, toName: "renamed.txt")
        #expect(!FileManager.default.fileExists(atPath: filePath))
        #expect(FileManager.default.fileExists(atPath: renamedPath))

        try await store.removeEntries(paths: [folderPath])
        #expect(!FileManager.default.fileExists(atPath: folderPath))
        #expect(FileManager.default.fileExists(
            atPath: trashURL.appendingPathComponent("new-folder/renamed.txt").path
        ))
    }

    @Test
    func testMutationNamesCannotEscapeParentDirectory() async throws {
        let rootURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("cmux-file-explorer-validation-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: rootURL, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: rootURL) }

        let store = FileExplorerStore()
        store.setProviderForTesting(LocalFileExplorerProvider(), reloadIfAvailable: false)
        store.rootPath = rootURL.path

        await #expect(throws: FileExplorerError.self) {
            try await store.createEntry(kind: .file, in: rootURL.path, named: "../outside")
        }
        #expect(!FileManager.default.fileExists(atPath: rootURL.deletingLastPathComponent().appendingPathComponent("outside").path))
    }

    @Test
    func testMutationsAllowRootPathWithTrailingSlash() async throws {
        let rootURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("cmux-file-explorer-trailing-root-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: rootURL, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: rootURL) }

        let trashURL = try Self.makeTemporaryDirectory("cmux-file-explorer-trailing-trash")
        defer { try? FileManager.default.removeItem(at: trashURL) }
        let store = FileExplorerStore()
        store.setProviderForTesting(Self.trashRecordingProvider(trashURL: trashURL), reloadIfAvailable: false)
        store.rootPath = rootURL.path + "/"

        let filePath = try await store.createEntry(kind: .file, in: store.rootPath, named: "new-file")
        #expect(FileManager.default.fileExists(atPath: filePath))
        try await store.removeEntries(paths: [filePath])
        #expect(!FileManager.default.fileExists(atPath: filePath))
    }

    @Test
    func testLocalStoreMutationsSupportCaseOnlyRename() async throws {
        let rootURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("cmux-file-explorer-case-rename-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: rootURL, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: rootURL) }

        let sourceURL = rootURL.appendingPathComponent("Readme.md")
        try Data("content".utf8).write(to: sourceURL)
        let store = FileExplorerStore()
        store.setProviderForTesting(LocalFileExplorerProvider(), reloadIfAvailable: false)
        store.rootPath = rootURL.path

        let destinationPath = try await store.renameEntry(path: sourceURL.path, toName: "README.md")
        #expect(destinationPath == rootURL.appendingPathComponent("README.md").path)
        // fileExists is case-insensitive on default APFS, so compare the on-disk names.
        #expect(try FileManager.default.contentsOfDirectory(atPath: rootURL.path) == ["README.md"])
        #expect(try String(contentsOfFile: destinationPath, encoding: .utf8) == "content")
    }

    @Test
    func testLocalCreateAndRenameRejectExistingNamesWithoutTouchingThem() async throws {
        let rootURL = try Self.makeTemporaryDirectory("cmux-file-explorer-collision")
        defer { try? FileManager.default.removeItem(at: rootURL) }
        let existingURL = rootURL.appendingPathComponent("notes.txt")
        try Data("keep".utf8).write(to: existingURL)
        let otherURL = rootURL.appendingPathComponent("other.txt")
        try Data("other".utf8).write(to: otherURL)
        let folderURL = rootURL.appendingPathComponent("folder", isDirectory: true)
        try FileManager.default.createDirectory(at: folderURL, withIntermediateDirectories: false)

        let store = FileExplorerStore()
        store.setProviderForTesting(LocalFileExplorerProvider(), reloadIfAvailable: false)
        store.rootPath = rootURL.path

        await #expect(throws: FileExplorerError.mutationTargetExists) {
            try await store.createEntry(kind: .file, in: rootURL.path, named: "notes.txt")
        }
        #expect(try String(contentsOf: existingURL, encoding: .utf8) == "keep")

        await #expect(throws: FileExplorerError.mutationTargetExists) {
            try await store.createEntry(kind: .directory, in: rootURL.path, named: "notes.txt")
        }
        await #expect(throws: FileExplorerError.mutationTargetExists) {
            try await store.createEntry(kind: .directory, in: rootURL.path, named: "folder")
        }
        await #expect(throws: FileExplorerError.mutationTargetExists) {
            try await store.createEntry(kind: .file, in: rootURL.path, named: "folder")
        }
        await #expect(throws: FileExplorerError.mutationTargetExists) {
            try await store.renameEntry(path: otherURL.path, toName: "notes.txt")
        }
        #expect(try String(contentsOf: existingURL, encoding: .utf8) == "keep")
        #expect(try String(contentsOf: otherURL, encoding: .utf8) == "other")
    }

    @Test
    func testLocalStoreRemovalMovesSelectionToTrash() async throws {
        let rootURL = try Self.makeTemporaryDirectory("cmux-file-explorer-trash-root")
        defer { try? FileManager.default.removeItem(at: rootURL) }
        let trashURL = try Self.makeTemporaryDirectory("cmux-file-explorer-trash-bin")
        defer { try? FileManager.default.removeItem(at: trashURL) }

        let folderURL = rootURL.appendingPathComponent("folder", isDirectory: true)
        try FileManager.default.createDirectory(at: folderURL, withIntermediateDirectories: false)
        let nestedURL = folderURL.appendingPathComponent("nested.txt")
        try Data("nested".utf8).write(to: nestedURL)
        let fileURL = rootURL.appendingPathComponent("file.txt")
        try Data("file".utf8).write(to: fileURL)
        let keptURL = rootURL.appendingPathComponent("kept.txt")
        try Data("kept".utf8).write(to: keptURL)

        let store = FileExplorerStore()
        store.setProviderForTesting(Self.trashRecordingProvider(trashURL: trashURL), reloadIfAvailable: false)
        store.rootPath = rootURL.path
        #expect(store.removesToTrash)

        // A multi-selection that includes a folder and one of its children
        // trashes the folder once, plus the sibling file.
        try await store.removeEntries(paths: [folderURL.path, nestedURL.path, fileURL.path])

        #expect(!FileManager.default.fileExists(atPath: folderURL.path))
        #expect(!FileManager.default.fileExists(atPath: fileURL.path))
        #expect(FileManager.default.fileExists(atPath: keptURL.path))
        let trashed = try FileManager.default.contentsOfDirectory(atPath: trashURL.path).sorted()
        #expect(trashed == ["file.txt", "folder"])
        #expect(try String(
            contentsOf: trashURL.appendingPathComponent("folder/nested.txt"),
            encoding: .utf8
        ) == "nested")
    }

    @Test
    func testLocalStoreDuplicateCreatesFinderStyleCopies() async throws {
        let rootURL = try Self.makeTemporaryDirectory("cmux-file-explorer-duplicate")
        defer { try? FileManager.default.removeItem(at: rootURL) }
        let fileURL = rootURL.appendingPathComponent("notes.txt")
        try Data("notes".utf8).write(to: fileURL)
        let folderURL = rootURL.appendingPathComponent("src", isDirectory: true)
        try FileManager.default.createDirectory(at: folderURL, withIntermediateDirectories: false)
        try Data("main".utf8).write(to: folderURL.appendingPathComponent("main.swift"))

        let store = FileExplorerStore()
        store.setProviderForTesting(LocalFileExplorerProvider(), reloadIfAvailable: false)
        store.rootPath = rootURL.path

        let firstCopy = try await store.duplicateEntry(path: fileURL.path)
        #expect(firstCopy == rootURL.appendingPathComponent("notes copy.txt").path)
        #expect(try String(contentsOfFile: firstCopy, encoding: .utf8) == "notes")
        #expect(store.selectedPath == firstCopy)

        let secondCopy = try await store.duplicateEntry(path: fileURL.path)
        #expect(secondCopy == rootURL.appendingPathComponent("notes copy 2.txt").path)
        #expect(try String(contentsOfFile: fileURL.path, encoding: .utf8) == "notes")

        let folderCopy = try await store.duplicateEntry(path: folderURL.path)
        #expect(folderCopy == rootURL.appendingPathComponent("src copy").path)
        #expect(FileManager.default.fileExists(atPath: (folderCopy as NSString).appendingPathComponent("main.swift")))
        #expect(FileManager.default.fileExists(atPath: folderURL.appendingPathComponent("main.swift").path))
    }

    @Test
    func testDuplicateNameKeepsDirectoriesAndDotfilesWhole() {
        #expect(FileExplorerStore.duplicateName(for: "a.tar.gz", isDirectory: false, existingNames: []) == "a.tar copy.gz")
        #expect(FileExplorerStore.duplicateName(for: ".env", isDirectory: false, existingNames: []) == ".env copy")
        #expect(FileExplorerStore.duplicateName(for: "v1.2", isDirectory: true, existingNames: ["v1.2 copy"]) == "v1.2 copy 2")
    }

    private static func makeTemporaryDirectory(_ prefix: String) throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        return url
    }

    /// A local provider whose Trash is a test-owned directory, so tests never
    /// touch the user's real Trash.
    private static func trashRecordingProvider(trashURL: URL) -> LocalFileExplorerProvider {
        LocalFileExplorerProvider(trashItem: { url in
            try FileManager.default.moveItem(
                at: url,
                to: trashURL.appendingPathComponent(url.lastPathComponent)
            )
        })
    }

    @Test
    func testRemoteWorkspaceRootRequestResolvesSSHHomeInsteadOfKeepingLocalPath() async throws {
        let transport = MockSSHFileExplorerTransport(homePath: .success("/home/dev"))
        transport.listings["/home/dev"] = .success([
            FileExplorerEntry(name: "project", path: "/home/dev/project", isDirectory: true),
        ])
        let connection = SSHFileExplorerConnection(
            destination: "dev@ubuntu-host",
            port: 2222,
            identityFile: "/Users/alice/.ssh/id_ed25519",
            sshOptions: ["ControlPath /tmp/cmux-ssh-%C"]
        )

        let store = FileExplorerStore()
        store.setProviderForTesting(LocalFileExplorerProvider())
        store.setRootPath("/Users/alice")

        store.applyWorkspaceRoot(
            .remoteSSH(
                workspaceId: UUID(),
                connection: connection,
                displayTarget: "dev@ubuntu-host:2222",
                rootPath: nil,
                isAvailable: true,
                unavailableDetail: nil
            ),
            sshTransport: transport
        )

        try await waitFor("remote home resolved and loaded") {
            store.rootPath == "/home/dev" &&
                store.rootNodes.map(\.name) == ["project"]
        }

        #expect(store.provider is SSHFileExplorerProvider)
        #expect(store.rootPath == "/home/dev")
        #expect(store.displayRootPath == "~")
        #expect(transport.resolvedHomeConnections == [connection])
        #expect(transport.listedPaths == ["/home/dev"])
    }

    @Test
    func testRemoteSSHWorkspaceRootFollowsReportedDirectoryAfterHomeResolution() async throws {
        let workspaceId = UUID()
        let transport = MockSSHFileExplorerTransport(homePath: .success("/home/dev"))
        transport.listings["/home/dev"] = .success([
            FileExplorerEntry(name: "project", path: "/home/dev/project", isDirectory: true),
        ])
        transport.listings["/srv/app"] = .success([
            FileExplorerEntry(name: "main.go", path: "/srv/app/main.go", isDirectory: false),
        ])
        let connection = SSHFileExplorerConnection(
            destination: "dev@ubuntu-host",
            port: nil,
            identityFile: nil,
            sshOptions: []
        )

        let store = FileExplorerStore()
        store.applyWorkspaceRoot(
            .remoteSSH(
                workspaceId: workspaceId,
                connection: connection,
                displayTarget: "dev@ubuntu-host",
                rootPath: nil,
                isAvailable: true,
                unavailableDetail: nil
            ),
            sshTransport: transport
        )

        try await waitFor("initial remote home resolved") {
            store.rootPath == "/home/dev" && store.rootNodes.map(\.name) == ["project"]
        }

        // Simulate remote shell reporting a `cd /srv/app` via `surface.report_pwd`.
        store.applyWorkspaceRoot(
            .remoteSSH(
                workspaceId: workspaceId,
                connection: connection,
                displayTarget: "dev@ubuntu-host",
                rootPath: "/srv/app",
                isAvailable: true,
                unavailableDetail: nil
            ),
            sshTransport: transport
        )

        try await waitFor("remote cwd updated from home to /srv/app") {
            store.rootPath == "/srv/app" && store.rootNodes.map(\.name) == ["main.go"]
        }

        #expect(store.displayRootPath == "/srv/app")
        #expect(transport.resolvedHomeConnections.count == 1)
        #expect(transport.listedPaths == ["/home/dev", "/srv/app"])
    }

    @Test
    func testPersistentSSHStartupCommandEmbedsRemoteShellIntegrationForCWDReporting() throws {
        let commandWithRelay = TabManager.persistentSSHStartupCommand(relayPort: 54321)
        let flagRange = try #require(commandWithRelay.range(of: "--command-b64 "))
        let afterFlag = commandWithRelay[flagRange.upperBound...]
        // Inside the outer `/bin/sh -c '...'`, single quotes around the base64 payload are escaped as `'\''`.
        let quoteMarker = #"'\"'\"'"#
        let altEscapedQuote = #"'\''"#
        let payloadStart: Substring
        if afterFlag.hasPrefix(altEscapedQuote) {
            payloadStart = afterFlag.dropFirst(altEscapedQuote.count)
        } else if afterFlag.hasPrefix(quoteMarker) {
            payloadStart = afterFlag.dropFirst(quoteMarker.count)
        } else {
            payloadStart = afterFlag
        }
        let base64Characters = CharacterSet(
            charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/="
        )
        let encodedPayload = String(payloadStart.prefix { scalar in
            scalar.unicodeScalars.allSatisfy { base64Characters.contains($0) }
        })
        let decodedData = try #require(Data(base64Encoded: encodedPayload))
        let decodedScript = try #require(String(data: decodedData, encoding: .utf8))

        #expect(decodedScript.contains("export CMUX_SOCKET_PATH=127.0.0.1:54321"))
        #expect(decodedScript.contains("export CMUX_SHELL_INTEGRATION_DIR=\"$HOME/.cmux/relay/54321.shell\""))
        #expect(decodedScript.contains("cmux_workspace_id='__CMUX_WORKSPACE_ID__'"))
        #expect(decodedScript.contains("cmux_surface_id='__CMUX_SURFACE_ID__'"))
        #expect(decodedScript.contains("--internal-persistent-pty-exec"))

        let commandWithoutRelay = TabManager.persistentSSHStartupCommand(relayPort: nil)
        #expect(!commandWithoutRelay.contains("--command-b64"))
    }

    @Test
    func testSwitchingFromLocalToRemoteRepointsTreeToRemoteHome() async throws {
        let transport = MockSSHFileExplorerTransport(homePath: .success("/home/dev"))
        transport.listings["/home/dev"] = .success([
            FileExplorerEntry(name: ".ssh", path: "/home/dev/.ssh", isDirectory: true),
        ])
        let localProvider = MockFileExplorerProvider(homePath: "/Users/alice")
        localProvider.listings["/Users/alice"] = .success([
            FileExplorerEntry(name: "Desktop", path: "/Users/alice/Desktop", isDirectory: true),
        ])

        let store = FileExplorerStore()
        store.setProviderForTesting(localProvider)
        store.setRootPath("/Users/alice")
        try await waitFor("local root loaded") {
            store.rootPath == "/Users/alice" &&
                store.rootNodes.map(\.name) == ["Desktop"]
        }

        store.applyWorkspaceRoot(
            .remoteSSH(
                workspaceId: UUID(),
                connection: SSHFileExplorerConnection(
                    destination: "dev@ubuntu-host",
                    port: nil,
                    identityFile: nil,
                    sshOptions: []
                ),
                displayTarget: "dev@ubuntu-host",
                rootPath: nil,
                isAvailable: true,
                unavailableDetail: nil
            ),
            sshTransport: transport
        )

        try await waitFor("remote root replaces local root") {
            store.rootPath == "/home/dev" &&
                store.rootNodes.map(\.name) == [".ssh"]
        }

        #expect(store.provider is SSHFileExplorerProvider)
        #expect(transport.resolvedHomeConnections.map(\.destination) == ["dev@ubuntu-host"])
    }

    @Test
    func testRemoteWorkspaceRootTracksRequestedWorkingDirectory() async throws {
        let transport = MockSSHFileExplorerTransport(homePath: .success("/home/dev"))
        transport.listings["/srv/app"] = .success([
            FileExplorerEntry(name: "Package.swift", path: "/srv/app/Package.swift", isDirectory: false),
        ])
        let store = FileExplorerStore()

        store.applyWorkspaceRoot(
            .remoteSSH(
                workspaceId: UUID(),
                connection: SSHFileExplorerConnection(
                    destination: "dev@ubuntu-host",
                    port: nil,
                    identityFile: nil,
                    sshOptions: []
                ),
                displayTarget: "dev@ubuntu-host",
                rootPath: "/srv/app",
                isAvailable: true,
                unavailableDetail: nil
            ),
            sshTransport: transport
        )

        try await waitFor("remote requested cwd loaded") {
            store.rootPath == "/srv/app" &&
                store.rootNodes.map(\.name) == ["Package.swift"]
        }

        #expect(transport.resolvedHomeConnections == [])
        #expect(transport.listedPaths == ["/srv/app"])
        #expect(store.displayRootPath == "/srv/app")
    }

    @Test
    func testRemoteFilePreviewMaterializesThroughSSHProvider() async throws {
        let transport = MockSSHFileExplorerTransport(homePath: .success("/home/dev"))
        transport.listings["/srv/app"] = .success([
            FileExplorerEntry(name: "README.md", path: "/srv/app/README.md", isDirectory: false),
        ])
        transport.downloads["/srv/app/README.md"] = .success(Data("# Remote\n".utf8))
        let store = FileExplorerStore()
        store.applyWorkspaceRoot(
            .remoteSSH(
                workspaceId: UUID(),
                connection: SSHFileExplorerConnection(
                    destination: "dev@ubuntu-host",
                    port: nil,
                    identityFile: nil,
                    sshOptions: []
                ),
                displayTarget: "dev@ubuntu-host",
                rootPath: "/srv/app",
                isAvailable: true,
                unavailableDetail: nil
            ),
            sshTransport: transport
        )

        try await waitFor("remote requested cwd loaded") {
            store.rootNodes.map(\.name) == ["README.md"]
        }
        let localURL = try await store.materializeRemoteFileForPreview(path: "/srv/app/README.md")

        #expect(transport.downloadedPaths == ["/srv/app/README.md"])
        #expect(try String(contentsOf: localURL, encoding: .utf8) == "# Remote\n")
        #expect(localURL.path.contains("cmux-remote-file-previews"))
    }

    @Test
    func testCancelledRootLoadDoesNotClearRemoteUnavailableStatus() async throws {
        let provider = DeferredListFileExplorerProvider()
        let store = FileExplorerStore()
        store.setProviderForTesting(provider)
        store.setRootPath("/home/dev")

        try await waitFor("root listing started") {
            provider.listCallPaths == ["/home/dev"]
        }

        store.applyWorkspaceRoot(
            .remoteSSH(
                workspaceId: UUID(),
                connection: SSHFileExplorerConnection(
                    destination: "dev@ubuntu-host",
                    port: nil,
                    identityFile: nil,
                    sshOptions: []
                ),
                displayTarget: "dev@ubuntu-host",
                rootPath: nil,
                isAvailable: false,
                unavailableDetail: nil
            ),
            sshTransport: MockSSHFileExplorerTransport()
        )

        let unavailableMessage = String(
            localized: "fileExplorer.status.sshUnavailable",
            defaultValue: "SSH files unavailable"
        )
        #expect(store.rootStatusMessage == unavailableMessage)

        provider.resumeListing(returning: [
            FileExplorerEntry(name: "stale", path: "/home/dev/stale", isDirectory: true),
        ])

        // Wait on the real completion signal: the resumed (already-cancelled) root
        // load task running to completion. `didCompleteListing` flips on the same
        // MainActor continuation that runs the load task's post-`await` tail, so once
        // it is observed the cancelled task has finished and can no longer mutate
        // state. Then assert it left the unavailable status and empty tree intact.
        try await waitFor("cancelled root load finished") { provider.didCompleteListing }

        #expect(store.rootStatusMessage == unavailableMessage)
        #expect(store.rootNodes.isEmpty)
    }

    // MARK: - Expansion state persistence

    @Test
    func testExpandedPathsPersistAcrossProviderChange() async throws {
        let provider1 = MockFileExplorerProvider()
        provider1.listings["/home/user/project"] = .success([
            FileExplorerEntry(name: "src", path: "/home/user/project/src", isDirectory: true),
        ])
        provider1.listings["/home/user/project/src"] = .success([
            FileExplorerEntry(name: "main.swift", path: "/home/user/project/src/main.swift", isDirectory: false),
        ])

        let store = FileExplorerStore()
        store.setProviderForTesting(provider1)
        store.setRootPath("/home/user/project")
        try await waitFor("root loaded") { store.rootNodes.contains { $0.name == "src" } }

        let srcNode = store.rootNodes.first { $0.name == "src" }!
        store.expand(node: srcNode)
        try await waitFor("src expanded") { srcNode.children?.count == 1 }

        #expect(store.expandedPaths.contains("/home/user/project/src"))

        // Switch to a new provider (simulating provider recreation)
        let provider2 = MockFileExplorerProvider()
        provider2.listings["/home/user/project"] = .success([
            FileExplorerEntry(name: "src", path: "/home/user/project/src", isDirectory: true),
        ])
        provider2.listings["/home/user/project/src"] = .success([
            FileExplorerEntry(name: "main.swift", path: "/home/user/project/src/main.swift", isDirectory: false),
            FileExplorerEntry(name: "lib.swift", path: "/home/user/project/src/lib.swift", isDirectory: false),
        ])
        store.setProviderForTesting(provider2)

        #expect(store.expandedPaths.contains("/home/user/project/src"))

        try await waitFor("src re-hydrated with 2 children") {
            (store.rootNodes.first { $0.name == "src" }?.children?.count ?? 0) == 2
        }
        let newSrcNode = store.rootNodes.first { $0.name == "src" }
        #expect(newSrcNode != nil)
        #expect(newSrcNode?.children?.count == 2)
    }

    // MARK: - SSH hydration

    @Test
    func testExpandedRemoteNodesHydrateWhenProviderBecomesAvailable() async throws {
        let provider = MockFileExplorerProvider(isAvailable: false)

        let store = FileExplorerStore()
        store.setProviderForTesting(provider)
        store.setRootPath("/home/user/project")
        // Wait for the initial load attempt to actually reach the provider,
        // not just for `isRootLoading` to drop (which may already be false
        // before the unstructured Task runs).
        try await waitFor("initial root load attempt finished") {
            provider.listCallPaths.contains("/home/user/project") && store.isRootLoading == false
        }

        // Root load fails because provider unavailable
        #expect(store.rootNodes.isEmpty)

        // Manually track expanded state (user expanded before provider was ready)
        store.expand(node: FileExplorerNode(name: "src", path: "/home/user/project/src", isDirectory: true))
        #expect(store.expandedPaths.contains("/home/user/project/src"))

        // Provider becomes available
        provider.isAvailable = true
        provider.listings["/home/user/project"] = .success([
            FileExplorerEntry(name: "src", path: "/home/user/project/src", isDirectory: true),
        ])
        provider.listings["/home/user/project/src"] = .success([
            FileExplorerEntry(name: "app.swift", path: "/home/user/project/src/app.swift", isDirectory: false),
        ])

        store.hydrateExpandedNodes()

        try await waitFor("src hydrated") {
            (store.rootNodes.first { $0.name == "src" }?.children?.count ?? 0) == 1
        }
        let srcNode = store.rootNodes.first { $0.name == "src" }
        #expect(srcNode != nil)
        #expect(srcNode?.children?.first?.name == "app.swift")
    }

    @Test
    func testExpandedNodesSurviveStoreRecreation() async throws {
        let provider = MockFileExplorerProvider()
        provider.listings["/home/user/project"] = .success([
            FileExplorerEntry(name: "lib", path: "/home/user/project/lib", isDirectory: true),
        ])
        provider.listings["/home/user/project/lib"] = .success([
            FileExplorerEntry(name: "utils.swift", path: "/home/user/project/lib/utils.swift", isDirectory: false),
        ])

        let store = FileExplorerStore()
        store.setProviderForTesting(provider)
        store.setRootPath("/home/user/project")
        try await waitFor("root loaded") { store.rootNodes.contains { $0.name == "lib" } }

        let libNode = store.rootNodes.first { $0.name == "lib" }!
        store.expand(node: libNode)
        try await waitFor("lib expanded") { libNode.children?.count == 1 }

        #expect(store.isExpanded(libNode))

        // Simulate provider recreation
        let newProvider = MockFileExplorerProvider()
        newProvider.listings["/home/user/project"] = .success([
            FileExplorerEntry(name: "lib", path: "/home/user/project/lib", isDirectory: true),
        ])
        newProvider.listings["/home/user/project/lib"] = .success([
            FileExplorerEntry(name: "utils.swift", path: "/home/user/project/lib/utils.swift", isDirectory: false),
            FileExplorerEntry(name: "helpers.swift", path: "/home/user/project/lib/helpers.swift", isDirectory: false),
        ])

        store.setProviderForTesting(newProvider)

        #expect(store.expandedPaths.contains("/home/user/project/lib"))
        try await waitFor("lib re-hydrated with 2 children") {
            (store.rootNodes.first { $0.name == "lib" }?.children?.count ?? 0) == 2
        }
    }

    // MARK: - Error clearing

    @Test
    func testStaleErrorClearsOnRetry() async throws {
        let provider = MockFileExplorerProvider()
        provider.listings["/home/user/project"] = .success([
            FileExplorerEntry(name: "src", path: "/home/user/project/src", isDirectory: true),
        ])
        provider.listings["/home/user/project/src"] = .failure(
            FileExplorerError.sshCommandFailed("connection reset")
        )

        let store = FileExplorerStore()
        store.setProviderForTesting(provider)
        store.setRootPath("/home/user/project")
        try await waitFor("root loaded") { store.rootNodes.contains { $0.name == "src" } }

        let srcNode = store.rootNodes.first { $0.name == "src" }!
        store.expand(node: srcNode)
        try await waitFor("src error surfaced") { srcNode.error != nil }

        // Fix the listing and retry
        provider.listings["/home/user/project/src"] = .success([
            FileExplorerEntry(name: "main.swift", path: "/home/user/project/src/main.swift", isDirectory: false),
        ])
        store.collapse(node: srcNode)
        store.expand(node: srcNode)
        try await waitFor("src retry loaded") { srcNode.children?.count == 1 }

        #expect(srcNode.error == nil)
        #expect(srcNode.children != nil)
    }

    // MARK: - Selection persistence

    @Test
    func testMultiSelectionKeepsAnchorAndSelectedPaths() {
        let store = FileExplorerStore()
        let readme = FileExplorerNode(name: "README.md", path: "/project/README.md", isDirectory: false)
        let package = FileExplorerNode(name: "Package.swift", path: "/project/Package.swift", isDirectory: false)

        store.select(nodes: [readme, package], anchor: package)

        #expect(store.selectedPath == "/project/Package.swift")
        #expect(store.selectedPaths == ["/project/README.md", "/project/Package.swift"])

        store.select(node: readme)

        #expect(store.selectedPath == "/project/README.md")
        #expect(store.selectedPaths == ["/project/README.md"])

        store.select(node: nil)

        #expect(store.selectedPath == nil)
        #expect(store.selectedPaths.isEmpty)
    }

    @Test
    func testRestoredMultiSelectionScrollsToAnchorRow() {
        let exactRows = IndexSet([2, 7, 11])

        #expect(FileExplorerSelectionRestoration.scrollRow(anchorRow: 7, exactRows: exactRows) == 7)
        #expect(FileExplorerSelectionRestoration.scrollRow(anchorRow: 4, exactRows: exactRows) == 2)
        #expect(FileExplorerSelectionRestoration.scrollRow(anchorRow: nil, exactRows: exactRows) == 2)
        #expect(
            FileExplorerSelectionRestoration.scrollRow(anchorRow: nil, exactRows: []) == nil
        )
    }

    // MARK: - Outline refresh

    @Test
    func testOutlineReplacesNestedRowsWhenContentRevisionChangesWithoutCountChanges() async throws {
        let rootPath = "/home/user/project"
        let sourcePath = "\(rootPath)/Sources"
        let provider = MockFileExplorerProvider()
        provider.listings[rootPath] = .success([
            FileExplorerEntry(name: "Sources", path: sourcePath, isDirectory: true),
        ])
        provider.listings[sourcePath] = .success([
            FileExplorerEntry(name: "Removed.swift", path: "\(sourcePath)/Removed.swift", isDirectory: false),
        ])

        let store = FileExplorerStore()
        store.setProviderForTesting(provider)
        store.setRootPath(rootPath)
        try await waitFor("initial root loaded") { store.rootNodes.count == 1 }

        let sourceNode = try #require(store.rootNodes.first)
        store.expand(node: sourceNode)
        try await waitFor("initial nested file loaded") {
            sourceNode.children?.map(\.name) == ["Removed.swift"]
        }

        let coordinator = FileExplorerPanelView.Coordinator(
            store: store,
            state: FileExplorerState(),
            onOpenFilePreview: { _ in }
        )
        let container = FileExplorerContainerView(coordinator: coordinator, presentation: .files)
        coordinator.reloadIfNeeded()
        let outlineView = try #require(coordinator.outlineView)
        #expect((outlineView.item(atRow: 1) as? FileExplorerNode)?.name == "Removed.swift")

        provider.listings[sourcePath] = .success([
            FileExplorerEntry(name: "Added.swift", path: "\(sourcePath)/Added.swift", isDirectory: false),
        ])
        store.reload()
        try await waitFor("reloaded nested file") {
            store.rootNodes.first?.children?.map(\.name) == ["Added.swift"]
        }
        coordinator.reloadIfNeeded()

        let visibleNames = (0..<outlineView.numberOfRows).compactMap {
            (outlineView.item(atRow: $0) as? FileExplorerNode)?.name
        }
        #expect(visibleNames == ["Sources", "Added.swift"])
        withExtendedLifetime(container) {}
    }

    @Test
    func testRevisionReloadRestoresNestedExpansionAndSelection() async throws {
        let rootPath = "/home/user/project"
        let projectPath = "\(rootPath)/App"
        let sourcePath = "\(projectPath)/Sources"
        let keepPath = "\(sourcePath)/Keep.swift"
        let provider = MockFileExplorerProvider()
        provider.listings[rootPath] = .success([
            FileExplorerEntry(name: "App", path: projectPath, isDirectory: true),
        ])
        provider.listings[projectPath] = .success([
            FileExplorerEntry(name: "Sources", path: sourcePath, isDirectory: true),
        ])
        provider.listings[sourcePath] = .success([
            FileExplorerEntry(name: "Keep.swift", path: keepPath, isDirectory: false),
            FileExplorerEntry(name: "Removed.swift", path: "\(sourcePath)/Removed.swift", isDirectory: false),
        ])

        let store = FileExplorerStore()
        store.setProviderForTesting(provider)
        store.setRootPath(rootPath)
        try await waitFor("nested root loaded") { store.rootNodes.count == 1 }

        let projectNode = try #require(store.rootNodes.first)
        store.expand(node: projectNode)
        try await waitFor("nested project loaded") { projectNode.children?.count == 1 }
        let sourceNode = try #require(projectNode.children?.first)
        store.expand(node: sourceNode)
        try await waitFor("nested source loaded") { sourceNode.children?.count == 2 }
        let keepNode = try #require(sourceNode.children?.first { $0.path == keepPath })
        store.select(node: keepNode)

        let coordinator = FileExplorerPanelView.Coordinator(
            store: store,
            state: FileExplorerState(),
            onOpenFilePreview: { _ in }
        )
        let container = FileExplorerContainerView(coordinator: coordinator, presentation: .files)
        coordinator.reloadIfNeeded()
        let outlineView = try #require(coordinator.outlineView)

        provider.listings[sourcePath] = .success([
            FileExplorerEntry(name: "Added.swift", path: "\(sourcePath)/Added.swift", isDirectory: false),
            FileExplorerEntry(name: "Keep.swift", path: keepPath, isDirectory: false),
        ])
        store.reload()
        try await waitFor("reloaded nested hierarchy") {
            store.rootNodes.first?.children?.first?.children?.map(\.name) == ["Added.swift", "Keep.swift"]
        }
        coordinator.reloadIfNeeded()

        let visibleNames = (0..<outlineView.numberOfRows).compactMap {
            (outlineView.item(atRow: $0) as? FileExplorerNode)?.name
        }
        let selectedNames = outlineView.selectedRowIndexes.compactMap {
            (outlineView.item(atRow: $0) as? FileExplorerNode)?.name
        }
        #expect(visibleNames == ["App", "Sources", "Added.swift", "Keep.swift"])
        #expect(selectedNames == ["Keep.swift"])
        withExtendedLifetime(container) {}
    }

    // MARK: - Collapse/Expand

    @Test
    func testCollapseRemovesFromExpandedPaths() {
        let store = FileExplorerStore()
        let node = FileExplorerNode(name: "src", path: "/project/src", isDirectory: true)
        node.children = []
        store.expand(node: node)
        #expect(store.isExpanded(node))

        store.collapse(node: node)
        #expect(!(store.isExpanded(node)))
    }

    @Test
    func testExpandNonDirectoryDoesNothing() {
        let store = FileExplorerStore()
        let node = FileExplorerNode(name: "file.txt", path: "/project/file.txt", isDirectory: false)
        store.expand(node: node)
        #expect(!(store.isExpanded(node)))
    }

    @Test
    func testSortedChildrenCachesPresortedAndRecomputesOnDirectMutation() {
        let parent = FileExplorerNode(name: "root", path: "/root", isDirectory: true)
        let dir = FileExplorerNode(name: "alpha", path: "/root/alpha", isDirectory: true)
        let file = FileExplorerNode(name: "beta.swift", path: "/root/beta.swift", isDirectory: false)
        parent.setPresortedChildren([dir, file])
        #expect(parent.sortedChildren?.map(\.name) == ["alpha", "beta.swift"])

        let zFile = FileExplorerNode(name: "zeta.txt", path: "/root/zeta.txt", isDirectory: false)
        let aDir = FileExplorerNode(name: "aardvark", path: "/root/aardvark", isDirectory: true)
        parent.children = [zFile, aDir]
        #expect(parent.sortedChildren?.map(\.name) == ["aardvark", "zeta.txt"])
    }

    @Test
    func testCollapseAllClearsExpandedPathsAndBumpsRevision() {
        let store = FileExplorerStore()
        let dirA = FileExplorerNode(name: "a", path: "/project/a", isDirectory: true)
        let dirB = FileExplorerNode(name: "b", path: "/project/b", isDirectory: true)
        dirA.setPresortedChildren([])
        dirB.setPresortedChildren([])

        store.expand(node: dirA)
        store.expand(node: dirB)
        #expect(store.expandedPaths == ["/project/a", "/project/b"])
        let beforeRevision = store.collapseAllRevision

        store.collapseAll()
        #expect(store.expandedPaths.isEmpty)
        #expect(store.collapseAllRevision == beforeRevision &+ 1)

        // Calling collapseAll again when already collapsed is a no-op.
        store.collapseAll()
        #expect(store.collapseAllRevision == beforeRevision &+ 1)
    }

    @Test
    func testRefreshInPlacePreservesExistingNodesAndUpdatesChangesWithoutClearingRoot() async throws {
        let provider = MockFileExplorerProvider()
        provider.listings["/home/user/project"] = .success([
            FileExplorerEntry(name: "src", path: "/home/user/project/src", isDirectory: true),
            FileExplorerEntry(name: "README.md", path: "/home/user/project/README.md", isDirectory: false),
        ])

        let store = FileExplorerStore()
        store.setProviderForTesting(provider)
        store.setRootPath("/home/user/project")

        try await waitFor("initial root loaded") { store.rootNodes.count == 2 }
        let originalSrcNode = try #require(store.node(forPath: "/home/user/project/src"))
        let revisionAfterInitialLoad = store.contentRevision

        provider.listings["/home/user/project"] = .success([
            FileExplorerEntry(name: "src", path: "/home/user/project/src", isDirectory: true),
            FileExplorerEntry(name: "README.md", path: "/home/user/project/README.md", isDirectory: false),
            FileExplorerEntry(name: "NewFile.swift", path: "/home/user/project/NewFile.swift", isDirectory: false),
        ])

        store.refreshInPlace()
        // Tree stays visible (never wiped to empty or loading spinner).
        #expect(!store.isRootLoading)
        #expect(store.rootNodes.count == 2)

        try await waitFor("in-place refresh applied") { store.rootNodes.count == 3 }
        #expect(store.contentRevision == revisionAfterInitialLoad + 1)
        #expect(store.node(forPath: "/home/user/project/src") === originalSrcNode)
        #expect(store.rootNodes.map(\.name) == ["src", "NewFile.swift", "README.md"])
    }

    @Test
    func testLocalProviderDetectsFileAndDirectorySymlinks() async throws {
        let rootURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("cmux-symlink-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: rootURL) }
        try FileManager.default.createDirectory(at: rootURL, withIntermediateDirectories: true)

        let targetDir = rootURL.appendingPathComponent("RealDir", isDirectory: true)
        try FileManager.default.createDirectory(at: targetDir, withIntermediateDirectories: true)
        let targetFile = rootURL.appendingPathComponent("CLAUDE.md")
        try "hello".write(to: targetFile, atomically: true, encoding: .utf8)

        let dirLink = rootURL.appendingPathComponent("LinkedDir")
        let fileLink = rootURL.appendingPathComponent("AGENTS.md")
        try FileManager.default.createSymbolicLink(at: dirLink, withDestinationURL: targetDir)
        try FileManager.default.createSymbolicLink(at: fileLink, withDestinationURL: targetFile)

        let provider = LocalFileExplorerProvider()
        let entries = try await provider.listDirectory(path: rootURL.path, showHidden: true)
        let byName = Dictionary(uniqueKeysWithValues: entries.map { ($0.name, $0) })

        #expect(byName["RealDir"]?.isDirectory == true)
        #expect(byName["RealDir"]?.isSymlink == false)
        #expect(byName["LinkedDir"]?.isDirectory == true)
        #expect(byName["LinkedDir"]?.isSymlink == true)
        #expect(byName["CLAUDE.md"]?.isDirectory == false)
        #expect(byName["CLAUDE.md"]?.isSymlink == false)
        #expect(byName["AGENTS.md"]?.isDirectory == false)
        #expect(byName["AGENTS.md"]?.isSymlink == true)
    }

    @Test
    func testIconResolverMapsFileTypesAndGitBadges() {
        let swiftSpec = FileExplorerIconResolver.resolveSpec(
            name: "ContentView.swift",
            isDirectory: false,
            isExpanded: false,
            style: .highDensity
        )
        #expect(swiftSpec.symbolName == "swift")

        let gitignoreSpec = FileExplorerIconResolver.resolveSpec(
            name: ".gitignore",
            isDirectory: false,
            isExpanded: false,
            style: .highDensity
        )
        #expect(gitignoreSpec.symbolName == "arrow.triangle.branch")

        let closedFolder = FileExplorerIconResolver.resolveSpec(
            name: "Sources",
            isDirectory: true,
            isExpanded: false,
            style: .highDensity
        )
        let openFolder = FileExplorerIconResolver.resolveSpec(
            name: "Sources",
            isDirectory: true,
            isExpanded: true,
            style: .highDensity
        )
        #expect(closedFolder.symbolName == "folder.fill")
        #expect(openFolder.symbolName == "folder")

        #expect(FileExplorerIconResolver.gitBadgeText(for: .modified, isDirectory: false) == "M")
        #expect(FileExplorerIconResolver.gitBadgeText(for: .untracked, isDirectory: false) == "U")
        #expect(FileExplorerIconResolver.gitBadgeText(for: .modified, isDirectory: true) == "●")
    }

    @Test
    func testWorkspaceFileWatchSupportClassifiesNoiseWorkTreeAndGitPaths() {
        let root = "/var/tmp/repo"
        let canonicalRoot = "/private/var/tmp/repo"
        let gitDirs = ResolvedLocalGitWatchDirs(
            repoRoot: root,
            gitDir: "\(root)/.git",
            commonDir: "\(root)/.git",
            canonicalRepoRoot: canonicalRoot,
            canonicalGitDir: "\(canonicalRoot)/.git",
            canonicalCommonDir: "\(canonicalRoot)/.git"
        )

        #expect(WorkspaceFileWatchSupport.classify(
            path: "\(canonicalRoot)/Sources/App.swift",
            watchedRoot: root, canonicalWatchedRoot: canonicalRoot, gitDirs: gitDirs
        ) == .workTree)
        #expect(WorkspaceFileWatchSupport.classify(
            path: "\(canonicalRoot)/node_modules",
            watchedRoot: root, canonicalWatchedRoot: canonicalRoot, gitDirs: gitDirs
        ) == .workTree)
        #expect(WorkspaceFileWatchSupport.classify(
            path: "\(canonicalRoot)/node_modules/pkg/index.js",
            watchedRoot: root, canonicalWatchedRoot: canonicalRoot, gitDirs: gitDirs
        ) == .ignored)
        #expect(WorkspaceFileWatchSupport.classify(
            path: "\(canonicalRoot)/.build/debug/App.o",
            watchedRoot: root, canonicalWatchedRoot: canonicalRoot, gitDirs: gitDirs
        ) == .ignored)
        #expect(WorkspaceFileWatchSupport.classify(
            path: "\(canonicalRoot)/Sources/.DS_Store",
            watchedRoot: root, canonicalWatchedRoot: canonicalRoot, gitDirs: gitDirs
        ) == .ignored)
        #expect(WorkspaceFileWatchSupport.classify(
            path: "\(canonicalRoot)/.git/objects/ab/cdef",
            watchedRoot: root, canonicalWatchedRoot: canonicalRoot, gitDirs: gitDirs
        ) == .ignored)
        #expect(WorkspaceFileWatchSupport.classify(
            path: "\(canonicalRoot)/.git/logs/HEAD",
            watchedRoot: root, canonicalWatchedRoot: canonicalRoot, gitDirs: gitDirs
        ) == .ignored)
        #expect(WorkspaceFileWatchSupport.classify(
            path: "\(canonicalRoot)/.git/index.lock",
            watchedRoot: root, canonicalWatchedRoot: canonicalRoot, gitDirs: gitDirs
        ) == .ignored)
        #expect(WorkspaceFileWatchSupport.classify(
            path: "\(canonicalRoot)/.git/index",
            watchedRoot: root, canonicalWatchedRoot: canonicalRoot, gitDirs: gitDirs
        ) == .gitIndexOrStatus)
        #expect(WorkspaceFileWatchSupport.classify(
            path: "\(canonicalRoot)/.git/HEAD",
            watchedRoot: root, canonicalWatchedRoot: canonicalRoot, gitDirs: gitDirs
        ) == .gitHistoryOrRefs)
        #expect(WorkspaceFileWatchSupport.classify(
            path: "\(canonicalRoot)/.git/refs/heads/main",
            watchedRoot: root, canonicalWatchedRoot: canonicalRoot, gitDirs: gitDirs
        ) == .gitHistoryOrRefs)
        #expect(WorkspaceFileWatchSupport.classify(
            path: "\(canonicalRoot)/.git/packed-refs",
            watchedRoot: root, canonicalWatchedRoot: canonicalRoot, gitDirs: gitDirs
        ) == .gitHistoryOrRefs)

        #expect(WorkspaceFileWatchSupport.mapWatchedPath(
            "\(canonicalRoot)/Sources/App.swift",
            canonicalRoot: canonicalRoot,
            explorerRoot: root
        ) == "\(root)/Sources/App.swift")
    }

    @Test
    func testWorkspaceFileWatchSupportResolvesLinkedWorktreeAndIgnoresSiblingWorktrees() throws {
        let baseURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("cmux-watch-worktree-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: baseURL) }

        let mainGitDir = baseURL.appendingPathComponent("main/.git", isDirectory: true)
        let featGitDir = mainGitDir.appendingPathComponent("worktrees/feat", isDirectory: true)
        let otherGitDir = mainGitDir.appendingPathComponent("worktrees/other", isDirectory: true)
        let featWorktree = baseURL.appendingPathComponent("wt-feat", isDirectory: true)
        let featSubdir = featWorktree.appendingPathComponent("Sources/Sub", isDirectory: true)

        try FileManager.default.createDirectory(at: featGitDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: otherGitDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: featSubdir, withIntermediateDirectories: true)
        try "gitdir: \(featGitDir.path)\n".write(
            to: featWorktree.appendingPathComponent(".git"),
            atomically: true,
            encoding: .utf8
        )
        try "../..\n".write(
            to: featGitDir.appendingPathComponent("commondir"),
            atomically: true,
            encoding: .utf8
        )

        let resolved = try #require(WorkspaceFileWatchSupport.resolveLocalGitDirs(for: featSubdir.path))
        let canonicalWorktree = WorkspaceFileWatchSupport.canonicalPath(featWorktree.path)
        let canonicalMainGit = WorkspaceFileWatchSupport.canonicalPath(mainGitDir.path)
        let canonicalFeatGit = WorkspaceFileWatchSupport.canonicalPath(featGitDir.path)

        #expect(resolved.canonicalRepoRoot == canonicalWorktree)
        #expect(resolved.canonicalGitDir == canonicalFeatGit)
        #expect(resolved.canonicalCommonDir == canonicalMainGit)
        #expect(resolved.extraWatchPaths(beyond: canonicalWorktree) == [canonicalMainGit])

        // Our own worktree index is relevant; sibling worktree index is ignored.
        #expect(WorkspaceFileWatchSupport.classify(
            path: "\(canonicalFeatGit)/index",
            watchedRoot: featWorktree.path,
            canonicalWatchedRoot: canonicalWorktree,
            gitDirs: resolved
        ) == .gitIndexOrStatus)
        #expect(WorkspaceFileWatchSupport.classify(
            path: "\(canonicalMainGit)/worktrees/other/index",
            watchedRoot: featWorktree.path,
            canonicalWatchedRoot: canonicalWorktree,
            gitDirs: resolved
        ) == .ignored)
        #expect(WorkspaceFileWatchSupport.classify(
            path: "\(canonicalMainGit)/refs/heads/main",
            watchedRoot: featWorktree.path,
            canonicalWatchedRoot: canonicalWorktree,
            gitDirs: resolved
        ) == .gitHistoryOrRefs)
    }

    @Test
    func testWatchedSubdirectoryChangeReconcilesExpandedAndRefreshesCollapsedOnReExpand() async throws {
        let rootURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("cmux-watch-explorer-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: rootURL) }

        let srcURL = rootURL.appendingPathComponent("src", isDirectory: true)
        let collapsedURL = rootURL.appendingPathComponent("collapsed", isDirectory: true)
        try FileManager.default.createDirectory(at: srcURL, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: collapsedURL, withIntermediateDirectories: true)
        try "initial".write(to: srcURL.appendingPathComponent("A.swift"), atomically: true, encoding: .utf8)
        try "initial".write(to: collapsedURL.appendingPathComponent("B.swift"), atomically: true, encoding: .utf8)

        let store = FileExplorerStore()
        store.setAutoRefreshActive(false)
        store.setProviderForTesting(LocalFileExplorerProvider(), reloadIfAvailable: false)
        store.setRootPath(rootURL.path)

        try await waitFor("root loaded") { store.rootNodes.count == 2 }
        let srcNode = try #require(store.node(forPath: srcURL.path))
        let collapsedNode = try #require(store.node(forPath: collapsedURL.path))

        store.expand(node: srcNode)
        store.expand(node: collapsedNode)
        try await waitFor("subdirectories loaded") {
            srcNode.children?.count == 1 && collapsedNode.children?.count == 1
        }
        store.collapse(node: collapsedNode)

        let newSrcFile = srcURL.appendingPathComponent("Added.swift")
        let newCollapsedFile = collapsedURL.appendingPathComponent("HiddenAdded.swift")
        try "new".write(to: newSrcFile, atomically: true, encoding: .utf8)
        try "new".write(to: newCollapsedFile, atomically: true, encoding: .utf8)

        let canonicalNewSrc = WorkspaceFileWatchSupport.canonicalPath(newSrcFile.path)
        let canonicalNewCollapsed = WorkspaceFileWatchSupport.canonicalPath(newCollapsedFile.path)
        store.handleWatchedFilesystemChange(
            RecursivePathChange(paths: [canonicalNewSrc, canonicalNewCollapsed], requiresFullRescan: false)
        )

        try await waitFor("expanded subdirectory updated") {
            srcNode.children?.map(\.name) == ["A.swift", "Added.swift"]
        }
        // Collapsed directory was not listed while collapsed.
        #expect(collapsedNode.children?.map(\.name) == ["B.swift"])

        // Re-expanding silently reconciles cached children so the new file appears.
        store.expand(node: collapsedNode)
        try await waitFor("re-expanded directory reconciled") {
            collapsedNode.children?.map(\.name) == ["B.swift", "HiddenAdded.swift"]
        }
    }

    @Test
    func testGitSourceControlStoreWatchedChangeUpdatesSummaryWhenActive() async throws {
        let repoURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("cmux-watch-git-store-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: repoURL) }
        try FileManager.default.createDirectory(at: repoURL, withIntermediateDirectories: true)

        func runGit(_ args: [String]) throws {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
            process.arguments = args
            process.currentDirectoryURL = repoURL
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            try process.run()
            process.waitUntilExit()
            #expect(process.terminationStatus == 0)
        }

        let trackedFile = repoURL.appendingPathComponent("hello.txt")
        try "v1\n".write(to: trackedFile, atomically: true, encoding: .utf8)
        try runGit(["init"])
        try runGit(["config", "user.email", "test@example.com"])
        try runGit(["config", "user.name", "Test User"])
        try runGit(["add", "hello.txt"])
        try runGit(["commit", "-m", "initial"])

        let store = GitSourceControlStore()
        store.updateDirectory(repoURL.path, loadGraph: false, force: true)
        try await waitFor("initial clean summary") {
            store.summary != nil && store.summary?.totalChangeCount == 0
        }

        try "v2\n".write(to: trackedFile, atomically: true, encoding: .utf8)
        let canonicalTracked = WorkspaceFileWatchSupport.canonicalPath(trackedFile.path)

        // Inactive store ignores watched events.
        store.setAutoRefreshActive(false)
        store.handleWatchedFilesystemChange(
            RecursivePathChange(paths: [canonicalTracked], requiresFullRescan: false)
        )
        #expect(store.summary?.totalChangeCount == 0)

        // Active store refreshes summary on watched worktree change.
        store.setAutoRefreshActive(true)
        store.handleWatchedFilesystemChange(
            RecursivePathChange(paths: [canonicalTracked], requiresFullRescan: false)
        )
        try await waitFor("summary refreshed with modified file") {
            store.summary?.unstagedChanges.contains(where: { $0.path == "hello.txt" }) == true
        }
        store.setAutoRefreshActive(false)
    }
}

@MainActor
@Suite(.serialized)
struct FileSearchControllerTests {
    private struct WaitTimeout: Error {}

    @Test(.enabled(if: FileSearchControllerTests.hasRipgrep(), "ripgrep is required for file search behavior tests"))
    func testSearchIncludesDotfilesWithoutSearchingGitInternals() async throws {
        let rootURL = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: rootURL) }
        try FileManager.default.createDirectory(at: rootURL, withIntermediateDirectories: true)
        try "visible needle\n".write(
            to: rootURL.appendingPathComponent("visible.txt"),
            atomically: true,
            encoding: .utf8
        )
        try "hidden needle\n".write(
            to: rootURL.appendingPathComponent(".env"),
            atomically: true,
            encoding: .utf8
        )
        let gitURL = rootURL.appendingPathComponent(".git", isDirectory: true)
        try FileManager.default.createDirectory(at: gitURL, withIntermediateDirectories: true)
        try "git needle\n".write(
            to: gitURL.appendingPathComponent("config"),
            atomically: true,
            encoding: .utf8
        )
        for generatedDirectoryName in ["node_modules", "dist", "build", "DerivedData"] {
            let generatedURL = rootURL.appendingPathComponent(generatedDirectoryName, isDirectory: true)
            try FileManager.default.createDirectory(at: generatedURL, withIntermediateDirectories: true)
            try "generated needle\n".write(
                to: generatedURL.appendingPathComponent("generated.txt"),
                atomically: true,
                encoding: .utf8
            )
        }

        let controller = FileSearchController()
        var snapshots: [FileSearchSnapshot] = []
        controller.onSnapshotChanged = { snapshots.append($0) }

        controller.search(query: "needle", rootPath: rootURL.path, isLocal: true)
        let finalSnapshot = try await waitForSettledSearchSnapshot { snapshots.last }

        #expect(finalSnapshot.status == .matches)
        #expect(finalSnapshot.results.contains { $0.relativePath == "visible.txt" })
        #expect(finalSnapshot.results.contains { $0.relativePath == ".env" })
        #expect(!finalSnapshot.results.contains { $0.relativePath.hasPrefix(".git/") })
        #expect(!finalSnapshot.results.contains { $0.relativePath.hasPrefix("node_modules/") })
        #expect(!finalSnapshot.results.contains { $0.relativePath.hasPrefix("dist/") })
        #expect(!finalSnapshot.results.contains { $0.relativePath.hasPrefix("build/") })
        #expect(!finalSnapshot.results.contains { $0.relativePath.hasPrefix("DerivedData/") })
    }

    @Test(.enabled(if: FileSearchControllerTests.hasRipgrep(), "ripgrep is required for file search behavior tests"))
    func testSearchPublishesAllMatchingFilesInFolder() async throws {
        let rootURL = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: rootURL) }
        try FileManager.default.createDirectory(at: rootURL, withIntermediateDirectories: true)
        let nestedURL = rootURL.appendingPathComponent("Nested", isDirectory: true)
        try FileManager.default.createDirectory(at: nestedURL, withIntermediateDirectories: true)

        let matchingFiles = [
            "Alpha.swift",
            "Beta.swift",
            "Nested/Gamma.swift",
        ]
        for relativePath in matchingFiles {
            try "issue3817Token \(relativePath)\n".write(
                to: rootURL.appendingPathComponent(relativePath),
                atomically: true,
                encoding: .utf8
            )
        }
        try "no matching content\n".write(
            to: rootURL.appendingPathComponent("Other.swift"),
            atomically: true,
            encoding: .utf8
        )

        let controller = FileSearchController()
        var snapshots: [FileSearchSnapshot] = []
        controller.onSnapshotChanged = { snapshots.append($0) }

        controller.search(query: "issue3817Token", rootPath: rootURL.path, isLocal: true)
        let finalSnapshot = try await waitForSettledSearchSnapshot { snapshots.last }

        #expect(finalSnapshot.status == .matches)
        #expect(Set(finalSnapshot.results.map(\.relativePath)) == Set(matchingFiles))
        #expect(finalSnapshot.results.count == matchingFiles.count)
    }

    @Test(.enabled(if: FileSearchControllerTests.hasRipgrep(), "ripgrep is required for file search behavior tests"))
    func testSearchMatchesPrecomposedNonASCIIQueries() async throws {
        let rootURL = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: rootURL) }
        try FileManager.default.createDirectory(at: rootURL, withIntermediateDirectories: true)
        try "오늘 할 일\nCafé notes\n".write(
            to: rootURL.appendingPathComponent("notes.md"),
            atomically: true,
            encoding: .utf8
        )

        for query in ["오늘", "Café"] {
            #expect(query == query.precomposedStringWithCanonicalMapping)
            let controller = FileSearchController()
            var snapshots: [FileSearchSnapshot] = []
            controller.onSnapshotChanged = { snapshots.append($0) }

            controller.search(query: query, rootPath: rootURL.path, isLocal: true)
            let finalSnapshot = try await waitForSettledSearchSnapshot { snapshots.last }

            #expect(finalSnapshot.status == .matches, "query: \(query)")
            #expect(finalSnapshot.results.map(\.relativePath) == ["notes.md"], "query: \(query)")
        }
    }

    @Test(.enabled(if: FileSearchControllerTests.hasRipgrep(), "ripgrep is required for file search behavior tests"))
    func testSearchLimitsHighVolumeResultsWithoutWaitingForRipgrepExit() async throws {
        let rootURL = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: rootURL) }
        try FileManager.default.createDirectory(at: rootURL, withIntermediateDirectories: true)

        for index in 0..<650 {
            try "needle \(index)\n".write(
                to: rootURL.appendingPathComponent(String(format: "match-%04d.txt", index)),
                atomically: true,
                encoding: .utf8
            )
        }

        let controller = FileSearchController()
        var snapshots: [FileSearchSnapshot] = []
        controller.onSnapshotChanged = { snapshots.append($0) }

        controller.search(query: "needle", rootPath: rootURL.path, isLocal: true)
        let finalSnapshot = try await waitForSettledSearchSnapshot { snapshots.last }

        #expect(finalSnapshot.status == .limited(500))
        #expect(finalSnapshot.results.count == 500)
    }

    @Test(.enabled(if: FileSearchControllerTests.hasRipgrep(), "ripgrep is required for file search behavior tests"))
    func testSearchRefreshesWhenContentRevisionChanges() async throws {
        let rootURL = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: rootURL) }
        try FileManager.default.createDirectory(at: rootURL, withIntermediateDirectories: true)

        let controller = FileSearchController()
        var snapshots: [FileSearchSnapshot] = []
        controller.onSnapshotChanged = { snapshots.append($0) }

        controller.search(query: "needle", rootPath: rootURL.path, isLocal: true, contentRevision: 1)
        let emptySnapshot = try await waitForSettledSearchSnapshot { snapshots.last }
        #expect(emptySnapshot.status == .noMatches)

        try "fresh needle\n".write(
            to: rootURL.appendingPathComponent("fresh.txt"),
            atomically: true,
            encoding: .utf8
        )

        controller.search(query: "needle", rootPath: rootURL.path, isLocal: true, contentRevision: 2)
        let refreshedSnapshot = try await waitForSettledSearchSnapshot { snapshots.last }

        #expect(refreshedSnapshot.status == .matches)
        #expect(refreshedSnapshot.results.map(\.relativePath) == ["fresh.txt"])
    }

    @Test(.enabled(if: FileSearchControllerTests.hasRipgrep(), "ripgrep is required for file search behavior tests"))
    func testSearchRefreshesSameRequestAfterFileContentsChange() async throws {
        let rootURL = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: rootURL) }
        try FileManager.default.createDirectory(at: rootURL, withIntermediateDirectories: true)

        let fileURL = rootURL.appendingPathComponent("editable.txt")
        try "old text\n".write(to: fileURL, atomically: true, encoding: .utf8)

        let controller = FileSearchController()
        var snapshots: [FileSearchSnapshot] = []
        controller.onSnapshotChanged = { snapshots.append($0) }

        controller.search(query: "needle", rootPath: rootURL.path, isLocal: true, contentRevision: 1)
        let emptySnapshot = try await waitForSettledSearchSnapshot { snapshots.last }
        #expect(emptySnapshot.status == .noMatches)

        try "fresh needle\n".write(to: fileURL, atomically: true, encoding: .utf8)

        controller.search(query: "needle", rootPath: rootURL.path, isLocal: true, contentRevision: 1)
        let refreshedSnapshot = try await waitForSettledSearchSnapshot { snapshots.last }

        #expect(refreshedSnapshot.status == .matches)
        #expect(refreshedSnapshot.results.map(\.relativePath) == ["editable.txt"])
    }

    @Test
    func testTypingBurstDebouncesFindSearches() async throws {
        let store = FileExplorerStore()
        let state = FileExplorerState()
        let searchController = SpyFileSearchController()
        let coordinator = FileExplorerPanelView.Coordinator(
            store: store,
            state: state,
            onOpenFilePreview: { _ in }
        )
        let container = FileExplorerContainerView(
            coordinator: coordinator,
            presentation: .find,
            searchController: searchController
        )
        store.provider = MockFileExplorerProvider(homePath: "/tmp")
        store.setRootPath("/tmp/cmux-find-debounce-test")
        container.updateHeader(store: store)
        container.updatePresentation(.find)

        let searchField = try #require(Self.findSearchField(in: container))
        searchController.searchRequests.removeAll()

        for query in ["p", "pr", "pri", "priv", "priva", "privat", "private"] {
            searchField.stringValue = query
            container.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: searchField))
        }

        // Wait on the real completion signal (the debounce firing and issuing its one
        // search) instead of sleeping for the debounce window. The seven synchronous
        // keystrokes feed a single Combine `.debounce`, so it emits exactly once; this
        // returns the instant that single search lands.
        try await waitForSearchRequestCount(1, in: searchController)

        #expect(
            searchController.searchRequests.count <= 1,
            "A burst of typing should coalesce into one ripgrep search per debounce window."
        )
        #expect(searchController.searchRequests.last?.query == "private")
    }

    @Test
    func testSearchFieldReturnCommitsWhenOpenSelectionShortcutsAreUnbound() throws {
        try withIsolatedShortcutSettings {
            let store = FileExplorerStore()
            let state = FileExplorerState()
            let searchController = SpyFileSearchController()
            var openedPaths: [String] = []
            let coordinator = FileExplorerPanelView.Coordinator(
                store: store,
                state: state,
                onOpenFilePreview: { path in
                    openedPaths.append(path)
                }
            )
            let container = FileExplorerContainerView(
                coordinator: coordinator,
                presentation: .find,
                searchController: searchController
            )
            store.provider = MockFileExplorerProvider(homePath: "/tmp")
            store.setRootPath("/tmp/cmux-find-return-fallback-test")
            container.updateHeader(store: store)
            container.updatePresentation(.find)

            KeyboardShortcutSettings.setShortcut(.unbound, for: .fileExplorerOpenSelection)
            KeyboardShortcutSettings.setShortcut(.unbound, for: .fileExplorerOpenSelectionFinderAlias)

            let searchField = try #require(Self.findSearchField(in: container))
            let result = Self.searchResult(relativePath: "selected.txt")
            searchController.publish(FileSearchSnapshot(
                query: "needle",
                results: [result],
                status: .matches,
                isSearching: false
            ))

            let handled = container.control(
                searchField,
                textView: NSTextView(),
                doCommandBy: #selector(NSResponder.insertNewline(_:))
            )

            #expect(handled)
            #expect(openedPaths == [result.path])
        }
    }

    @Test
    func testContentRevisionChangeDoesNotRestartActiveFindSearch() async throws {
        let store = FileExplorerStore()
        let state = FileExplorerState()
        let searchController = SpyFileSearchController()
        let coordinator = FileExplorerPanelView.Coordinator(
            store: store,
            state: state,
            onOpenFilePreview: { _ in }
        )
        let container = FileExplorerContainerView(
            coordinator: coordinator,
            presentation: .find,
            searchController: searchController
        )
        store.provider = MockFileExplorerProvider(homePath: "/tmp")
        store.setRootPath("/tmp/cmux-find-content-revision-test")
        container.updateHeader(store: store)
        container.updatePresentation(.find)

        let searchField = try #require(Self.findSearchField(in: container))
        searchField.stringValue = "needle"
        container.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: searchField))

        try await waitForSearchRequestCount(1, in: searchController)
        #expect(searchController.searchRequests.count == 1)

        searchController.publish(FileSearchSnapshot(
            query: "needle",
            results: [Self.searchResult(relativePath: "first.txt")],
            status: .searching,
            isSearching: true
        ))
        let originalRequestCount = searchController.searchRequests.count

        store.reload()
        container.updateHeader(store: store)
        container.updatePresentation(.find)

        #expect(
            searchController.searchRequests.count == originalRequestCount,
            "A content revision while a search is active should not cancel and restart the result stream."
        )

        searchController.publish(FileSearchSnapshot(
            query: "needle",
            results: [Self.searchResult(relativePath: "first.txt")],
            status: .matches,
            isSearching: false
        ))

        #expect(searchController.searchRequests.count == originalRequestCount + 1)
        #expect(searchController.searchRequests.last?.contentRevision == store.contentRevision)
    }

    @Test
    func testRedundantVisibilityAndPresentationPassesDoNotInvalidateLayout() {
        // Regression for #4931: redundant updateNSView passes must not invalidate layout,
        // or the unconditional KVO/isHidden writes re-enter the SwiftUI graph and hang.
        let store = FileExplorerStore()
        let state = FileExplorerState()
        let searchController = SpyFileSearchController()
        let coordinator = FileExplorerPanelView.Coordinator(
            store: store,
            state: state,
            onOpenFilePreview: { _ in }
        )
        let container = FileExplorerContainerView(
            coordinator: coordinator,
            presentation: .find,
            searchController: searchController
        )
        store.provider = MockFileExplorerProvider(homePath: "/tmp")
        store.setRootPath("/tmp/cmux-find-idempotent-layout-test")
        container.updateHeader(store: store)
        container.updatePresentation(.find)

        // updateVisibility runs on every store/content update and is unguarded; a second
        // identical pass must not invalidate layout.
        container.updateVisibility(hasContent: true, isLoading: false, statusMessage: nil)
        // This container is windowless and never runs a layout pass, so the real invalidations
        // above leave layout pending and `needsLayout = false` does not take effect. Run the
        // pending pass first so each probe below measures only new invalidations.
        container.layoutSubtreeIfNeeded()
        container.needsLayout = false
        container.updateVisibility(hasContent: true, isLoading: false, statusMessage: nil)
        #expect(
            !container.needsLayout,
            "A redundant updateVisibility pass must not invalidate layout; otherwise updateNSView re-enters the SwiftUI graph and loops (#4931)."
        )

        // The guard-else in updatePresentation(.find) re-runs updateSearchLayout on every
        // redundant pass (the Cmd+Shift+F re-entry path); it must be a no-op too.
        container.layoutSubtreeIfNeeded()
        container.needsLayout = false
        container.updatePresentation(.find)
        #expect(
            !container.needsLayout,
            "A redundant updatePresentation(.find) pass must not invalidate layout (#4931)."
        )

        // Positive control: a genuine visibility change must still invalidate layout, so
        // the no-op assertions above are meaningful rather than vacuous.
        container.layoutSubtreeIfNeeded()
        container.needsLayout = false
        container.updateVisibility(hasContent: false, isLoading: false, statusMessage: nil)
        #expect(
            container.needsLayout,
            "A genuine visibility change must still invalidate layout."
        )
    }

    @Test
    func testRipgrepResolverPrefersConfiguredBinaryPath() {
        let configuredPath = "/nix/store/custom-ripgrep/bin/rg"
        let fallbackPath = "/usr/local/bin/rg"

        let executable = RipgrepExecutableResolver.resolve(
            configuredPath: configuredPath,
            environment: ["PATH": ""],
            userName: "nixuser",
            homeDirectory: "/Users/nixuser",
            isExecutable: { $0 == configuredPath || $0 == fallbackPath }
        )

        #expect(executable?.url.path == configuredPath)
    }

    @Test
    func testRipgrepResolverExpandsTildeConfiguredBinaryPath() {
        let configuredPath = "~/.nix-profile/bin/rg"
        let expandedPath = "/Users/nixuser/.nix-profile/bin/rg"

        let executable = RipgrepExecutableResolver.resolve(
            configuredPath: configuredPath,
            environment: ["PATH": ""],
            userName: "nixuser",
            homeDirectory: "/Users/nixuser",
            isExecutable: { $0 == expandedPath }
        )

        #expect(executable?.url.path == expandedPath)
    }

    @Test
    func testRipgrepResolverChecksNixProfilePathsBeforePATHFallback() {
        let nixProfilePath = "/etc/profiles/per-user/nixuser/bin/rg"
        let pathFallback = "/tmp/bin/rg"

        let executable = RipgrepExecutableResolver.resolve(
            configuredPath: nil,
            environment: ["PATH": "/tmp/bin"],
            userName: "nixuser",
            homeDirectory: "/Users/nixuser",
            isExecutable: { $0 == nixProfilePath || $0 == pathFallback }
        )

        #expect(executable?.url.path == nixProfilePath)
    }

    @Test
    func testRipgrepResolverChecksHomeManagerProfilePathsBeforePATHFallback() {
        let homeManagerProfilePath = "/Users/nixuser/.nix-profile/bin/rg"
        let pathFallback = "/tmp/bin/rg"

        let executable = RipgrepExecutableResolver.resolve(
            configuredPath: nil,
            environment: ["PATH": "/tmp/bin"],
            userName: "nixuser",
            homeDirectory: "/Users/nixuser",
            isExecutable: { $0 == homeManagerProfilePath || $0 == pathFallback }
        )

        #expect(executable?.url.path == homeManagerProfilePath)
    }

    @Test
    func testRipgrepResolverChecksNixPerUserProfilePathBeforePATHFallback() {
        let perUserProfilePath = "/nix/var/nix/profiles/per-user/nixuser/profile/bin/rg"
        let pathFallback = "/tmp/bin/rg"

        let executable = RipgrepExecutableResolver.resolve(
            configuredPath: nil,
            environment: ["PATH": "/tmp/bin"],
            userName: "nixuser",
            homeDirectory: "/Users/nixuser",
            isExecutable: { $0 == perUserProfilePath || $0 == pathFallback }
        )

        #expect(executable?.url.path == perUserProfilePath)
    }

    @Test
    func testRipgrepResolverRejectsNonExecutableConfiguredBinaryPath() {
        let configuredPath = "/nix/store/missing-ripgrep/bin/rg"
        let fallbackPath = "/usr/local/bin/rg"

        let resolution = RipgrepExecutableResolver.resolution(
            configuredPath: configuredPath,
            environment: ["PATH": ""],
            userName: "nixuser",
            homeDirectory: "/Users/nixuser",
            isExecutable: { $0 == fallbackPath }
        )

        #expect(resolution == .configuredPathNotExecutable(configuredPath))
        #expect(RipgrepExecutableResolver.resolve(
            configuredPath: configuredPath,
            environment: ["PATH": ""],
            userName: "nixuser",
            homeDirectory: "/Users/nixuser",
            isExecutable: { $0 == fallbackPath }
        ) == nil)
    }

    @Test
    func testConfiguredRipgrepPathErrorMessageSubstitutesPath() {
        let configuredPath = "/nix/store/missing-ripgrep/bin/rg"

        let message = FileExplorerSearchMessages.configuredRipgrepPathNotExecutable(configuredPath)

        #expect(message.contains(configuredPath))
        #expect(!(message.contains("%@")))
    }

    private static func searchResult(relativePath: String) -> FileSearchResult {
        FileSearchResult(
            path: "/tmp/cmux-find-content-revision-test/\(relativePath)",
            relativePath: relativePath,
            lineNumber: 1,
            columnNumber: 1,
            preview: "needle"
        )
    }

    private func withIsolatedShortcutSettings(_ body: () throws -> Void) rethrows {
        let originalSettingsFileStore = KeyboardShortcutSettings.installIsolatedTestFileStore(
            prefix: "cmux-file-explorer-store"
        )
        KeyboardShortcutSettings.resetAll()
        defer {
            KeyboardShortcutSettings.resetAll()
            KeyboardShortcutSettings.settingsFileStore = originalSettingsFileStore
        }

        try body()
    }

    private func waitForSearchRequestCount(
        _ expectedCount: Int,
        in searchController: SpyFileSearchController,
        timeout: TimeInterval = 1,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if searchController.searchRequests.count >= expectedCount {
                return
            }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        Issue.record("Timed out waiting for \(expectedCount) file search requests")
        throw WaitTimeout()
    }

    private func waitForSettledSearchSnapshot(
        timeout: TimeInterval = 5,
        _ snapshot: @MainActor @escaping () -> FileSearchSnapshot?
    ) async throws -> FileSearchSnapshot {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if let current = snapshot(), !current.isSearching {
                return current
            }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        Issue.record("Timed out waiting for file search to finish")
        throw WaitTimeout()
    }

    private nonisolated static func hasRipgrep() -> Bool {
        RipgrepExecutableResolver.resolve(configuredPath: nil) != nil
    }

    private static func findSearchField(in root: NSView) -> NSSearchField? {
        if let field = root as? NSSearchField,
           field.accessibilityIdentifier() == "FileExplorerSearchField" {
            return field
        }
        for subview in root.subviews {
            if let field = findSearchField(in: subview) {
                return field
            }
        }
        return nil
    }

    private final class SpyFileSearchController: FileSearchControlling {
        struct SearchRequest: Equatable {
            let query: String
            let rootPath: String
            let isLocal: Bool
            let contentRevision: Int
        }

        var onSnapshotChanged: ((FileSearchSnapshot) -> Void)?
        var searchRequests: [SearchRequest] = []
        var cancelCount = 0

        func search(query rawQuery: String, rootPath: String, isLocal: Bool, contentRevision: Int) {
            searchRequests.append(SearchRequest(
                query: rawQuery,
                rootPath: rootPath,
                isLocal: isLocal,
                contentRevision: contentRevision
            ))
        }

        func publish(_ snapshot: FileSearchSnapshot) {
            onSnapshotChanged?(snapshot)
        }

        func cancel(clear: Bool) {
            cancelCount += 1
        }
    }
}
