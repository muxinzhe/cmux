import Foundation

enum GitCommandError: LocalizedError, Sendable {
    case notARepository
    case commandFailed(arguments: [String], message: String)
    case emptyCommitMessage

    var errorDescription: String? {
        switch self {
        case .notARepository:
            return "Current directory is not a Git repository."
        case .commandFailed(_, let message):
            let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? "Git command failed." : trimmed
        case .emptyCommitMessage:
            return "Please enter a commit message."
        }
    }
}

struct GitCommandOutput: Sendable {
    let stdout: String
    let stderr: String
    let exitCode: Int32
}

enum GitExecutionTarget: Equatable, Sendable {
    case local(directory: String)
    case ssh(directory: String, connection: SSHFileExplorerConnection)

    var directory: String {
        switch self {
        case .local(let dir): return dir
        case .ssh(let dir, _): return dir
        }
    }

    var sshConnection: SSHFileExplorerConnection? {
        switch self {
        case .local: return nil
        case .ssh(_, let connection): return connection
        }
    }

    var isRemote: Bool {
        sshConnection != nil
    }
}

struct GitCommandService: Sendable {
    private let gitExecutableURL: URL
    private let sshExecutableURL: URL
    let sshConnection: SSHFileExplorerConnection?

    init(
        gitExecutableURL: URL = URL(fileURLWithPath: "/usr/bin/git"),
        sshExecutableURL: URL = URL(fileURLWithPath: "/usr/bin/ssh"),
        sshConnection: SSHFileExplorerConnection? = nil
    ) {
        self.gitExecutableURL = gitExecutableURL
        self.sshExecutableURL = sshExecutableURL
        self.sshConnection = sshConnection
    }

    private static let processQueue = DispatchQueue(
        label: "com.cmux.gitCommandService.process",
        qos: .userInitiated,
        attributes: .concurrent
    )

    private static func shellSingleQuote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    // MARK: - Low-level Runner (100% non-blocking, supports Local & SSH)

    func run(
        in directory: String,
        arguments: [String],
        readOnly: Bool = true
    ) async throws -> GitCommandOutput {
        // Disable git's octal escaping of non-ASCII (e.g. CJK) paths so every
        // subcommand (status, show --numstat/--name-status, diff) emits raw UTF-8 paths.
        let effectiveArguments = ["-c", "core.quotepath=false"] + arguments

        if let sshConnection {
            let envPrefix = readOnly
                ? "env GIT_OPTIONAL_LOCKS=0 GIT_TERMINAL_PROMPT=0 LC_ALL=C"
                : "env GIT_TERMINAL_PROMPT=0 LC_ALL=C"
            let quotedArgs = effectiveArguments.map(Self.shellSingleQuote).joined(separator: " ")
            let remoteCommand = "cd \(Self.shellSingleQuote(directory)) && \(envPrefix) git \(quotedArgs)"
            return try await runRemoteShell(
                connection: sshConnection,
                command: remoteCommand,
                readOnly: readOnly
            )
        }

        return try await runProcess(
            executableURL: gitExecutableURL,
            arguments: effectiveArguments,
            currentDirectoryURL: URL(fileURLWithPath: directory),
            readOnly: readOnly,
            timeoutSeconds: readOnly ? 20 : 120
        )
    }

    private func runRemoteShell(
        connection: SSHFileExplorerConnection,
        command: String,
        readOnly: Bool
    ) async throws -> GitCommandOutput {
        let sshArgs = ProcessSSHFileExplorerTransport.sshArguments(
            connection: connection,
            command: command
        )
        return try await runProcess(
            executableURL: sshExecutableURL,
            arguments: sshArgs,
            currentDirectoryURL: nil,
            readOnly: readOnly,
            timeoutSeconds: readOnly ? 30 : 120
        )
    }

    private func runProcess(
        executableURL: URL,
        arguments: [String],
        currentDirectoryURL: URL?,
        readOnly: Bool,
        timeoutSeconds: TimeInterval
    ) async throws -> GitCommandOutput {
        let processHolder = ProcessCancelBox()

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                Self.processQueue.async {
                    let process = Process()
                    process.executableURL = executableURL
                    process.arguments = arguments
                    if let currentDirectoryURL {
                        process.currentDirectoryURL = currentDirectoryURL
                    }

                    var env = ProcessInfo.processInfo.environment
                    if readOnly {
                        env["GIT_OPTIONAL_LOCKS"] = "0"
                    }
                    env["GIT_TERMINAL_PROMPT"] = "0"
                    env["LC_ALL"] = "C"
                    process.environment = env

                    let outPipe = Pipe()
                    let errPipe = Pipe()
                    process.standardOutput = outPipe
                    process.standardError = errPipe
                    process.standardInput = FileHandle.nullDevice

                    let state = PipeCollectorState()
                    let finishOnce = ContinuationGate(continuation: continuation)

                    let outHandle = outPipe.fileHandleForReading
                    let errHandle = errPipe.fileHandleForReading

                    outHandle.readabilityHandler = { handle in
                        let chunk = handle.availableData
                        if chunk.isEmpty {
                            handle.readabilityHandler = nil
                        } else {
                            state.appendStdout(chunk)
                        }
                    }

                    errHandle.readabilityHandler = { handle in
                        let chunk = handle.availableData
                        if chunk.isEmpty {
                            handle.readabilityHandler = nil
                        } else {
                            state.appendStderr(chunk)
                        }
                    }

                    let timeoutWork = DispatchWorkItem { [weak process] in
                        guard let process, process.isRunning else { return }
                        process.terminate()
                    }

                    process.terminationHandler = { terminated in
                        timeoutWork.cancel()
                        outHandle.readabilityHandler = nil
                        errHandle.readabilityHandler = nil

                        // Drain any trailing bytes still sitting in the pipe buffer after exit.
                        if let remainingOut = try? outHandle.readToEnd(), !remainingOut.isEmpty {
                            state.appendStdout(remainingOut)
                        }
                        if let remainingErr = try? errHandle.readToEnd(), !remainingErr.isEmpty {
                            state.appendStderr(remainingErr)
                        }
                        try? outHandle.close()
                        try? errHandle.close()

                        let (outData, errData) = state.snapshot()
                        finishOnce.resume(returning: GitCommandOutput(
                            stdout: String(data: outData, encoding: .utf8) ?? "",
                            stderr: String(data: errData, encoding: .utf8) ?? "",
                            exitCode: terminated.terminationStatus
                        ))
                    }

                    do {
                        try process.run()
                        // Close parent's write ends immediately so EOF arrives cleanly on child exit.
                        try? outPipe.fileHandleForWriting.close()
                        try? errPipe.fileHandleForWriting.close()

                        processHolder.set(process)
                        if Task.isCancelled {
                            process.terminate()
                        } else {
                            Self.processQueue.asyncAfter(deadline: .now() + timeoutSeconds, execute: timeoutWork)
                        }
                    } catch {
                        timeoutWork.cancel()
                        outHandle.readabilityHandler = nil
                        errHandle.readabilityHandler = nil
                        try? outHandle.close()
                        try? errHandle.close()
                        try? outPipe.fileHandleForWriting.close()
                        try? errPipe.fileHandleForWriting.close()
                        finishOnce.resume(throwing: error)
                    }
                }
            }
        } onCancel: {
            processHolder.terminateIfRunning()
        }
    }

    private func runChecked(
        in directory: String,
        arguments: [String],
        readOnly: Bool = false
    ) async throws -> String {
        let result = try await run(in: directory, arguments: arguments, readOnly: readOnly)
        guard result.exitCode == 0 else {
            let msg = result.stderr.isEmpty ? result.stdout : result.stderr
            throw GitCommandError.commandFailed(arguments: arguments, message: msg)
        }
        return result.stdout
    }

    // MARK: - Repository Discovery & Summary

    func resolveRepoRoot(for directory: String) async -> String? {
        guard !directory.isEmpty else { return nil }
        if sshConnection == nil {
            guard FileManager.default.fileExists(atPath: directory) else { return nil }
        }
        guard let output = try? await run(
            in: directory,
            arguments: ["rev-parse", "--show-toplevel"],
            readOnly: true
        ), output.exitCode == 0 else {
            return nil
        }
        let root = output.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        return root.isEmpty ? nil : root
    }

    func initRepository(in directory: String) async throws {
        _ = try await runChecked(in: directory, arguments: ["init"], readOnly: false)
    }

    func loadRepoSummary(for directory: String) async -> GitRepoSummary? {
        guard let repoRoot = await resolveRepoRoot(for: directory) else {
            return nil
        }

        async let statusTask = try? run(
            in: repoRoot,
            arguments: ["status", "--porcelain=v1", "-z", "-b", "--untracked-files=normal"],
            readOnly: true
        )
        async let branchesTask = try? run(
            in: repoRoot,
            arguments: [
                "for-each-ref",
                "--sort=-committerdate",
                "--format=%(refname)\t%(HEAD)\t%(upstream:short)",
                "refs/heads",
                "refs/remotes"
            ],
            readOnly: true
        )
        async let stashTask = try? run(
            in: repoRoot,
            arguments: ["stash", "list", "--max-count=30", "--format=%gd\t%cr\t%gs"],
            readOnly: true
        )

        let remoteConn = sshConnection
        async let submoduleTask: GitCommandOutput? = {
            if let remoteConn {
                let cmd = "cd \(Self.shellSingleQuote(repoRoot)) && test -f .gitmodules && env GIT_OPTIONAL_LOCKS=0 GIT_TERMINAL_PROMPT=0 LC_ALL=C git submodule status"
                return try? await runRemoteShell(connection: remoteConn, command: cmd, readOnly: true)
            }
            let hasGitmodules = FileManager.default.fileExists(
                atPath: (repoRoot as NSString).appendingPathComponent(".gitmodules")
            )
            return hasGitmodules
                ? (try? await run(in: repoRoot, arguments: ["submodule", "status"], readOnly: true))
                : nil
        }()

        let statusOutput = await statusTask
        let branchesOutput = await branchesTask
        let stashOutput = await stashTask
        let submoduleOutput = await submoduleTask

        let statusRaw = statusOutput?.stdout ?? ""
        var fallbackShortHead: String?
        if statusRaw.hasPrefix("## HEAD (no branch)") {
            if let headOut = try? await run(in: repoRoot, arguments: ["rev-parse", "--short", "HEAD"], readOnly: true),
               headOut.exitCode == 0 {
                fallbackShortHead = headOut.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }

        let branchesRaw = branchesOutput?.stdout ?? ""
        let stashesRaw = stashOutput?.stdout ?? ""
        let submodulesRaw = submoduleOutput?.stdout ?? ""

        return await Task.detached(priority: .userInitiated) {
            let parsedStatus = Self.parsePorcelainStatus(statusRaw, fallbackShortHead: fallbackShortHead)
            let (localBranches, remoteBranches) = Self.parseAllBranches(branchesRaw)
            let stashes = Self.parseStashes(stashesRaw)
            let submodules = Self.parseSubmodules(submodulesRaw)
            let repoName = (repoRoot as NSString).lastPathComponent

            return GitRepoSummary(
                repoRoot: repoRoot,
                repoName: repoName,
                branchName: parsedStatus.branchName,
                isDetachedHead: parsedStatus.isDetachedHead,
                upstream: parsedStatus.upstream,
                ahead: parsedStatus.ahead,
                behind: parsedStatus.behind,
                localBranches: localBranches,
                remoteBranches: remoteBranches,
                stashes: stashes,
                submodules: submodules,
                mergeConflicts: parsedStatus.mergeConflicts,
                stagedChanges: parsedStatus.stagedChanges,
                unstagedChanges: parsedStatus.unstagedChanges
            )
        }.value
    }

    // MARK: - Commit Graph

    func loadCommitGraph(
        repoRoot: String,
        branchFilter: String? = nil,
        showRemoteBranches: Bool = true,
        searchQuery: String = "",
        limit: Int = 250,
        skip: Int = 0
    ) async throws -> [GitGraphCommit] {
        // Record separator \x1e, field separator \x1f
        let format = "%H%x1f%P%x1f%an%x1f%ae%x1f%cn%x1f%ce%x1f%at%x1f%cr%x1f%D%x1f%s%x1f%b%x1e"
        var args = [
            "log",
            "--date-order",
            "--decorate=full",
            "--max-count=\(limit)",
            "--skip=\(skip)",
            "--format=\(format)"
        ]

        let trimmedQuery = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedQuery.isEmpty {
            args.append("--regexp-ignore-case")
            args.append("--grep=\(trimmedQuery)")
        }

        if let branchFilter, !branchFilter.isEmpty {
            args.append(branchFilter)
        } else if showRemoteBranches {
            // Explicitly enumerate branches, remotes, tags, and HEAD instead of `--all`
            // so internal refs like `refs/cmux/last-turn/*`, `refs/stash`, or `refs/notes/*`
            // do not pollute the commit graph.
            args.append("--branches")
            args.append("--remotes")
            args.append("--tags")
            args.append("HEAD")
        } else {
            args.append("--branches")
            args.append("--tags")
            args.append("HEAD")
        }

        let output = try await run(in: repoRoot, arguments: args, readOnly: true)
        guard output.exitCode == 0 else {
            // Empty repo with no commits yet returns exit code 128 ("does not have any commits yet")
            if output.stderr.contains("does not have any commits yet")
                || output.stderr.contains("bad default revision") {
                return []
            }
            throw GitCommandError.commandFailed(arguments: args, message: output.stderr)
        }

        let rawStdout = output.stdout
        let includeRemotes = showRemoteBranches
        return await Task.detached(priority: .userInitiated) {
            Self.parseCommitGraph(rawStdout, includeRemotes: includeRemotes)
        }.value
    }

    func loadCommitDetail(repoRoot: String, commit: GitGraphCommit) async throws -> GitCommitDetail {
        async let numstatTask = run(
            in: repoRoot,
            arguments: ["show", "--numstat", "--format=", commit.id],
            readOnly: true
        )
        async let nameStatusTask = run(
            in: repoRoot,
            arguments: ["show", "--name-status", "--format=", commit.id],
            readOnly: true
        )

        let numstatOut = try await numstatTask
        let nameStatusOut = try await nameStatusTask

        var statsByPath: [String: (add: Int?, del: Int?)] = [:]
        for line in numstatOut.stdout.split(separator: "\n") {
            let parts = line.split(separator: "\t", maxSplits: 2, omittingEmptySubsequences: false)
            guard parts.count == 3 else { continue }
            let add = Int(parts[0])
            let del = Int(parts[1])
            let rawPath = Self.unquoteGitPath(String(parts[2]))
            statsByPath[rawPath] = (add, del)
        }

        var files: [GitCommitFileChange] = []
        for line in nameStatusOut.stdout.split(separator: "\n") {
            let parts = line.split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
            guard parts.count >= 2 else { continue }
            let statusChar = parts[0].first ?? "M"
            let code = GitPorcelainCode(character: statusChar)
            let oldPath: String?
            let path: String
            if (statusChar == "R" || statusChar == "C"), parts.count >= 3 {
                oldPath = Self.unquoteGitPath(parts[1])
                path = Self.unquoteGitPath(parts[2])
            } else {
                oldPath = nil
                path = Self.unquoteGitPath(parts[1])
            }
            let stat = statsByPath[path]
            files.append(GitCommitFileChange(
                path: path,
                oldPath: oldPath,
                status: code,
                additions: stat?.add,
                deletions: stat?.del
            ))
        }

        return GitCommitDetail(commit: commit, files: files)
    }

    /// Defensively decodes C-style octal-escaped quoted git paths (e.g. `"docs/\345\276\256..."`)
    /// into UTF-8 strings if git ever emits a quoted path.
    private static func unquoteGitPath(_ raw: String) -> String {
        guard raw.count >= 2, raw.first == "\"", raw.last == "\"" else { return raw }
        let inner = Array(raw.dropFirst().dropLast().utf8)
        var bytes: [UInt8] = []
        bytes.reserveCapacity(inner.count)
        var i = 0
        while i < inner.count {
            if inner[i] == 0x5C, i + 1 < inner.count { // '\\'
                let next = inner[i + 1]
                if next >= 0x30 && next <= 0x37, i + 3 < inner.count {
                    let b1 = inner[i + 1] - 0x30
                    let b2 = inner[i + 2] - 0x30
                    let b3 = inner[i + 3] - 0x30
                    if b2 <= 7, b3 <= 7 {
                        let val = Int(b1) * 64 + Int(b2) * 8 + Int(b3)
                        if val <= 255 {
                            bytes.append(UInt8(val))
                            i += 4
                            continue
                        }
                    }
                }
                switch next {
                case 0x6E: bytes.append(0x0A) // \n
                case 0x72: bytes.append(0x0D) // \r
                case 0x74: bytes.append(0x09) // \t
                case 0x5C: bytes.append(0x5C) // \\
                case 0x22: bytes.append(0x22) // \"
                default: bytes.append(next)
                }
                i += 2
            } else {
                bytes.append(inner[i])
                i += 1
            }
        }
        return String(decoding: bytes, as: UTF8.self)
    }

    // MARK: - Diff Loading

    func loadWorkingTreeDiff(
        repoRoot: String,
        entry: GitChangeEntry
    ) async throws -> GitFileDiff {
        if entry.isUntracked {
            let rawContent: String
            if let sshConnection {
                let cmd = "cd \(Self.shellSingleQuote(repoRoot)) && head -c 262144 -- \(Self.shellSingleQuote(entry.path))"
                let out = try? await runRemoteShell(connection: sshConnection, command: cmd, readOnly: true)
                let text = out?.stdout ?? ""
                if text.utf8.prefix(8000).contains(0) {
                    rawContent = "Binary files /dev/null and b/\(entry.path) differ\n"
                } else {
                    let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
                    var buffer = "diff --git a/\(entry.path) b/\(entry.path)\n"
                    buffer += "new file mode 100644\n"
                    buffer += "--- /dev/null\n"
                    buffer += "+++ b/\(entry.path)\n"
                    buffer += "@@ -0,0 +1,\(lines.count) @@\n"
                    for line in lines.prefix(3500) {
                        buffer += "+\(line)\n"
                    }
                    rawContent = buffer
                }
            } else {
                let fullPath = (repoRoot as NSString).appendingPathComponent(entry.path)
                rawContent = await Task.detached(priority: .userInitiated) {
                    guard let data = FileManager.default.contents(atPath: fullPath) else {
                        return ""
                    }
                    if data.prefix(8000).contains(0) {
                        return "Binary files /dev/null and b/\(entry.path) differ\n"
                    }
                    guard let text = String(data: data, encoding: .utf8) else {
                        return "Binary files /dev/null and b/\(entry.path) differ\n"
                    }
                    let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
                    var buffer = "diff --git a/\(entry.path) b/\(entry.path)\n"
                    buffer += "new file mode 100644\n"
                    buffer += "--- /dev/null\n"
                    buffer += "+++ b/\(entry.path)\n"
                    buffer += "@@ -0,0 +1,\(lines.count) @@\n"
                    for line in lines.prefix(3500) {
                        buffer += "+\(line)\n"
                    }
                    return buffer
                }.value
            }
            return GitFileDiff.parse(
                title: entry.displayFileName,
                filePath: entry.path,
                subtitle: "Untracked",
                rawDiff: rawContent
            )
        }

        var args = ["diff", "--no-color", "--unified=3"]
        if entry.isStaged {
            args.append("--cached")
        }
        args.append("--")
        args.append(entry.path)

        let output = try await run(in: repoRoot, arguments: args, readOnly: true)
        let title = entry.displayFileName
        let filePath = entry.path
        let subtitle = entry.isStaged ? "Staged Changes" : "Working Tree"
        let rawDiff = output.stdout
        return await Task.detached(priority: .userInitiated) {
            GitFileDiff.parse(
                title: title,
                filePath: filePath,
                subtitle: subtitle,
                rawDiff: rawDiff
            )
        }.value
    }

    func loadCommitFileDiff(
        repoRoot: String,
        commitHash: String,
        filePath: String
    ) async throws -> GitFileDiff {
        let output = try await run(
            in: repoRoot,
            arguments: ["show", "--no-color", "--format=", "--unified=3", commitHash, "--", filePath],
            readOnly: true
        )
        let title = (filePath as NSString).lastPathComponent
        let subtitle = String(commitHash.prefix(8))
        let rawDiff = output.stdout
        return await Task.detached(priority: .userInitiated) {
            GitFileDiff.parse(
                title: title,
                filePath: filePath,
                subtitle: subtitle,
                rawDiff: rawDiff
            )
        }.value
    }

    func loadCommitFullDiff(
        repoRoot: String,
        commitHash: String
    ) async throws -> GitFileDiff {
        let output = try await run(
            in: repoRoot,
            arguments: ["show", "--no-color", "--format=", "--unified=3", commitHash],
            readOnly: true
        )
        let short = String(commitHash.prefix(8))
        let rawDiff = output.stdout
        return await Task.detached(priority: .userInitiated) {
            GitFileDiff.parse(
                title: "Commit \(short)",
                filePath: "All changed files (\(short))",
                subtitle: commitHash,
                rawDiff: rawDiff
            )
        }.value
    }

    // MARK: - Source Control Write Operations

    func stageFile(repoRoot: String, path: String) async throws {
        _ = try await runChecked(in: repoRoot, arguments: ["add", "--", path])
    }

    func stageFiles(repoRoot: String, paths: [String]) async throws {
        guard !paths.isEmpty else { return }
        _ = try await runChecked(in: repoRoot, arguments: ["add", "--"] + paths)
    }

    func stageAll(repoRoot: String) async throws {
        _ = try await runChecked(in: repoRoot, arguments: ["add", "-A"])
    }

    func unstageFile(repoRoot: String, path: String) async throws {
        let result = try await run(in: repoRoot, arguments: ["restore", "--staged", "--", path], readOnly: false)
        if result.exitCode != 0 {
            // Fallback for unborn HEAD (initial commit)
            _ = try await runChecked(in: repoRoot, arguments: ["rm", "--cached", "--", path])
        }
    }

    func unstageFiles(repoRoot: String, paths: [String]) async throws {
        guard !paths.isEmpty else { return }
        let result = try await run(in: repoRoot, arguments: ["restore", "--staged", "--"] + paths, readOnly: false)
        if result.exitCode != 0 {
            _ = try await runChecked(in: repoRoot, arguments: ["rm", "--cached", "--"] + paths)
        }
    }

    func unstageAll(repoRoot: String) async throws {
        let result = try await run(in: repoRoot, arguments: ["reset", "HEAD", "--"], readOnly: false)
        if result.exitCode != 0 {
            _ = try await runChecked(in: repoRoot, arguments: ["rm", "--cached", "-r", "."])
        }
    }

    func discardFile(repoRoot: String, entry: GitChangeEntry) async throws {
        if entry.isUntracked {
            if let sshConnection {
                let cmd = "cd \(Self.shellSingleQuote(repoRoot)) && rm -rf -- \(Self.shellSingleQuote(entry.path))"
                let out = try await runRemoteShell(connection: sshConnection, command: cmd, readOnly: false)
                guard out.exitCode == 0 else {
                    throw GitCommandError.commandFailed(arguments: ["rm", entry.path], message: out.stderr)
                }
            } else {
                let fullPath = (repoRoot as NSString).appendingPathComponent(entry.path)
                try FileManager.default.removeItem(atPath: fullPath)
            }
        } else {
            _ = try await runChecked(in: repoRoot, arguments: ["checkout", "--", entry.path])
        }
    }

    func discardFiles(repoRoot: String, entries: [GitChangeEntry]) async throws {
        let untracked = entries.filter(\.isUntracked)
        let tracked = entries.filter { !$0.isUntracked }
        if !untracked.isEmpty {
            if let sshConnection {
                let quoted = untracked.map { Self.shellSingleQuote($0.path) }.joined(separator: " ")
                let cmd = "cd \(Self.shellSingleQuote(repoRoot)) && rm -rf -- \(quoted)"
                let out = try await runRemoteShell(connection: sshConnection, command: cmd, readOnly: false)
                guard out.exitCode == 0 else {
                    throw GitCommandError.commandFailed(arguments: ["rm"], message: out.stderr)
                }
            } else {
                for entry in untracked {
                    let fullPath = (repoRoot as NSString).appendingPathComponent(entry.path)
                    if FileManager.default.fileExists(atPath: fullPath) {
                        try FileManager.default.removeItem(atPath: fullPath)
                    }
                }
            }
        }
        if !tracked.isEmpty {
            _ = try await runChecked(in: repoRoot, arguments: ["checkout", "--"] + tracked.map(\.path))
        }
    }

    func discardAllUnstaged(repoRoot: String) async throws {
        _ = try await runChecked(in: repoRoot, arguments: ["checkout", "--", "."])
        _ = try await runChecked(in: repoRoot, arguments: ["clean", "-fd"])
    }

    func commit(repoRoot: String, message: String, amend: Bool) async throws {
        let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty || amend else {
            throw GitCommandError.emptyCommitMessage
        }
        var args = ["commit"]
        if amend {
            args.append("--amend")
        }
        if trimmed.isEmpty && amend {
            args.append("--no-edit")
        } else {
            args.append("-m")
            args.append(trimmed)
        }
        _ = try await runChecked(in: repoRoot, arguments: args)
    }

    func lastCommitMessage(repoRoot: String) async -> String? {
        guard let out = try? await run(in: repoRoot, arguments: ["log", "-1", "--pretty=%B"], readOnly: true),
              out.exitCode == 0 else {
            return nil
        }
        return out.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func fetch(repoRoot: String) async throws {
        _ = try await runChecked(in: repoRoot, arguments: ["fetch", "--all", "--prune"])
    }

    func pull(repoRoot: String) async throws {
        _ = try await runChecked(in: repoRoot, arguments: ["pull"])
    }

    func push(repoRoot: String) async throws {
        _ = try await runChecked(in: repoRoot, arguments: ["push"])
    }

    func checkoutBranch(repoRoot: String, branchName: String) async throws {
        _ = try await runChecked(in: repoRoot, arguments: ["checkout", branchName])
    }

    func checkoutCommit(repoRoot: String, hash: String) async throws {
        _ = try await runChecked(in: repoRoot, arguments: ["checkout", hash])
    }

    func createBranch(repoRoot: String, name: String, startPoint: String? = nil) async throws {
        var args = ["checkout", "-b", name]
        if let startPoint, !startPoint.isEmpty {
            args.append(startPoint)
        }
        _ = try await runChecked(in: repoRoot, arguments: args)
    }

    func createTag(repoRoot: String, name: String, commitHash: String) async throws {
        _ = try await runChecked(in: repoRoot, arguments: ["tag", name, commitHash])
    }

    func cherryPick(repoRoot: String, commitHash: String) async throws {
        _ = try await runChecked(in: repoRoot, arguments: ["cherry-pick", commitHash])
    }

    func revertCommit(repoRoot: String, commitHash: String) async throws {
        _ = try await runChecked(in: repoRoot, arguments: ["revert", "--no-edit", commitHash])
    }

    func resetBranch(repoRoot: String, commitHash: String, mode: String) async throws {
        _ = try await runChecked(in: repoRoot, arguments: ["reset", "--\(mode)", commitHash])
    }

    func stashPush(repoRoot: String, message: String? = nil) async throws {
        var args = ["stash", "push", "--include-untracked"]
        if let message, !message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            args.append("-m")
            args.append(message)
        }
        _ = try await runChecked(in: repoRoot, arguments: args)
    }

    func stashPop(repoRoot: String, refName: String? = nil) async throws {
        var args = ["stash", "pop"]
        if let refName { args.append(refName) }
        _ = try await runChecked(in: repoRoot, arguments: args)
    }

    func stashApply(repoRoot: String, refName: String) async throws {
        _ = try await runChecked(in: repoRoot, arguments: ["stash", "apply", refName])
    }

    func stashDrop(repoRoot: String, refName: String) async throws {
        _ = try await runChecked(in: repoRoot, arguments: ["stash", "drop", refName])
    }

    // MARK: - Parsers

    private struct ParsedStatus {
        var branchName: String = "HEAD"
        var isDetachedHead: Bool = false
        var upstream: String?
        var ahead: Int = 0
        var behind: Int = 0
        var mergeConflicts: [GitChangeEntry] = []
        var stagedChanges: [GitChangeEntry] = []
        var unstagedChanges: [GitChangeEntry] = []
    }

    private static func parsePorcelainStatus(_ output: String, fallbackShortHead: String?) -> ParsedStatus {
        var result = ParsedStatus()
        let entries = output.split(separator: "\0", omittingEmptySubsequences: true).map(String.init)
        var i = 0
        while i < entries.count {
            let entry = entries[i]
            if entry.hasPrefix("## ") {
                parseBranchHeader(String(entry.dropFirst(3)), fallbackShortHead: fallbackShortHead, into: &result)
                i += 1
                continue
            }
            guard entry.count >= 4 else {
                i += 1
                continue
            }
            let xChar = entry[entry.startIndex]
            let yChar = entry[entry.index(after: entry.startIndex)]
            let path = String(entry.dropFirst(3))
            var originalPath: String?
            if xChar == "R" || xChar == "C" || yChar == "R" || yChar == "C" {
                if i + 1 < entries.count {
                    originalPath = entries[i + 1]
                }
                i += 2
            } else {
                i += 1
            }

            let xCode = GitPorcelainCode(character: xChar)
            let yCode = GitPorcelainCode(character: yChar)

            let isConflict = xChar == "U" || yChar == "U"
                || (xChar == "A" && yChar == "A")
                || (xChar == "D" && yChar == "D")

            if isConflict {
                result.mergeConflicts.append(GitChangeEntry(
                    path: path,
                    originalPath: originalPath,
                    indexStatus: xCode,
                    workTreeStatus: yCode,
                    section: .mergeConflicts
                ))
                continue
            }

            if xChar == "?" && yChar == "?" {
                result.unstagedChanges.append(GitChangeEntry(
                    path: path,
                    originalPath: nil,
                    indexStatus: .untracked,
                    workTreeStatus: .untracked,
                    section: .unstaged
                ))
                continue
            }

            if xChar != " " && xChar != "?" {
                result.stagedChanges.append(GitChangeEntry(
                    path: path,
                    originalPath: originalPath,
                    indexStatus: xCode,
                    workTreeStatus: yCode,
                    section: .staged
                ))
            }

            if yChar != " " && yChar != "?" {
                result.unstagedChanges.append(GitChangeEntry(
                    path: path,
                    originalPath: originalPath,
                    indexStatus: xCode,
                    workTreeStatus: yCode,
                    section: .unstaged
                ))
            }
        }

        result.mergeConflicts.sort { $0.path.localizedStandardCompare($1.path) == .orderedAscending }
        result.stagedChanges.sort { $0.path.localizedStandardCompare($1.path) == .orderedAscending }
        result.unstagedChanges.sort { $0.path.localizedStandardCompare($1.path) == .orderedAscending }
        return result
    }

    private static func parseBranchHeader(
        _ header: String,
        fallbackShortHead: String?,
        into result: inout ParsedStatus
    ) {
        if header.hasPrefix("No commits yet on ") {
            result.branchName = String(header.dropFirst("No commits yet on ".count))
            return
        }
        if header.hasPrefix("Initial commit on ") {
            result.branchName = String(header.dropFirst("Initial commit on ".count))
            return
        }
        if header.hasPrefix("HEAD (no branch)") {
            result.isDetachedHead = true
            result.branchName = fallbackShortHead ?? "HEAD"
            return
        }

        // Format: "main...origin/main [ahead 2, behind 1]"
        var mainPart = header
        if let bracketStart = header.firstIndex(of: "["),
           let bracketEnd = header.lastIndex(of: "]"),
           bracketStart < bracketEnd {
            let trackingInfo = String(header[header.index(after: bracketStart)..<bracketEnd])
            mainPart = String(header[..<bracketStart]).trimmingCharacters(in: .whitespaces)
            for token in trackingInfo.split(separator: ",") {
                let trimmed = token.trimmingCharacters(in: .whitespaces)
                if trimmed.hasPrefix("ahead "), let n = Int(trimmed.dropFirst("ahead ".count)) {
                    result.ahead = n
                } else if trimmed.hasPrefix("behind "), let n = Int(trimmed.dropFirst("behind ".count)) {
                    result.behind = n
                }
            }
        }

        if let dotsRange = mainPart.range(of: "...") {
            result.branchName = String(mainPart[..<dotsRange.lowerBound])
            result.upstream = String(mainPart[dotsRange.upperBound...])
        } else {
            result.branchName = mainPart.trimmingCharacters(in: .whitespaces)
        }
    }

    private static func parseAllBranches(_ output: String) -> (local: [GitBranchInfo], remote: [GitBranchInfo]) {
        var local: [GitBranchInfo] = []
        var remote: [GitBranchInfo] = []
        for line in output.split(separator: "\n") {
            let parts = line.split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
            guard parts.count >= 2 else { continue }
            let fullRef = parts[0]
            let isCurrent = parts[1] == "*"
            let upstream = parts.count >= 3 && !parts[2].isEmpty ? parts[2] : nil

            if fullRef.hasPrefix("refs/heads/") {
                let name = String(fullRef.dropFirst("refs/heads/".count))
                local.append(GitBranchInfo(name: name, isRemote: false, isCurrent: isCurrent, upstream: upstream))
            } else if fullRef.hasPrefix("refs/remotes/") {
                let name = String(fullRef.dropFirst("refs/remotes/".count))
                guard !name.hasSuffix("/HEAD") else { continue }
                remote.append(GitBranchInfo(name: name, isRemote: true, isCurrent: false, upstream: nil))
            }
        }
        return (local, remote)
    }

    private static func parseStashes(_ output: String) -> [GitStashEntry] {
        output.split(separator: "\n").enumerated().compactMap { idx, line in
            let parts = line.split(separator: "\t", maxSplits: 2, omittingEmptySubsequences: false).map(String.init)
            guard parts.count >= 3 else { return nil }
            return GitStashEntry(index: idx, refName: parts[0], message: parts[2], relativeDate: parts[1])
        }
    }

    private static func parseSubmodules(_ output: String) -> [GitSubmoduleInfo] {
        // Format: " 58b73fde... bonsplit (heads/main)" or "+a5f372ec... homebrew-cmux (v1.0)"
        output.split(separator: "\n").compactMap { rawLine in
            let line = String(rawLine)
            guard line.count > 2 else { return nil }
            let prefixChar = line.first
            let isModified = prefixChar == "+" || prefixChar == "U"
            let rest = line.dropFirst().trimmingCharacters(in: .whitespaces)
            let parts = rest.split(separator: " ", maxSplits: 2, omittingEmptySubsequences: true).map(String.init)
            guard parts.count >= 2 else { return nil }
            let shortHash = String(parts[0].prefix(7))
            let path = parts[1]
            let name = (path as NSString).lastPathComponent
            var describe: String?
            if parts.count >= 3 {
                var desc = parts[2].trimmingCharacters(in: .whitespaces)
                if desc.hasPrefix("(") && desc.hasSuffix(")") {
                    desc = String(desc.dropFirst().dropLast())
                }
                if desc.hasPrefix("tags/") {
                    desc = String(desc.dropFirst("tags/".count))
                }
                if !desc.isEmpty {
                    describe = desc
                }
            }
            return GitSubmoduleInfo(
                name: name,
                path: path,
                shortHash: shortHash,
                describe: describe,
                isModified: isModified
            )
        }
    }

    private static func parseCommitGraph(_ output: String, includeRemotes: Bool) -> [GitGraphCommit] {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "d MMM yyyy HH:mm"

        let fullFormatter = DateFormatter()
        fullFormatter.locale = Locale(identifier: "en_US_POSIX")
        fullFormatter.dateFormat = "EEE MMM d yyyy HH:mm:ss 'GMT'Z"

        let records = output.split(separator: "\u{1E}", omittingEmptySubsequences: true)
        var commits: [GitGraphCommit] = []
        commits.reserveCapacity(records.count)

        for record in records {
            let trimmedRecord = record.trimmingCharacters(in: CharacterSet.newlines)
            guard !trimmedRecord.isEmpty else { continue }
            let fields = trimmedRecord.split(separator: "\u{1F}", omittingEmptySubsequences: false).map(String.init)
            guard fields.count >= 10 else { continue }

            let hash = fields[0]
            guard hash.count >= 8 else { continue }
            let parents = fields[1].split(separator: " ").map(String.init)
            let authorName = fields[2]
            let authorEmail = fields[3]
            let committerName = fields[4]
            let committerEmail = fields[5]
            let timestamp = TimeInterval(fields[6]) ?? 0
            let date = Date(timeIntervalSince1970: timestamp)
            let relativeDate = fields[7]
            let formattedDate = formatter.string(from: date)
            let fullDate = fullFormatter.string(from: date)
            let decorations = fields[8]
            let subject = fields[9]
            let body = fields.count >= 11 ? fields[10].trimmingCharacters(in: .whitespacesAndNewlines) : ""

            commits.append(GitGraphCommit(
                id: hash,
                shortHash: String(hash.prefix(8)),
                parents: parents,
                authorName: authorName,
                authorEmail: authorEmail,
                committerName: committerName,
                committerEmail: committerEmail,
                authorDate: date,
                relativeDate: relativeDate,
                formattedDate: formattedDate,
                fullDate: fullDate,
                subject: subject,
                body: body,
                refs: parseDecorations(decorations, includeRemotes: includeRemotes)
            ))
        }
        return commits
    }

    private static func parseDecorations(_ raw: String, includeRemotes: Bool) -> [GitGraphRef] {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }

        var refs: [GitGraphRef] = []
        for token in trimmed.split(separator: ",") {
            let item = token.trimmingCharacters(in: .whitespaces)
            guard !item.isEmpty else { continue }

            if item == "HEAD" {
                refs.append(GitGraphRef(kind: .head, name: "HEAD", isCurrentBranch: true))
            } else if item.hasPrefix("HEAD -> ") {
                let target = String(item.dropFirst("HEAD -> ".count))
                let shortName = stripRefPrefix(target)
                refs.append(GitGraphRef(kind: .localBranch, name: shortName, isCurrentBranch: true))
            } else if item.hasPrefix("tag: ") {
                let tagTarget = String(item.dropFirst("tag: ".count))
                let shortName = stripRefPrefix(tagTarget)
                refs.append(GitGraphRef(kind: .tag, name: shortName, isCurrentBranch: false))
            } else if item.hasPrefix("refs/remotes/") {
                guard includeRemotes else { continue }
                let shortName = String(item.dropFirst("refs/remotes/".count))
                refs.append(GitGraphRef(kind: .remoteBranch, name: shortName, isCurrentBranch: false))
            } else if item.hasPrefix("refs/heads/") {
                let shortName = String(item.dropFirst("refs/heads/".count))
                refs.append(GitGraphRef(kind: .localBranch, name: shortName, isCurrentBranch: false))
            } else if item.hasPrefix("refs/stash") {
                refs.append(GitGraphRef(kind: .stash, name: "stash", isCurrentBranch: false))
            } else {
                let shortName = stripRefPrefix(item)
                if !shortName.hasSuffix("/HEAD") {
                    refs.append(GitGraphRef(kind: .localBranch, name: shortName, isCurrentBranch: false))
                }
            }
        }
        return refs
    }

    private static func stripRefPrefix(_ ref: String) -> String {
        for prefix in ["refs/heads/", "refs/remotes/", "refs/tags/"] {
            if ref.hasPrefix(prefix) {
                return String(ref.dropFirst(prefix.count))
            }
        }
        return ref
    }
}

private final class PipeCollectorState: @unchecked Sendable {
    private let lock = NSLock()
    private var stdout = Data()
    private var stderr = Data()

    func appendStdout(_ data: Data) {
        lock.lock()
        stdout.append(data)
        lock.unlock()
    }

    func appendStderr(_ data: Data) {
        lock.lock()
        stderr.append(data)
        lock.unlock()
    }

    func snapshot() -> (Data, Data) {
        lock.lock()
        let copy = (stdout, stderr)
        lock.unlock()
        return copy
    }
}

private final class ProcessCancelBox: @unchecked Sendable {
    private let lock = NSLock()
    private var process: Process?
    private var cancelled = false

    func set(_ proc: Process) {
        lock.lock()
        process = proc
        let shouldTerminate = cancelled
        lock.unlock()
        if shouldTerminate && proc.isRunning {
            proc.terminate()
        }
    }

    func terminateIfRunning() {
        lock.lock()
        cancelled = true
        let proc = process
        lock.unlock()
        if let proc, proc.isRunning {
            proc.terminate()
        }
    }
}

private final class ContinuationGate: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<GitCommandOutput, Error>?

    init(continuation: CheckedContinuation<GitCommandOutput, Error>) {
        self.continuation = continuation
    }

    func resume(returning value: GitCommandOutput) {
        lock.lock()
        let cont = continuation
        continuation = nil
        lock.unlock()
        cont?.resume(returning: value)
    }

    func resume(throwing error: Error) {
        lock.lock()
        let cont = continuation
        continuation = nil
        lock.unlock()
        cont?.resume(throwing: error)
    }
}
