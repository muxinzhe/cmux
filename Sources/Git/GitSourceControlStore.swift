import AppKit
import CmuxFoundation
import Combine
import Foundation

@MainActor
final class GitSourceControlStore: ObservableObject {
    @Published private(set) var directoryPath: String = ""
    @Published private(set) var summary: GitRepoSummary?
    /// Preserves the top-level workspace repository and its submodules even when
    /// the user selects a submodule in the REPOSITORIES list or Git Graph Repo picker.
    @Published private(set) var workspaceRootRepoPath: String = ""
    @Published private(set) var workspaceRootRepoName: String = ""
    @Published private(set) var workspaceRootBranchName: String = ""
    @Published private(set) var workspaceRootHasChanges: Bool = false
    @Published private(set) var workspaceRootAhead: Int = 0
    @Published private(set) var workspaceRootBehind: Int = 0
    @Published private(set) var workspaceRootUpstream: String?
    @Published private(set) var workspaceSubmodules: [GitSubmoduleInfo] = []
    @Published private(set) var isLoadingSummary: Bool = false
    @Published private(set) var isOperating: Bool = false
    @Published var errorMessage: String?
    @Published var statusBanner: String?

    // Source Control state
    @Published var isAmend: Bool = false
    @Published var amendSeedMessage: String?
    @Published var selectedChangeEntry: GitChangeEntry?
    @Published var selectedWorkingTreeDiff: GitFileDiff?
    @Published private(set) var isLoadingWorkingTreeDiff: Bool = false

    // Git Graph state
    @Published private(set) var graphRows: [GitGraphRowLayout] = []
    @Published private(set) var isLoadingGraph: Bool = false
    @Published private(set) var hasMoreCommits: Bool = false
    @Published var branchFilter: String = "" // "" means All Branches
    @Published var showRemoteBranches: Bool = true
    @Published private(set) var appliedSearchQuery: String = ""
    @Published var selectedCommitHash: String?
    @Published private(set) var selectedCommitDetail: GitCommitDetail?
    @Published private(set) var isLoadingCommitDetail: Bool = false
    @Published var selectedCommitFilePath: String?
    @Published private(set) var selectedCommitFileDiff: GitFileDiff?
    @Published private(set) var isLoadingCommitFileDiff: Bool = false

    /// Lightweight callback so parent containers (like the right sidebar mode bar)
    /// can update a badge integer without observing the entire store.
    var onBadgeCountChange: ((Int) -> Void)?

    private(set) var service: GitCommandService
    private(set) var activeTarget: GitExecutionTarget = .local(directory: "")
    private var commits: [GitGraphCommit] = []
    private let pageSize = 150
    private var lastBadgeCount: Int = 0
    private var lastSummaryRefreshTime: Date = .distantPast
    private var refreshSummaryTask: Task<Void, Never>?
    private var refreshGraphTask: Task<Void, Never>?
    private var detailTask: Task<Void, Never>?
    private var workingDiffTask: Task<Void, Never>?
    private var commitFileDiffTask: Task<Void, Never>?
    private var bannerDismissTask: Task<Void, Never>?
    private var summaryGeneration: UInt64 = 0
    private var graphGeneration: UInt64 = 0
    private var isAutoRefreshActive: Bool = false
    private var isAppHidden: Bool = false
    private var repoWatcher: RecursivePathWatcher?
    private var repoWatchTask: Task<Void, Never>?
    private var repoWatchRegistrationTask: Task<Void, Never>?
    private var repoWatchKey: [String] = []
    private var repoWatchGeneration: UInt64 = 0
    private var repoWatchRoot: String = ""
    private var repoWatchCanonicalRoot: String = ""
    private var repoWatchGitDirs: ResolvedLocalGitWatchDirs?
    private var pendingSummaryRerun: Bool = false
    private var pendingSummaryRerunNeedsGraph: Bool = false
    private var lastForegroundRemoteRefreshTime: Date = .distantPast
    private var appLifecycleCancellables: Set<AnyCancellable> = []

    init(service: GitCommandService = GitCommandService()) {
        self.service = service
        observeAppLifecycle()
    }

    deinit {
        refreshSummaryTask?.cancel()
        refreshGraphTask?.cancel()
        detailTask?.cancel()
        workingDiffTask?.cancel()
        commitFileDiffTask?.cancel()
        bannerDismissTask?.cancel()
        repoWatchRegistrationTask?.cancel()
        repoWatchTask?.cancel()
    }

    private func observeAppLifecycle() {
        NotificationCenter.default.publisher(for: NSApplication.didHideNotification)
            .sink { [weak self] _ in
                guard let self else { return }
                self.isAppHidden = true
                self.stopRepoWatcher()
            }
            .store(in: &appLifecycleCancellables)

        NotificationCenter.default.publisher(for: NSApplication.didUnhideNotification)
            .sink { [weak self] _ in
                guard let self else { return }
                self.isAppHidden = false
                self.updateRepoWatcher()
                if self.isAutoRefreshActive, !self.isOperating, !self.directoryPath.isEmpty {
                    self.refreshAfterResume()
                }
            }
            .store(in: &appLifecycleCancellables)

        NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)
            .sink { [weak self] _ in
                guard let self,
                      self.isAutoRefreshActive,
                      !self.isAppHidden,
                      !self.isOperating,
                      !self.directoryPath.isEmpty else { return }
                if self.activeTarget.isRemote {
                    self.refreshRemoteInForegroundIfStale()
                } else if self.repoWatcher == nil, self.repoWatchRegistrationTask == nil {
                    self.updateRepoWatcher()
                    self.scheduleSingleFlightRefresh(alsoRefreshGraph: !self.graphRows.isEmpty)
                }
            }
            .store(in: &appLifecycleCancellables)
    }

    func setAutoRefreshActive(_ active: Bool) {
        guard isAutoRefreshActive != active else { return }
        isAutoRefreshActive = active
        if active {
            updateRepoWatcher()
            if !isAppHidden,
               !isOperating,
               !directoryPath.isEmpty,
               summary != nil,
               Date().timeIntervalSince(lastSummaryRefreshTime) >= 1.5 {
                refreshAfterResume()
            }
        } else {
            stopRepoWatcher()
        }
    }

    private func refreshAfterResume() {
        if activeTarget.isRemote {
            refreshRemoteInForegroundIfStale()
        } else {
            scheduleSingleFlightRefresh(alsoRefreshGraph: !graphRows.isEmpty)
        }
    }

    private func refreshRemoteInForegroundIfStale() {
        guard activeTarget.isRemote, !directoryPath.isEmpty else { return }
        let now = Date()
        guard now.timeIntervalSince(lastForegroundRemoteRefreshTime) >= 3.0 else { return }
        lastForegroundRemoteRefreshTime = now
        scheduleSingleFlightRefresh(alsoRefreshGraph: !graphRows.isEmpty)
    }

    private func scheduleSingleFlightRefresh(alsoRefreshGraph: Bool) {
        if isLoadingSummary {
            pendingSummaryRerun = true
            pendingSummaryRerunNeedsGraph = pendingSummaryRerunNeedsGraph || alsoRefreshGraph
            return
        }
        refreshSummary(alsoRefreshGraph: alsoRefreshGraph)
    }

    private func updateRepoWatcher() {
        guard isAutoRefreshActive, !isAppHidden, !activeTarget.isRemote, !directoryPath.isEmpty else {
            stopRepoWatcher()
            return
        }
        let targetDir = directoryPath
        let gitDirs = WorkspaceFileWatchSupport.resolveLocalGitDirs(for: targetDir)
        let watchedRoot = WorkspaceFileWatchSupport.trimTrailingSlashes(gitDirs?.repoRoot ?? targetDir)
        let canonicalRoot = gitDirs?.canonicalRepoRoot ?? WorkspaceFileWatchSupport.canonicalPath(watchedRoot)
        let watchPaths = WorkspaceFileWatchSupport.watchPaths(forRoot: canonicalRoot, gitDirs: gitDirs)
        guard !watchPaths.isEmpty else {
            stopRepoWatcher()
            return
        }
        if repoWatchKey == watchPaths,
           repoWatchRoot == watchedRoot,
           repoWatchCanonicalRoot == canonicalRoot,
           repoWatchGitDirs == gitDirs,
           repoWatcher != nil || repoWatchRegistrationTask != nil {
            return
        }

        stopRepoWatcher()
        repoWatchGeneration &+= 1
        let generation = repoWatchGeneration
        repoWatchKey = watchPaths
        repoWatchRoot = watchedRoot
        repoWatchCanonicalRoot = canonicalRoot
        repoWatchGitDirs = gitDirs

        repoWatchRegistrationTask = Task { @MainActor [weak self] in
            let watcher = await RecursivePathWatcher(
                paths: watchPaths,
                throttleInterval: .milliseconds(900),
                eventFilter: { change in
                    WorkspaceFileWatchSupport.shouldAccept(
                        change,
                        watchedRoot: watchedRoot,
                        canonicalWatchedRoot: canonicalRoot,
                        gitDirs: gitDirs
                    )
                }
            )
            guard let self else {
                await watcher?.stop()
                return
            }
            guard !Task.isCancelled,
                  self.repoWatchGeneration == generation,
                  self.isAutoRefreshActive,
                  !self.isAppHidden,
                  !self.activeTarget.isRemote,
                  self.directoryPath == targetDir else {
                await watcher?.stop()
                return
            }
            self.repoWatchRegistrationTask = nil
            guard let watcher else {
                self.repoWatchKey = []
                return
            }
            self.repoWatcher = watcher
            let pathEvents = watcher.pathEvents
            self.repoWatchTask = Task { @MainActor [weak self] in
                for await change in pathEvents {
                    guard let self, self.repoWatchGeneration == generation else { break }
                    self.handleWatchedFilesystemChange(change)
                }
            }
        }
    }

    private func stopRepoWatcher() {
        repoWatchGeneration &+= 1
        repoWatchRegistrationTask?.cancel()
        repoWatchRegistrationTask = nil
        repoWatchTask?.cancel()
        repoWatchTask = nil
        repoWatcher = nil
        repoWatchKey = []
        repoWatchRoot = ""
        repoWatchCanonicalRoot = ""
        repoWatchGitDirs = nil
    }

    func handleWatchedFilesystemChange(_ change: RecursivePathChange) {
        guard isAutoRefreshActive, !isAppHidden, !isOperating, !activeTarget.isRemote, !directoryPath.isEmpty else {
            return
        }

        let needsSummary: Bool
        let needsGraph: Bool
        var shouldReevaluateGitWatchDirs = false

        if change.requiresFullRescan {
            needsSummary = true
            needsGraph = !graphRows.isEmpty
        } else {
            let watchedRoot = repoWatchRoot.isEmpty
                ? WorkspaceFileWatchSupport.trimTrailingSlashes(directoryPath)
                : repoWatchRoot
            let canonicalRoot = repoWatchCanonicalRoot.isEmpty
                ? WorkspaceFileWatchSupport.canonicalPath(watchedRoot)
                : repoWatchCanonicalRoot
            let gitDirs = repoWatchGitDirs

            var sawSummaryChange = false
            var sawHistoryChange = false
            for rawPath in change.paths {
                let kind = WorkspaceFileWatchSupport.classify(
                    path: rawPath,
                    watchedRoot: watchedRoot,
                    canonicalWatchedRoot: canonicalRoot,
                    gitDirs: gitDirs
                )
                switch kind {
                case .ignored:
                    continue
                case .workTree, .gitIndexOrStatus:
                    sawSummaryChange = true
                case .gitHistoryOrRefs:
                    sawSummaryChange = true
                    sawHistoryChange = true
                    if gitDirs == nil {
                        shouldReevaluateGitWatchDirs = true
                    }
                }
            }
            needsSummary = sawSummaryChange
            needsGraph = sawHistoryChange && !graphRows.isEmpty
        }

        if shouldReevaluateGitWatchDirs {
            updateRepoWatcher()
        }
        guard needsSummary else { return }
        scheduleSingleFlightRefresh(alsoRefreshGraph: needsGraph)
    }

    var isRemote: Bool {
        activeTarget.isRemote
    }

    var currentService: GitCommandService {
        service
    }

    var repoRoot: String? {
        summary?.repoRoot
    }

    var totalChangeCount: Int {
        summary?.totalChangeCount ?? 0
    }

    private var workspaceBaseTarget: GitExecutionTarget?

    func updateTarget(_ target: GitExecutionTarget, loadGraph: Bool = false, force: Bool = false) {
        let normalizedDir = target.directory.trimmingCharacters(in: .whitespacesAndNewlines)
        if normalizedDir.isEmpty {
            workspaceBaseTarget = nil
            activeTarget = .local(directory: "")
            service = GitCommandService(sshConnection: nil)
            directoryPath = ""
            pendingSummaryRerun = false
            pendingSummaryRerunNeedsGraph = false
            stopRepoWatcher()
            summary = nil
            workspaceRootRepoPath = ""
            workspaceRootRepoName = ""
            workspaceSubmodules = []
            commits = []
            graphRows = []
            selectedCommitHash = nil
            selectedCommitDetail = nil
            selectedWorkingTreeDiff = nil
            selectedCommitFileDiff = nil
            emitBadgeIfChanged(0)
            return
        }

        let normalizedTarget: GitExecutionTarget = switch target {
        case .local: .local(directory: normalizedDir)
        case .ssh(_, let conn): .ssh(directory: normalizedDir, connection: conn)
        }

        let workspaceChanged = normalizedTarget != workspaceBaseTarget
        if workspaceChanged {
            workspaceBaseTarget = normalizedTarget
            workspaceRootRepoPath = ""
            workspaceRootRepoName = ""
            workspaceSubmodules = []
            switchActiveTarget(normalizedTarget, loadGraph: loadGraph, force: true)
        } else {
            let current = directoryPath.isEmpty ? normalizedTarget : activeTarget
            switchActiveTarget(current, loadGraph: loadGraph, force: force)
        }
    }

    func updateDirectory(_ path: String, loadGraph: Bool = false, force: Bool = false) {
        updateTarget(.local(directory: path), loadGraph: loadGraph, force: force)
    }

    /// Switches the active repository between the root workspace repo and one of its submodules
    /// without losing the top-level REPOSITORIES list or SSH connection.
    func selectRepository(path: String, loadGraph: Bool = false) {
        let normalized = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalized.isEmpty else { return }
        let target: GitExecutionTarget
        if let conn = activeTarget.sshConnection {
            target = .ssh(directory: normalized, connection: conn)
        } else {
            target = .local(directory: normalized)
        }
        switchActiveTarget(target, loadGraph: loadGraph, force: true)
    }

    private func switchActiveTarget(_ target: GitExecutionTarget, loadGraph: Bool, force: Bool) {
        let targetChanged = target != activeTarget

        if !targetChanged && !force {
            // Avoid redundant git subprocess storms if already refreshed recently.
            if Date().timeIntervalSince(lastSummaryRefreshTime) < 1.5, summary != nil {
                if loadGraph && graphRows.isEmpty && !isLoadingGraph, let root = summary?.repoRoot {
                    refreshGraph(repoRoot: root)
                }
                return
            }
        }

        activeTarget = target
        service = GitCommandService(sshConnection: target.sshConnection)
        directoryPath = target.directory
        updateRepoWatcher()

        if targetChanged {
            selectedChangeEntry = nil
            selectedWorkingTreeDiff = nil
            selectedCommitHash = nil
            selectedCommitDetail = nil
            selectedCommitFilePath = nil
            selectedCommitFileDiff = nil
            branchFilter = ""
            appliedSearchQuery = ""
            errorMessage = nil
        }

        refreshSummary(alsoRefreshGraph: loadGraph || !graphRows.isEmpty)
    }

    func refreshAll() {
        refreshSummary(alsoRefreshGraph: true)
    }

    func refreshSummary(alsoRefreshGraph: Bool = false) {
        let dir = directoryPath
        guard !dir.isEmpty else { return }

        lastSummaryRefreshTime = Date()
        pendingSummaryRerun = false
        pendingSummaryRerunNeedsGraph = false
        summaryGeneration &+= 1
        let gen = summaryGeneration
        refreshSummaryTask?.cancel()
        isLoadingSummary = true

        let svc = self.service
        refreshSummaryTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let loaded = await svc.loadRepoSummary(for: dir)
            guard !Task.isCancelled, self.summaryGeneration == gen else { return }
            self.isLoadingSummary = false
            if self.summary != loaded {
                self.summary = loaded
            }
            if let loaded {
                let isRootRepo = self.workspaceRootRepoPath.isEmpty || self.workspaceRootRepoPath == loaded.repoRoot
                if isRootRepo {
                    self.workspaceRootRepoPath = loaded.repoRoot
                    self.workspaceRootRepoName = loaded.repoName
                    self.workspaceRootBranchName = loaded.branchName
                    self.workspaceRootHasChanges = loaded.hasChanges
                    self.workspaceRootAhead = loaded.ahead
                    self.workspaceRootBehind = loaded.behind
                    self.workspaceRootUpstream = loaded.upstream
                    self.workspaceSubmodules = loaded.submodules
                }
                if self.repoWatchGitDirs == nil, !self.activeTarget.isRemote {
                    self.updateRepoWatcher()
                }
            }
            self.emitBadgeIfChanged(loaded?.totalChangeCount ?? 0)

            if let selected = self.selectedChangeEntry, let loaded {
                let allEntries = loaded.mergeConflicts + loaded.stagedChanges + loaded.unstagedChanges
                if let updated = allEntries.first(where: { $0.id == selected.id }) {
                    if self.selectedChangeEntry != updated {
                        self.selectedChangeEntry = updated
                    }
                } else {
                    self.selectedChangeEntry = nil
                    self.selectedWorkingTreeDiff = nil
                }
            }

            if alsoRefreshGraph, let root = loaded?.repoRoot {
                self.refreshGraph(repoRoot: root)
            } else if loaded == nil {
                self.commits = []
                self.graphRows = []
                self.hasMoreCommits = false
            }

            if self.pendingSummaryRerun {
                let rerunGraph = self.pendingSummaryRerunNeedsGraph
                self.pendingSummaryRerun = false
                self.pendingSummaryRerunNeedsGraph = false
                if self.isAutoRefreshActive, !self.isAppHidden, !self.isOperating, !self.directoryPath.isEmpty {
                    self.refreshSummary(alsoRefreshGraph: rerunGraph)
                }
            }
        }
    }

    func ensureGraphLoaded() {
        if let root = summary?.repoRoot {
            if graphRows.isEmpty && !isLoadingGraph {
                refreshGraph(repoRoot: root)
            }
        } else if !directoryPath.isEmpty && !isLoadingSummary {
            refreshSummary(alsoRefreshGraph: true)
        }
    }

    func applySearchQuery(_ query: String) {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed != appliedSearchQuery else { return }
        appliedSearchQuery = trimmed
        refreshGraph()
    }

    func refreshGraph(repoRoot: String? = nil) {
        guard let root = repoRoot ?? summary?.repoRoot else { return }
        graphGeneration &+= 1
        let gen = graphGeneration
        let branch = branchFilter.isEmpty ? nil : branchFilter
        let includeRemotes = showRemoteBranches
        let query = appliedSearchQuery
        refreshGraphTask?.cancel()
        isLoadingGraph = true

        let svc = self.service
        refreshGraphTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let loaded = try await svc.loadCommitGraph(
                    repoRoot: root,
                    branchFilter: branch,
                    showRemoteBranches: includeRemotes,
                    searchQuery: query,
                    limit: self.pageSize,
                    skip: 0
                )
                guard !Task.isCancelled, self.graphGeneration == gen else { return }
                // Compute lane topology off the main thread!
                let layout = await Task.detached(priority: .userInitiated) {
                    GitGraphLayoutEngine.computeLayout(commits: loaded)
                }.value
                guard !Task.isCancelled, self.graphGeneration == gen else { return }

                self.commits = loaded
                self.graphRows = layout
                self.hasMoreCommits = loaded.count >= self.pageSize
                self.isLoadingGraph = false

                if let selectedHash = self.selectedCommitHash,
                   let updatedCommit = loaded.first(where: { $0.id == selectedHash }) {
                    self.loadCommitDetail(for: updatedCommit)
                }
            } catch {
                guard !Task.isCancelled, self.graphGeneration == gen else { return }
                self.isLoadingGraph = false
                self.errorMessage = error.localizedDescription
            }
        }
    }

    func loadMoreCommits() {
        guard let root = summary?.repoRoot, !isLoadingGraph, hasMoreCommits else { return }
        let gen = graphGeneration
        let branch = branchFilter.isEmpty ? nil : branchFilter
        let includeRemotes = showRemoteBranches
        let query = appliedSearchQuery
        let skip = commits.count
        let existingCommits = commits
        isLoadingGraph = true

        let svc = self.service
        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let more = try await svc.loadCommitGraph(
                    repoRoot: root,
                    branchFilter: branch,
                    showRemoteBranches: includeRemotes,
                    searchQuery: query,
                    limit: self.pageSize,
                    skip: skip
                )
                guard !Task.isCancelled, self.graphGeneration == gen else { return }
                let (merged, layout) = await Task.detached(priority: .userInitiated) {
                    let existingIds = Set(existingCommits.map(\.id))
                    let uniqueMore = more.filter { !existingIds.contains($0.id) }
                    let combined = existingCommits + uniqueMore
                    return (combined, GitGraphLayoutEngine.computeLayout(commits: combined))
                }.value
                guard !Task.isCancelled, self.graphGeneration == gen else { return }

                self.commits = merged
                self.graphRows = layout
                self.hasMoreCommits = more.count >= self.pageSize
                self.isLoadingGraph = false
            } catch {
                guard !Task.isCancelled, self.graphGeneration == gen else { return }
                self.isLoadingGraph = false
                self.errorMessage = error.localizedDescription
            }
        }
    }

    // MARK: - Selection & Diffs

    func selectWorkingTreeChange(_ entry: GitChangeEntry) {
        selectedChangeEntry = entry
        guard let root = summary?.repoRoot else { return }
        workingDiffTask?.cancel()
        isLoadingWorkingTreeDiff = true

        workingDiffTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let diff = try await self.service.loadWorkingTreeDiff(repoRoot: root, entry: entry)
                guard !Task.isCancelled else { return }
                self.selectedWorkingTreeDiff = diff
                self.isLoadingWorkingTreeDiff = false
            } catch {
                guard !Task.isCancelled else { return }
                self.isLoadingWorkingTreeDiff = false
                self.errorMessage = error.localizedDescription
            }
        }
    }

    func clearWorkingTreeDiff() {
        workingDiffTask?.cancel()
        selectedChangeEntry = nil
        selectedWorkingTreeDiff = nil
        isLoadingWorkingTreeDiff = false
    }

    func selectCommit(_ commit: GitGraphCommit?) {
        guard let commit else {
            detailTask?.cancel()
            commitFileDiffTask?.cancel()
            selectedCommitHash = nil
            selectedCommitDetail = nil
            selectedCommitFilePath = nil
            selectedCommitFileDiff = nil
            return
        }
        if selectedCommitHash == commit.id {
            // Clicking the already-expanded commit toggles it closed (exact vscode-git-graph behavior)
            selectCommit(nil)
            return
        }
        selectedCommitHash = commit.id
        selectedCommitDetail = nil
        selectedCommitFilePath = nil
        selectedCommitFileDiff = nil
        loadCommitDetail(for: commit)
    }

    func selectCommitByHash(_ hash: String) {
        if let found = commits.first(where: { $0.id == hash || $0.shortHash == hash }) {
            selectCommit(found)
        }
    }

    private func loadCommitDetail(for commit: GitGraphCommit) {
        guard let root = summary?.repoRoot else { return }
        detailTask?.cancel()
        isLoadingCommitDetail = true

        detailTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let detail = try await self.service.loadCommitDetail(repoRoot: root, commit: commit)
                guard !Task.isCancelled, self.selectedCommitHash == commit.id else { return }
                self.selectedCommitDetail = detail
                self.isLoadingCommitDetail = false
            } catch {
                guard !Task.isCancelled else { return }
                self.isLoadingCommitDetail = false
                self.errorMessage = error.localizedDescription
            }
        }
    }

    func selectCommitFile(_ filePath: String) {
        guard let root = summary?.repoRoot, let commitHash = selectedCommitHash else { return }
        selectedCommitFilePath = filePath
        commitFileDiffTask?.cancel()
        isLoadingCommitFileDiff = true

        commitFileDiffTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let diff = try await self.service.loadCommitFileDiff(
                    repoRoot: root,
                    commitHash: commitHash,
                    filePath: filePath
                )
                guard !Task.isCancelled,
                      self.selectedCommitHash == commitHash,
                      self.selectedCommitFilePath == filePath else { return }
                self.selectedCommitFileDiff = diff
                self.isLoadingCommitFileDiff = false
            } catch {
                guard !Task.isCancelled else { return }
                self.isLoadingCommitFileDiff = false
                self.errorMessage = error.localizedDescription
            }
        }
    }

    // MARK: - Source Control Actions

    func initRepository() {
        let dir = directoryPath
        guard !dir.isEmpty else { return }
        runOperation(banner: "Initialized Git repository") {
            try await self.service.initRepository(in: dir)
        }
    }

    func stageFile(_ entry: GitChangeEntry) {
        guard let root = summary?.repoRoot else { return }
        runOperation {
            try await self.service.stageFile(repoRoot: root, path: entry.path)
        }
    }

    func stageFiles(_ entries: [GitChangeEntry]) {
        guard let root = summary?.repoRoot, !entries.isEmpty else { return }
        let paths = entries.map(\.path)
        runOperation {
            try await self.service.stageFiles(repoRoot: root, paths: paths)
        }
    }

    func stageAll() {
        guard let root = summary?.repoRoot else { return }
        runOperation {
            try await self.service.stageAll(repoRoot: root)
        }
    }

    func unstageFile(_ entry: GitChangeEntry) {
        guard let root = summary?.repoRoot else { return }
        runOperation {
            try await self.service.unstageFile(repoRoot: root, path: entry.path)
        }
    }

    func unstageFiles(_ entries: [GitChangeEntry]) {
        guard let root = summary?.repoRoot, !entries.isEmpty else { return }
        let paths = entries.map(\.path)
        runOperation {
            try await self.service.unstageFiles(repoRoot: root, paths: paths)
        }
    }

    func unstageAll() {
        guard let root = summary?.repoRoot else { return }
        runOperation {
            try await self.service.unstageAll(repoRoot: root)
        }
    }

    func discardFile(_ entry: GitChangeEntry) {
        guard let root = summary?.repoRoot else { return }
        runOperation(banner: "Discarded changes in \(entry.displayFileName)") {
            try await self.service.discardFile(repoRoot: root, entry: entry)
        }
    }

    func discardFiles(_ entries: [GitChangeEntry], label: String) {
        guard let root = summary?.repoRoot, !entries.isEmpty else { return }
        runOperation(banner: "Discarded changes in \(label)") {
            try await self.service.discardFiles(repoRoot: root, entries: entries)
        }
    }

    func discardAllUnstaged() {
        guard let root = summary?.repoRoot else { return }
        runOperation(banner: "Discarded all unstaged changes") {
            try await self.service.discardAllUnstaged(repoRoot: root)
        }
    }

    func toggleAmend(currentDraft: String) {
        isAmend.toggle()
        if isAmend, currentDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
           let root = summary?.repoRoot {
            Task { @MainActor [weak self] in
                guard let self else { return }
                if let last = await self.service.lastCommitMessage(repoRoot: root) {
                    self.amendSeedMessage = last
                }
            }
        }
    }

    func commit(message: String, andPush: Bool = false, onSuccess: @escaping @MainActor () -> Void = {}) {
        guard let root = summary?.repoRoot else { return }
        let amend = isAmend
        let hasStaged = !(summary?.stagedChanges.isEmpty ?? true)
        let hasUnstaged = !(summary?.unstagedChanges.isEmpty ?? true)

        runOperation(banner: andPush ? "Committed and pushed" : "Committed changes", refreshGraph: true) {
            if !hasStaged && hasUnstaged && !amend {
                try await self.service.stageAll(repoRoot: root)
            }
            try await self.service.commit(repoRoot: root, message: message, amend: amend)
            if andPush {
                try await self.service.push(repoRoot: root)
            }
            await MainActor.run {
                self.isAmend = false
                self.amendSeedMessage = nil
                onSuccess()
            }
        }
    }

    func fetch() {
        guard let root = summary?.repoRoot else { return }
        runOperation(banner: "Fetched remotes", refreshGraph: true) {
            try await self.service.fetch(repoRoot: root)
        }
    }

    func pull() {
        guard let root = summary?.repoRoot else { return }
        runOperation(banner: "Pulled latest changes", refreshGraph: true) {
            try await self.service.pull(repoRoot: root)
        }
    }

    func push() {
        guard let root = summary?.repoRoot else { return }
        runOperation(banner: "Pushed to remote", refreshGraph: true) {
            try await self.service.push(repoRoot: root)
        }
    }

    func checkoutBranch(_ branchName: String) {
        guard let root = summary?.repoRoot else { return }
        runOperation(banner: "Switched to \(branchName)", refreshGraph: true) {
            try await self.service.checkoutBranch(repoRoot: root, branchName: branchName)
        }
    }

    func checkoutCommit(_ hash: String) {
        guard let root = summary?.repoRoot else { return }
        runOperation(banner: "Checked out \(String(hash.prefix(7)))", refreshGraph: true) {
            try await self.service.checkoutCommit(repoRoot: root, hash: hash)
        }
    }

    func createBranch(name: String, startPoint: String? = nil) {
        guard let root = summary?.repoRoot else { return }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        runOperation(banner: "Created branch \(trimmed)", refreshGraph: true) {
            try await self.service.createBranch(repoRoot: root, name: trimmed, startPoint: startPoint)
        }
    }

    func createTag(name: String, commitHash: String) {
        guard let root = summary?.repoRoot else { return }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        runOperation(banner: "Created tag \(trimmed)", refreshGraph: true) {
            try await self.service.createTag(repoRoot: root, name: trimmed, commitHash: commitHash)
        }
    }

    func cherryPick(_ commitHash: String) {
        guard let root = summary?.repoRoot else { return }
        runOperation(banner: "Cherry-picked \(String(commitHash.prefix(7)))", refreshGraph: true) {
            try await self.service.cherryPick(repoRoot: root, commitHash: commitHash)
        }
    }

    func revertCommit(_ commitHash: String) {
        guard let root = summary?.repoRoot else { return }
        runOperation(banner: "Reverted \(String(commitHash.prefix(7)))", refreshGraph: true) {
            try await self.service.revertCommit(repoRoot: root, commitHash: commitHash)
        }
    }

    func resetBranch(to commitHash: String, mode: String) {
        guard let root = summary?.repoRoot else { return }
        runOperation(banner: "Reset (\(mode)) to \(String(commitHash.prefix(7)))", refreshGraph: true) {
            try await self.service.resetBranch(repoRoot: root, commitHash: commitHash, mode: mode)
        }
    }

    func stashPush(message: String? = nil) {
        guard let root = summary?.repoRoot else { return }
        runOperation(banner: "Stashed changes", refreshGraph: true) {
            try await self.service.stashPush(repoRoot: root, message: message)
        }
    }

    func stashPop(refName: String? = nil) {
        guard let root = summary?.repoRoot else { return }
        runOperation(banner: "Popped stash", refreshGraph: true) {
            try await self.service.stashPop(repoRoot: root, refName: refName)
        }
    }

    func stashApply(refName: String) {
        guard let root = summary?.repoRoot else { return }
        runOperation(banner: "Applied \(refName)", refreshGraph: false) {
            try await self.service.stashApply(repoRoot: root, refName: refName)
        }
    }

    func stashDrop(refName: String) {
        guard let root = summary?.repoRoot else { return }
        runOperation(banner: "Dropped \(refName)", refreshGraph: false) {
            try await self.service.stashDrop(repoRoot: root, refName: refName)
        }
    }

    // MARK: - Internal

    private func emitBadgeIfChanged(_ count: Int) {
        guard count != lastBadgeCount else { return }
        lastBadgeCount = count
        onBadgeCountChange?(count)
    }

    private func runOperation(
        banner: String? = nil,
        refreshGraph: Bool = false,
        operation: @escaping @Sendable () async throws -> Void
    ) {
        guard !isOperating else { return }
        isOperating = true
        errorMessage = nil

        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                try await operation()
                self.isOperating = false
                if let banner {
                    self.showBanner(banner)
                }
                self.refreshSummary(alsoRefreshGraph: refreshGraph || !self.graphRows.isEmpty)
            } catch {
                self.isOperating = false
                self.errorMessage = error.localizedDescription
            }
        }
    }

    private func showBanner(_ text: String) {
        statusBanner = text
        bannerDismissTask?.cancel()
        bannerDismissTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(3))
            guard !Task.isCancelled else { return }
            if self?.statusBanner == text {
                self?.statusBanner = nil
            }
        }
    }
}
