import AppKit
import CmuxFoundation
import SwiftUI

struct GitGraphView: View {
    @ObservedObject var store: GitSourceControlStore
    let onOpenFilePreview: (String) -> Void
    var onOpenDiffTab: ((String, String, String?, @escaping @Sendable () async throws -> GitFileDiff) -> Void)?
    var onSwitchToSourceControl: (() -> Void)?

    @ObservedObject private var fontScale = CmuxSidebarFontScaleObserver.shared
    @AppStorage("gitGraph.commitFilesViewAsTree") private var commitFilesViewAsTree = true
    @State private var branchSheetTargetHash: String?
    @State private var newBranchName: String = ""
    @State private var tagSheetTargetHash: String?
    @State private var newTagName: String = ""
    @State private var pendingReset: (hash: String, mode: String)?
    @State private var isUncommittedExpanded = false

    var body: some View {
        VStack(spacing: 0) {
            if let summary = store.summary {
                GitGraphToolbarView(
                    summary: summary,
                    rootRepoPath: store.workspaceRootRepoPath.isEmpty ? summary.repoRoot : store.workspaceRootRepoPath,
                    rootRepoName: store.workspaceRootRepoName.isEmpty ? summary.repoName : store.workspaceRootRepoName,
                    submodules: store.workspaceSubmodules,
                    branchFilter: store.branchFilter,
                    showRemoteBranches: store.showRemoteBranches,
                    isLoading: store.isLoadingGraph || store.isOperating,
                    isOperating: store.isOperating,
                    onSelectRepoPath: { path in
                        store.selectRepository(path: path, loadGraph: true)
                    },
                    onSelectBranchFilter: { branch in
                        store.branchFilter = branch
                        store.refreshGraph()
                    },
                    onToggleRemoteBranches: { show in
                        store.showRemoteBranches = show
                        store.refreshGraph()
                    },
                    onApplySearch: { query in
                        store.applySearchQuery(query)
                    },
                    onFetch: { store.fetch() },
                    onRefresh: { store.refreshAll() }
                )
                bannerArea
                GitGraphTableRepresentable(
                    rows: store.graphRows,
                    summary: summary,
                    selectedCommitHash: store.selectedCommitHash,
                    selectedCommitDetail: store.selectedCommitDetail,
                    isLoadingCommitDetail: store.isLoadingCommitDetail,
                    isUncommittedExpanded: isUncommittedExpanded,
                    commitFilesViewAsTree: commitFilesViewAsTree,
                    hasMoreCommits: store.hasMoreCommits,
                    fontRevision: fontScale.revision,
                    onSelectCommit: { commit in
                        isUncommittedExpanded = false
                        store.selectCommit(commit)
                    },
                    onSelectCommitByHash: { hash in
                        isUncommittedExpanded = false
                        store.selectCommitByHash(hash)
                    },
                    onCloseCommitDetails: {
                        store.selectCommit(nil)
                    },
                    onCloseUncommittedDetails: {
                        isUncommittedExpanded = false
                    },
                    onToggleFilesViewMode: { asTree in
                        commitFilesViewAsTree = asTree
                    },
                    onOpenCommitFileDiff: { commitHash, filePath in
                        let short = String(commitHash.prefix(8))
                        let fileName = (filePath as NSString).lastPathComponent
                        let fullPath = (summary.repoRoot as NSString).appendingPathComponent(filePath)
                        let repoRoot = summary.repoRoot
                        let service = store.currentService
                        onOpenDiffTab?(
                            "commit:\(repoRoot):\(commitHash):\(filePath)",
                            "\(fileName) (\(short))",
                            fullPath
                        ) {
                            try await service.loadCommitFileDiff(
                                repoRoot: repoRoot,
                                commitHash: commitHash,
                                filePath: filePath
                            )
                        }
                    },
                    onOpenCommitFullDiff: { commit in
                        let repoRoot = summary.repoRoot
                        let service = store.currentService
                        onOpenDiffTab?(
                            "commit-full:\(repoRoot):\(commit.id)",
                            "Commit \(commit.shortHash)",
                            nil
                        ) {
                            try await service.loadCommitFullDiff(
                                repoRoot: repoRoot,
                                commitHash: commit.id
                            )
                        }
                    },
                    onOpenWorkingTreeDiff: { entry in
                        let fileName = (entry.path as NSString).lastPathComponent
                        let fullPath = (summary.repoRoot as NSString).appendingPathComponent(entry.path)
                        let repoRoot = summary.repoRoot
                        let service = store.currentService
                        let suffix = entry.section == .staged ? "Index" : "Working Tree"
                        onOpenDiffTab?(
                            "wt:\(repoRoot):\(entry.id)",
                            "\(fileName) (\(suffix))",
                            fullPath
                        ) {
                            try await service.loadWorkingTreeDiff(
                                repoRoot: repoRoot,
                                entry: entry
                            )
                        }
                    },
                    onOpenSourceControl: onSwitchToSourceControl,
                    onClickUncommitted: {
                        if isUncommittedExpanded {
                            isUncommittedExpanded = false
                        } else {
                            store.selectCommit(nil)
                            isUncommittedExpanded = true
                        }
                    },
                    onLoadMore: {
                        store.loadMoreCommits()
                    },
                    onCreateBranch: { hash in
                        newBranchName = ""
                        branchSheetTargetHash = hash
                    },
                    onCreateTag: { hash in
                        newTagName = ""
                        tagSheetTargetHash = hash
                    },
                    onCheckoutCommit: { hash in
                        store.checkoutCommit(hash)
                    },
                    onCherryPick: { hash in
                        store.cherryPick(hash)
                    },
                    onRevertCommit: { hash in
                        store.revertCommit(hash)
                    },
                    onResetBranch: { hash, mode in
                        pendingReset = (hash, mode)
                    }
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if store.isLoadingSummary {
                VStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("Loading Git Graph…")
                        .cmuxSidebarFont(size: 12.5, sidebarScale: fontScale.sidebarScale)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                emptyRepoView
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onAppear {
            store.ensureGraphLoaded()
        }
        .sheet(isPresented: Binding(
            get: { branchSheetTargetHash != nil },
            set: { if !$0 { branchSheetTargetHash = nil } }
        )) {
            createBranchSheet
        }
        .sheet(isPresented: Binding(
            get: { tagSheetTargetHash != nil },
            set: { if !$0 { tagSheetTargetHash = nil } }
        )) {
            createTagSheet
        }
        .confirmationDialog(
            "Reset Current Branch?",
            isPresented: Binding(
                get: { pendingReset != nil },
                set: { if !$0 { pendingReset = nil } }
            ),
            titleVisibility: .visible
        ) {
            Button("Reset", role: .destructive) {
                if let reset = pendingReset {
                    store.resetBranch(to: reset.hash, mode: reset.mode)
                }
                pendingReset = nil
            }
            Button("Cancel", role: .cancel) {
                pendingReset = nil
            }
        } message: {
            if let reset = pendingReset {
                Text("Reset current branch (--\(reset.mode)) to commit \(String(reset.hash.prefix(8)))?")
            }
        }
    }

    @ViewBuilder
    private var bannerArea: some View {
        if let error = store.errorMessage {
            HStack(spacing: 6) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 10.5))
                    .foregroundStyle(.red)
                Text(error)
                    .cmuxSidebarFont(size: 11, sidebarScale: fontScale.sidebarScale)
                    .lineLimit(2)
                Spacer()
                Button { store.errorMessage = nil } label: {
                    Image(systemName: "xmark").font(.system(size: 9))
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(Color.red.opacity(0.12))
        } else if let status = store.statusBanner {
            HStack(spacing: 6) {
                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: 10.5))
                    .foregroundStyle(Color(red: 0.35, green: 0.78, blue: 0.45))
                Text(status)
                    .cmuxSidebarFont(size: 11, sidebarScale: fontScale.sidebarScale)
                    .lineLimit(1)
                Spacer()
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 4)
            .background(Color.green.opacity(0.10))
        }
    }

    // MARK: - Empty & Sheets

    private var emptyRepoView: some View {
        VStack(spacing: 10) {
            VSCodeGitGraphIcon(size: 28, lineWidth: 1.6)
                .foregroundStyle(.secondary.opacity(0.6))
            Text("No Git Repository")
                .cmuxSidebarFont(size: 13, weight: .semibold, sidebarScale: fontScale.sidebarScale)
            Text("Open a Git repository workspace to view the commit graph.")
                .cmuxSidebarFont(size: 12, sidebarScale: fontScale.sidebarScale)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var createBranchSheet: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Create Branch at \(String((branchSheetTargetHash ?? "").prefix(8)))")
                .font(.headline)
            TextField("Branch name", text: $newBranchName)
                .textFieldStyle(.roundedBorder)
                .frame(width: 280)
                .onSubmit { submitCreateBranch() }
            HStack {
                Spacer()
                Button("Cancel") { branchSheetTargetHash = nil }
                    .keyboardShortcut(.cancelAction)
                Button("Create") { submitCreateBranch() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(newBranchName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(16)
    }

    private var createTagSheet: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Create Tag at \(String((tagSheetTargetHash ?? "").prefix(8)))")
                .font(.headline)
            TextField("Tag name (e.g. v1.0.0)", text: $newTagName)
                .textFieldStyle(.roundedBorder)
                .frame(width: 280)
                .onSubmit { submitCreateTag() }
            HStack {
                Spacer()
                Button("Cancel") { tagSheetTargetHash = nil }
                    .keyboardShortcut(.cancelAction)
                Button("Create") { submitCreateTag() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(newTagName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(16)
    }

    private func submitCreateBranch() {
        guard let target = branchSheetTargetHash else { return }
        let name = newBranchName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return }
        branchSheetTargetHash = nil
        store.createBranch(name: name, startPoint: target)
    }

    private func submitCreateTag() {
        guard let target = tagSheetTargetHash else { return }
        let name = newTagName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return }
        tagSheetTargetHash = nil
        store.createTag(name: name, commitHash: target)
    }
}

// MARK: - Exact `vscode-git-graph` Top Toolbar

private struct GitGraphToolbarView: View {
    let summary: GitRepoSummary
    let rootRepoPath: String
    let rootRepoName: String
    let submodules: [GitSubmoduleInfo]
    let branchFilter: String
    let showRemoteBranches: Bool
    let isLoading: Bool
    let isOperating: Bool
    let onSelectRepoPath: (String) -> Void
    let onSelectBranchFilter: (String) -> Void
    let onToggleRemoteBranches: (Bool) -> Void
    let onApplySearch: (String) -> Void
    let onFetch: () -> Void
    let onRefresh: () -> Void

    @ObservedObject private var fontScale = CmuxSidebarFontScaleObserver.shared
    @State private var showSearchBar = false
    @State private var searchDraft: String = ""

    var body: some View {
        let scale = fontScale.sidebarScale
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Spacer(minLength: 4)

                HStack(spacing: 6) {
                    Text("Repo:")
                        .cmuxSidebarFont(size: 11.5, weight: .semibold, sidebarScale: scale)
                        .foregroundStyle(.primary)
                    VSCodePopupMenuButton(items: {
                        var menuItems: [VSCodePopupMenuItem] = [
                            .item(rootRepoName, isSelected: summary.repoRoot == rootRepoPath) {
                                onSelectRepoPath(rootRepoPath)
                            }
                        ]
                        if !submodules.isEmpty {
                            menuItems.append(.separator)
                            for sub in submodules {
                                let subPath = (rootRepoPath as NSString).appendingPathComponent(sub.path)
                                menuItems.append(.item(sub.name, isSelected: summary.repoRoot == subPath) {
                                    onSelectRepoPath(subPath)
                                })
                            }
                        }
                        return menuItems
                    }) {
                        dropdownLabel(text: summary.repoName, width: CmuxSidebarFontScaleObserver.scaledSize(120), sidebarScale: scale)
                    }
                }

                HStack(spacing: 6) {
                    Text("Branches:")
                        .cmuxSidebarFont(size: 11.5, weight: .semibold, sidebarScale: scale)
                        .foregroundStyle(.primary)
                    VSCodePopupMenuButton(items: {
                        var menuItems: [VSCodePopupMenuItem] = [
                            .item("Show All", isSelected: branchFilter.isEmpty) {
                                onSelectBranchFilter("")
                            }
                        ]
                        if !summary.localBranches.isEmpty {
                            menuItems.append(.separator)
                            menuItems.append(.header("Local Branches"))
                            for branch in summary.localBranches {
                                let name = branch.name
                                menuItems.append(.item(name, isSelected: branchFilter == name) {
                                    onSelectBranchFilter(name)
                                })
                            }
                        }
                        if showRemoteBranches && !summary.remoteBranches.isEmpty {
                            menuItems.append(.separator)
                            menuItems.append(.header("Remote Branches"))
                            for branch in summary.remoteBranches.prefix(30) {
                                let name = branch.name
                                menuItems.append(.item(name, isSelected: branchFilter == name) {
                                    onSelectBranchFilter(name)
                                })
                            }
                        }
                        return menuItems
                    }) {
                        dropdownLabel(text: branchFilter.isEmpty ? "Show All" : branchFilter, width: CmuxSidebarFontScaleObserver.scaledSize(120), sidebarScale: scale)
                    }
                }

                Button {
                    onToggleRemoteBranches(!showRemoteBranches)
                } label: {
                    HStack(spacing: 5) {
                        ZStack {
                            RoundedRectangle(cornerRadius: 3)
                                .fill(Color(nsColor: .controlBackgroundColor))
                                .frame(width: 14, height: 14)
                                .overlay(
                                    RoundedRectangle(cornerRadius: 3)
                                        .strokeBorder(Color.primary.opacity(0.28), lineWidth: 0.9)
                                )
                            if showRemoteBranches {
                                Image(systemName: "checkmark")
                                    .font(.system(size: 9, weight: .bold))
                                    .foregroundStyle(.primary)
                            }
                        }
                        Text("Show Remote Branches")
                            .cmuxSidebarFont(size: 11.5, weight: .semibold, sidebarScale: scale)
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                    }
                    .padding(.horizontal, 6)
                    .padding(.vertical, 3)
                    .contentShape(Rectangle())
                }
                .buttonStyle(VSCodeIconButtonStyle())

                Spacer(minLength: 4)

                HStack(spacing: 4) {
                    Button {
                        showSearchBar.toggle()
                        if !showSearchBar && !searchDraft.isEmpty {
                            searchDraft = ""
                            onApplySearch("")
                        }
                    } label: {
                        Image(systemName: "magnifyingglass")
                            .cmuxSidebarFont(size: 12, weight: .medium, sidebarScale: scale)
                            .foregroundStyle(showSearchBar ? VSCodeGitPalette.primaryBlue : .primary.opacity(0.75))
                            .frame(width: 24, height: 24)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(VSCodeIconButtonStyle())
                    .help("Find Commits")

                    Button(action: onFetch) {
                        Image(systemName: "arrow.down.circle")
                            .cmuxSidebarFont(size: 12.5, weight: .medium, sidebarScale: scale)
                            .foregroundStyle(.primary.opacity(0.75))
                            .frame(width: 24, height: 24)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(VSCodeIconButtonStyle())
                    .help("Fetch from Remotes")
                    .disabled(isOperating)

                    Button(action: onRefresh) {
                        if isLoading {
                            ProgressView()
                                .controlSize(.mini)
                                .frame(width: 24, height: 24)
                        } else {
                            Image(systemName: "arrow.clockwise")
                                .cmuxSidebarFont(size: 12.5, weight: .semibold, sidebarScale: scale)
                                .foregroundStyle(.primary.opacity(0.85))
                                .frame(width: 24, height: 24)
                                .contentShape(Rectangle())
                        }
                    }
                    .buttonStyle(VSCodeIconButtonStyle())
                    .help("Refresh")
                }
            }
            .padding(.horizontal, 12)
            .frame(height: max(32, CmuxSidebarFontScaleObserver.scaledSize(36)))

            if showSearchBar {
                Divider()
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass")
                        .cmuxSidebarFont(size: 11, sidebarScale: scale)
                        .foregroundStyle(.secondary)
                    TextField("Search commit messages… (Press Enter)", text: $searchDraft)
                        .textFieldStyle(.plain)
                        .cmuxSidebarFont(size: 11.5, sidebarScale: scale)
                        .onSubmit {
                            onApplySearch(searchDraft)
                        }
                    if !searchDraft.isEmpty {
                        Button {
                            searchDraft = ""
                            onApplySearch("")
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .cmuxSidebarFont(size: 11, sidebarScale: scale)
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 12)
                .frame(height: max(26, CmuxSidebarFontScaleObserver.scaledSize(28)))
                .background(Color.primary.opacity(0.03))
            }
        }
    }

    private func dropdownLabel(text: String, width: CGFloat, sidebarScale: CGFloat) -> some View {
        HStack(spacing: 6) {
            Text(text)
                .cmuxSidebarFont(size: 11.5, sidebarScale: sidebarScale)
                .foregroundStyle(.primary)
                .lineLimit(1)
                .truncationMode(.tail)
            Spacer(minLength: 4)
            Image(systemName: "arrowtriangle.down.fill")
                .cmuxSidebarFont(size: 6.5, sidebarScale: sidebarScale)
                .foregroundStyle(.primary.opacity(0.68))
        }
        .padding(.horizontal, 8)
        .frame(width: width, height: max(20, CmuxSidebarFontScaleObserver.scaledSize(22)))
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 4))
        .overlay(
            RoundedRectangle(cornerRadius: 4)
                .strokeBorder(Color.primary.opacity(0.22), lineWidth: 0.85)
        )
        .contentShape(Rectangle())
    }
}

// MARK: - Inline Commit Details View (matches vscode-git-graph expanded row 1:1)

private struct GitInlineCommitDetailsView: View {
    let commit: GitGraphCommit
    let detail: GitCommitDetail?
    let isLoading: Bool
    let viewAsTree: Bool
    let onSelectParent: (String) -> Void
    let onOpenFileDiff: (String) -> Void
    let onOpenFullDiff: () -> Void
    let onToggleViewAsTree: (Bool) -> Void
    let onClose: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @ObservedObject private var fontScale = CmuxSidebarFontScaleObserver.shared
    @State private var collapsedFolders: Set<String> = []

    var body: some View {
        let scale = fontScale.sidebarScale
        HStack(spacing: 0) {
            // Left: Commit metadata + commit message
            ScrollView {
                VStack(alignment: .leading, spacing: 4) {
                    metadataRow(label: "Commit:", scale: scale) {
                        Text(commit.id)
                            .cmuxSidebarFont(size: 12, sidebarScale: scale)
                            .textSelection(.enabled)
                            .onTapGesture {
                                NSPasteboard.general.clearContents()
                                NSPasteboard.general.setString(commit.id, forType: .string)
                            }
                            .help("Click to copy full commit hash")
                    }

                    if !commit.parents.isEmpty {
                        metadataRow(label: "Parents:", scale: scale) {
                            VStack(alignment: .leading, spacing: 2) {
                                ForEach(commit.parents, id: \.self) { parent in
                                    Button {
                                        onSelectParent(parent)
                                    } label: {
                                        Text(parent)
                                            .cmuxSidebarFont(size: 12, sidebarScale: scale)
                                            .underline()
                                            .foregroundStyle(VSCodeGitPalette.primaryBlue)
                                            .lineLimit(1)
                                            .truncationMode(.middle)
                                            .padding(.horizontal, 2)
                                    }
                                    .buttonStyle(VSCodeIconButtonStyle(cornerRadius: 3))
                                }
                            }
                        }
                    }

                    metadataRow(label: "Author:", scale: scale) {
                        HStack(spacing: 3) {
                            Text(commit.authorName)
                                .cmuxSidebarFont(size: 12, sidebarScale: scale)
                            if !commit.authorEmail.isEmpty {
                                Text("<\(commit.authorEmail)>")
                                    .cmuxSidebarFont(size: 12, sidebarScale: scale)
                                    .foregroundStyle(VSCodeGitPalette.primaryBlue)
                                    .lineLimit(1)
                            }
                        }
                    }

                    metadataRow(label: "Committer:", scale: scale) {
                        HStack(spacing: 3) {
                            Text(commit.committerName)
                                .cmuxSidebarFont(size: 12, sidebarScale: scale)
                            if !commit.committerEmail.isEmpty {
                                Text("<\(commit.committerEmail)>")
                                    .cmuxSidebarFont(size: 12, sidebarScale: scale)
                                    .foregroundStyle(VSCodeGitPalette.primaryBlue)
                                    .lineLimit(1)
                            }
                        }
                    }

                    metadataRow(label: "Date:", scale: scale) {
                        Text(commit.fullDate)
                            .cmuxSidebarFont(size: 12, sidebarScale: scale)
                    }

                    Spacer().frame(height: 10)

                    Text(commit.body.isEmpty ? commit.subject : "\(commit.subject)\n\n\(commit.body)")
                        .cmuxSidebarFont(size: 12, sidebarScale: scale)
                        .foregroundStyle(.primary)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 10)
            }
            .frame(maxWidth: .infinity)

            Divider().opacity(0.35)

            // Middle-right: Changed files tree or list (click file -> standalone Diff window)
            Group {
                if isLoading && detail == nil {
                    VStack(spacing: 6) {
                        ProgressView().controlSize(.small)
                        Text("Loading changed files…")
                            .cmuxSidebarFont(size: 11.5, sidebarScale: scale)
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if let detail {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 1) {
                            if viewAsTree {
                                let rows = CommitFileTreeBuilder.visibleRows(
                                    files: detail.files,
                                    collapsedIds: collapsedFolders
                                )
                                ForEach(rows) { row in
                                    switch row.kind {
                                    case .folder(let id, let name):
                                        let isExpanded = !collapsedFolders.contains(id)
                                        CommitFileTreeFolderRow(
                                            name: name,
                                            depth: row.depth,
                                            isExpanded: isExpanded,
                                            sidebarScale: scale
                                        ) {
                                            if isExpanded {
                                                collapsedFolders.insert(id)
                                            } else {
                                                collapsedFolders.remove(id)
                                            }
                                        }
                                    case .file(let file):
                                        CommitFileItemRow(
                                            file: file,
                                            depth: row.depth,
                                            showsDirectory: false,
                                            colorScheme: colorScheme,
                                            sidebarScale: scale
                                        ) {
                                            onOpenFileDiff(file.path)
                                        }
                                    }
                                }
                            } else {
                                ForEach(detail.files) { file in
                                    CommitFileItemRow(
                                        file: file,
                                        depth: 0,
                                        showsDirectory: true,
                                        colorScheme: colorScheme,
                                        sidebarScale: scale
                                    ) {
                                        onOpenFileDiff(file.path)
                                    }
                                }
                            }
                        }
                        .padding(.vertical, 8)
                        .padding(.horizontal, 8)
                    }
                } else {
                    Text("No changed files")
                        .cmuxSidebarFont(size: 11.5, sidebarScale: scale)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .frame(maxWidth: .infinity)

            // Far-right vertical action strip (exact vscode-git-graph controls: X, <Q>, Tree, List)
            VStack(spacing: 4) {
                Button(action: onClose) {
                    Image(systemName: "xmark")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.primary.opacity(0.78))
                        .frame(width: 24, height: 24)
                        .contentShape(Rectangle())
                }
                .buttonStyle(VSCodeIconButtonStyle())
                .help("Close Commit Details")

                Button(action: onOpenFullDiff) {
                    Image(systemName: "doc.text.magnifyingglass")
                        .font(.system(size: 12, weight: .regular))
                        .foregroundStyle(.primary.opacity(0.75))
                        .frame(width: 24, height: 24)
                        .contentShape(Rectangle())
                }
                .buttonStyle(VSCodeIconButtonStyle())
                .help("Open Full Commit Diff")

                Button {
                    onToggleViewAsTree(true)
                } label: {
                    Image(systemName: "list.bullet.indent")
                        .font(.system(size: 12, weight: .regular))
                        .foregroundStyle(viewAsTree ? Color.primary : Color.secondary.opacity(0.65))
                        .frame(width: 24, height: 24)
                        .background(
                            viewAsTree ? Color.primary.opacity(0.10) : Color.clear,
                            in: RoundedRectangle(cornerRadius: 4)
                        )
                        .contentShape(Rectangle())
                }
                .buttonStyle(VSCodeIconButtonStyle())
                .help("File Tree View")

                Button {
                    onToggleViewAsTree(false)
                } label: {
                    Image(systemName: "list.bullet")
                        .font(.system(size: 12, weight: .regular))
                        .foregroundStyle(!viewAsTree ? Color.primary : Color.secondary.opacity(0.65))
                        .frame(width: 24, height: 24)
                        .background(
                            !viewAsTree ? Color.primary.opacity(0.10) : Color.clear,
                            in: RoundedRectangle(cornerRadius: 4)
                        )
                        .contentShape(Rectangle())
                }
                .buttonStyle(VSCodeIconButtonStyle())
                .help("File List View")

                Spacer(minLength: 0)
            }
            .padding(.top, 8)
            .padding(.horizontal, 4)
            .frame(width: 32)
            .background(Color.primary.opacity(0.03))
        }
        .background(Color.primary.opacity(0.025))
        .overlay(alignment: .top) {
            Rectangle().fill(Color.primary.opacity(0.10)).frame(height: 0.75)
        }
        .overlay(alignment: .bottom) {
            Rectangle().fill(Color.primary.opacity(0.10)).frame(height: 0.75)
        }
    }

    private func metadataRow<Content: View>(
        label: String,
        scale: CGFloat,
        @ViewBuilder content: () -> Content
    ) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 5) {
            Text(label)
                .cmuxSidebarFont(size: 12, weight: .bold, sidebarScale: scale)
                .foregroundStyle(.primary)
            content()
        }
    }
}

private struct CommitFileTreeFolderRow: View {
    let name: String
    let depth: Int
    let isExpanded: Bool
    let sidebarScale: CGFloat
    let onToggle: () -> Void

    @State private var isHovered = false

    var body: some View {
        HStack(spacing: 6) {
            VSCodeFolderIconView(
                folderName: name,
                isExpanded: isExpanded,
                size: CmuxSidebarFontScaleObserver.scaledSize(15.5)
            )
            Text(name)
                .cmuxSidebarFont(size: 12, weight: .medium, sidebarScale: sidebarScale)
                .foregroundStyle(.primary)
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer(minLength: 4)
        }
        .padding(.leading, 6 + CGFloat(depth) * 16)
        .padding(.trailing, 8)
        .frame(height: max(20, CmuxSidebarFontScaleObserver.scaledSize(22)))
        .background(isHovered ? Color.primary.opacity(0.06) : Color.clear, in: RoundedRectangle(cornerRadius: 3))
        .animation(.easeOut(duration: 0.10), value: isHovered)
        .contentShape(Rectangle())
        .vscodePointingHandHover { isHovered = $0 }
        .onTapGesture(perform: onToggle)
    }
}

private struct CommitFileItemRow: View {
    let file: GitCommitFileChange
    let depth: Int
    let showsDirectory: Bool
    let colorScheme: ColorScheme
    let sidebarScale: CGFloat
    let onOpenDiff: () -> Void

    @State private var isHovered = false

    var body: some View {
        let nameColor = VSCodeGitPalette.statusColor(for: file.status, scheme: colorScheme)
        let addColor = colorScheme == .dark
            ? Color(red: 0.45, green: 0.79, blue: 0.57)
            : Color(red: 0.30, green: 0.52, blue: 0.14)
        let delColor = colorScheme == .dark
            ? Color(red: 0.94, green: 0.38, blue: 0.38)
            : Color(red: 0.72, green: 0.16, blue: 0.15)

        HStack(spacing: 6) {
            VSCodeFileIconView(
                fileName: file.displayFileName,
                size: CmuxSidebarFontScaleObserver.scaledSize(15)
            )

            Text(file.displayFileName)
                .cmuxSidebarFont(size: 12, sidebarScale: sidebarScale)
                .foregroundStyle(nameColor)
                .lineLimit(1)

            if showsDirectory && !file.displayDirectory.isEmpty {
                Text(file.displayDirectory)
                    .cmuxSidebarFont(size: 11, sidebarScale: sidebarScale)
                    .foregroundStyle(.secondary.opacity(0.75))
                    .lineLimit(1)
                    .truncationMode(.middle)
            }

            if let add = file.additions, let del = file.deletions, (add > 0 || del > 0) {
                HStack(spacing: 2) {
                    Text("(").foregroundStyle(.secondary)
                    Text("+\(add)").foregroundStyle(addColor)
                    Text("|").foregroundStyle(.secondary.opacity(0.7))
                    Text("-\(del)").foregroundStyle(delColor)
                    Text(")").foregroundStyle(.secondary)
                }
                .cmuxSidebarFont(size: 11.5, sidebarScale: sidebarScale, monospacedDigit: true)
            }

            Spacer(minLength: 4)
        }
        .padding(.leading, 6 + CGFloat(depth) * 16)
        .padding(.trailing, 8)
        .frame(height: max(20, CmuxSidebarFontScaleObserver.scaledSize(22)))
        .background(isHovered ? Color.primary.opacity(0.07) : Color.clear, in: RoundedRectangle(cornerRadius: 3))
        .animation(.easeOut(duration: 0.10), value: isHovered)
        .contentShape(Rectangle())
        .vscodePointingHandHover { isHovered = $0 }
        .onTapGesture {
            if (NSApp.currentEvent?.clickCount ?? 1) >= 2 {
                FilePreviewOpenIntentCoordinator.shared.markNextOpenPinned()
            } else {
                FilePreviewOpenIntentCoordinator.shared.markNextOpenPreview()
            }
            onOpenDiff()
        }
        .help("Click to open diff for \(file.path)")
    }
}

private enum CommitFileTreeBuilder {
    struct Row: Identifiable {
        enum Kind {
            case folder(id: String, name: String)
            case file(GitCommitFileChange)
        }
        let id: String
        let depth: Int
        let kind: Kind
    }

    private final class MutableDir {
        let name: String
        let fullPath: String
        var dirs: [String: MutableDir] = [:]
        var files: [GitCommitFileChange] = []
        init(name: String, fullPath: String) {
            self.name = name
            self.fullPath = fullPath
        }
    }

    static func visibleRows(files: [GitCommitFileChange], collapsedIds: Set<String>) -> [Row] {
        let root = MutableDir(name: "", fullPath: "")
        for file in files {
            let parts = file.path.split(separator: "/").map(String.init)
            guard parts.count > 1 else {
                root.files.append(file)
                continue
            }
            var cur = root
            var running = ""
            for dir in parts.dropLast() {
                running = running.isEmpty ? dir : "\(running)/\(dir)"
                if let existing = cur.dirs[dir] {
                    cur = existing
                } else {
                    let next = MutableDir(name: dir, fullPath: running)
                    cur.dirs[dir] = next
                    cur = next
                }
            }
            cur.files.append(file)
        }

        var rows: [Row] = []
        func emit(_ dir: MutableDir, depth: Int) {
            for child in dir.dirs.values.sorted(by: { $0.name.localizedStandardCompare($1.name) == .orderedAscending }) {
                var name = child.name
                var leaf = child
                while leaf.files.isEmpty && leaf.dirs.count == 1, let only = leaf.dirs.values.first {
                    name += " / \(only.name)"
                    leaf = only
                }
                let folderId = "dir:\(leaf.fullPath)"
                rows.append(Row(id: folderId, depth: depth, kind: .folder(id: folderId, name: name)))
                if !collapsedIds.contains(folderId) {
                    emit(leaf, depth: depth + 1)
                }
            }
            for file in dir.files.sorted(by: { $0.displayFileName.localizedStandardCompare($1.displayFileName) == .orderedAscending }) {
                rows.append(Row(id: "file:\(file.path)", depth: depth, kind: .file(file)))
            }
        }
        emit(root, depth: 0)
        return rows
    }
}

// MARK: - Native AppKit NSTableView + Exact `vscode-git-graph` CoreGraphics Renderer

private enum GitGraphTableRowKind {
    case uncommitted(totalCount: Int, formattedNow: String)
    case uncommittedDetails(summary: GitRepoSummary)
    case commit(GitGraphRowLayout, followedByDetails: Bool)
    case commitDetails(commit: GitGraphCommit, outgoingRails: [GitGraphRail], detail: GitCommitDetail?, isLoading: Bool)
    case loadMore
}

private enum GitGraphColumnMetrics {
    static var rowHeight: CGFloat { max(24, ceil(CmuxSidebarFontScaleObserver.scaledSize(26))) }
    static var headerHeight: CGFloat { max(26, ceil(CmuxSidebarFontScaleObserver.scaledSize(28))) }
    static var detailsRowHeight: CGFloat { max(240, ceil(CmuxSidebarFontScaleObserver.scaledSize(280))) }
    static let laneSpacing: CGFloat = 14
    static let leadingPad: CGFloat = 10
    static var dateWidth: CGFloat { ceil(CmuxSidebarFontScaleObserver.scaledSize(134)) }
    static var authorWidth: CGFloat { ceil(CmuxSidebarFontScaleObserver.scaledSize(120)) }
    static var commitWidth: CGFloat { ceil(CmuxSidebarFontScaleObserver.scaledSize(84)) }

    struct Layout {
        let graphWidth: CGFloat
        let showDate: Bool
        let showAuthor: Bool
        let showCommit: Bool
        let descX: CGFloat
        let descWidth: CGFloat
        let dateX: CGFloat
        let authorX: CGFloat
        let commitX: CGFloat
    }

    static func compute(totalWidth w: CGFloat, graphWidth: CGFloat) -> Layout {
        let cW = commitWidth
        let aW = authorWidth
        let dW = dateWidth
        let showCommit = w >= max(400, graphWidth + cW + 180)
        let showDate = w >= max(540, graphWidth + cW + dW + 200)
        let showAuthor = w >= max(680, graphWidth + cW + dW + aW + 220)

        var rightX = w
        var commitX: CGFloat = w
        var authorX: CGFloat = w
        var dateX: CGFloat = w

        if showCommit {
            rightX -= cW
            commitX = rightX
        }
        if showAuthor {
            rightX -= aW
            authorX = rightX
        }
        if showDate {
            rightX -= dW
            dateX = rightX
        }

        let descX = graphWidth
        let descWidth = max(40, rightX - descX)

        return Layout(
            graphWidth: graphWidth,
            showDate: showDate,
            showAuthor: showAuthor,
            showCommit: showCommit,
            descX: descX,
            descWidth: descWidth,
            dateX: dateX,
            authorX: authorX,
            commitX: commitX
        )
    }
}

private struct GitGraphTableRepresentable: NSViewRepresentable {
    let rows: [GitGraphRowLayout]
    let summary: GitRepoSummary
    let selectedCommitHash: String?
    let selectedCommitDetail: GitCommitDetail?
    let isLoadingCommitDetail: Bool
    let isUncommittedExpanded: Bool
    let commitFilesViewAsTree: Bool
    let hasMoreCommits: Bool
    let fontRevision: UInt64
    let onSelectCommit: (GitGraphCommit?) -> Void
    let onSelectCommitByHash: (String) -> Void
    let onCloseCommitDetails: () -> Void
    let onCloseUncommittedDetails: () -> Void
    let onToggleFilesViewMode: (Bool) -> Void
    let onOpenCommitFileDiff: (String, String) -> Void
    let onOpenCommitFullDiff: (GitGraphCommit) -> Void
    let onOpenWorkingTreeDiff: (GitChangeEntry) -> Void
    let onOpenSourceControl: (() -> Void)?
    let onClickUncommitted: () -> Void
    let onLoadMore: () -> Void
    let onCreateBranch: (String) -> Void
    let onCreateTag: (String) -> Void
    let onCheckoutCommit: (String) -> Void
    let onCherryPick: (String) -> Void
    let onRevertCommit: (String) -> Void
    let onResetBranch: (String, String) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    func makeNSView(context: Context) -> NSView {
        let container = GitGraphTableContainerView(coordinator: context.coordinator)
        context.coordinator.container = container
        context.coordinator.updateData(from: self)
        return container
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        context.coordinator.parent = self
        context.coordinator.updateData(from: self)
    }

    @MainActor
    final class Coordinator: NSObject, NSTableViewDataSource, NSTableViewDelegate, NSMenuDelegate {
        var parent: GitGraphTableRepresentable
        weak var container: GitGraphTableContainerView?
        private(set) var items: [GitGraphTableRowKind] = []
        private(set) var graphColumnWidth: CGFloat = 56
        private var lastRows: [GitGraphRowLayout] = []
        private var lastHasChanges: Bool = false
        private var lastChangeCount: Int = 0
        private var lastUncommittedExpanded: Bool = false
        private var lastSummary: GitRepoSummary?
        private var lastHasMore: Bool = false
        private var lastSelectedHash: String?
        private var lastDetail: GitCommitDetail?
        private var lastIsLoadingDetail: Bool = false
        private var lastViewAsTree: Bool = true
        private var lastFontRevision: UInt64 = .max
        private var isUpdatingSelectionProgrammatically = false

        private static let nowFormatter: DateFormatter = {
            let f = DateFormatter()
            f.locale = Locale(identifier: "en_US_POSIX")
            f.dateFormat = "d MMM yyyy HH:mm"
            return f
        }()

        init(parent: GitGraphTableRepresentable) {
            self.parent = parent
        }

        func updateData(from rep: GitGraphTableRepresentable) {
            let fontChanged = rep.fontRevision != lastFontRevision
            let selectionChanged = rep.selectedCommitHash != lastSelectedHash
            let detailChanged = rep.selectedCommitDetail != lastDetail
                || rep.isLoadingCommitDetail != lastIsLoadingDetail
                || rep.commitFilesViewAsTree != lastViewAsTree
                || rep.isUncommittedExpanded != lastUncommittedExpanded
                || (rep.isUncommittedExpanded && rep.summary != lastSummary)
            let dataChanged = rep.rows != lastRows
                || rep.summary.hasChanges != lastHasChanges
                || rep.summary.totalChangeCount != lastChangeCount
                || rep.hasMoreCommits != lastHasMore

            let needsReload = dataChanged || selectionChanged || detailChanged || fontChanged

            if needsReload {
                lastRows = rep.rows
                lastHasChanges = rep.summary.hasChanges
                lastChangeCount = rep.summary.totalChangeCount
                lastUncommittedExpanded = rep.isUncommittedExpanded
                lastSummary = rep.summary
                lastHasMore = rep.hasMoreCommits
                lastSelectedHash = rep.selectedCommitHash
                lastDetail = rep.selectedCommitDetail
                lastIsLoadingDetail = rep.isLoadingCommitDetail
                lastViewAsTree = rep.commitFilesViewAsTree
                lastFontRevision = rep.fontRevision

                var built: [GitGraphTableRowKind] = []
                built.reserveCapacity(rep.rows.count + 4)
                if rep.summary.hasChanges {
                    built.append(.uncommitted(
                        totalCount: rep.summary.totalChangeCount,
                        formattedNow: Self.nowFormatter.string(from: Date())
                    ))
                    if rep.isUncommittedExpanded {
                        built.append(.uncommittedDetails(summary: rep.summary))
                    }
                }
                for row in rep.rows {
                    let isExpanded = rep.selectedCommitHash == row.commit.id
                    built.append(.commit(row, followedByDetails: isExpanded))
                    if isExpanded {
                        let matchingDetail = rep.selectedCommitDetail?.commit.id == row.commit.id
                            ? rep.selectedCommitDetail
                            : nil
                        built.append(.commitDetails(
                            commit: row.commit,
                            outgoingRails: row.outgoingRails,
                            detail: matchingDetail,
                            isLoading: rep.isLoadingCommitDetail
                        ))
                    }
                }
                if rep.hasMoreCommits {
                    built.append(.loadMore)
                }
                items = built

                let maxLanes = min(max(rep.rows.first?.maxLaneCount ?? 1, 1), 10)
                graphColumnWidth = max(56, GitGraphColumnMetrics.leadingPad * 2 + CGFloat(maxLanes) * GitGraphColumnMetrics.laneSpacing)

                container?.needsLayout = true
                container?.headerView.graphWidth = graphColumnWidth
                container?.headerView.needsDisplay = true
                container?.tableView.reloadData()
                syncTableSelection(hash: rep.selectedCommitHash)
            }
        }

        private func syncTableSelection(hash: String?) {
            guard let tableView = container?.tableView else { return }
            isUpdatingSelectionProgrammatically = true
            defer { isUpdatingSelectionProgrammatically = false }

            guard let hash else {
                if tableView.selectedRow != -1 {
                    tableView.deselectAll(nil)
                }
                return
            }
            if let idx = items.firstIndex(where: {
                if case .commit(let r, _) = $0 { return r.commit.id == hash }
                return false
            }) {
                if tableView.selectedRow != idx {
                    tableView.selectRowIndexes(IndexSet(integer: idx), byExtendingSelection: false)
                }
            }
        }

        func numberOfRows(in tableView: NSTableView) -> Int {
            items.count
        }

        func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat {
            guard row >= 0, row < items.count else { return GitGraphColumnMetrics.rowHeight }
            switch items[row] {
            case .commitDetails, .uncommittedDetails:
                return GitGraphColumnMetrics.detailsRowHeight
            default:
                return GitGraphColumnMetrics.rowHeight
            }
        }

        func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool {
            guard row >= 0, row < items.count else { return false }
            switch items[row] {
            case .commitDetails, .uncommittedDetails:
                return false
            default:
                return true
            }
        }

        func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
            let item = items[row]
            if case .uncommittedDetails(let summary) = item {
                let id = NSUserInterfaceItemIdentifier("GitGraphInlineDetailCell")
                let cell = (tableView.makeView(withIdentifier: id, owner: self) as? GitGraphInlineDetailCellView)
                    ?? GitGraphInlineDetailCellView(identifier: id)
                let detailsView = GitInlineUncommittedDetailsView(
                    summary: summary,
                    viewAsTree: parent.commitFilesViewAsTree,
                    onOpenWorkingTreeDiff: { [weak self] entry in
                        self?.parent.onOpenWorkingTreeDiff(entry)
                    },
                    onToggleViewAsTree: { [weak self] asTree in
                        self?.parent.onToggleFilesViewMode(asTree)
                    },
                    onClose: { [weak self] in
                        self?.parent.onCloseUncommittedDetails()
                    }
                )
                .cmuxFontMagnificationEnvironment()
                let headRail = parent.rows.first.map {
                    [GitGraphRail(fromColumn: 0, toColumn: 0, colorIndex: $0.colorIndex)]
                } ?? []
                cell.configure(
                    graphWidth: graphColumnWidth,
                    outgoingRails: headRail,
                    content: detailsView
                )
                return cell
            }
            if case .commitDetails(let commit, let outgoingRails, let detail, let isLoading) = item {
                let id = NSUserInterfaceItemIdentifier("GitGraphInlineDetailCell")
                let cell = (tableView.makeView(withIdentifier: id, owner: self) as? GitGraphInlineDetailCellView)
                    ?? GitGraphInlineDetailCellView(identifier: id)
                let detailsView = GitInlineCommitDetailsView(
                    commit: commit,
                    detail: detail,
                    isLoading: isLoading,
                    viewAsTree: parent.commitFilesViewAsTree,
                    onSelectParent: { [weak self] parentHash in
                        self?.parent.onSelectCommitByHash(parentHash)
                    },
                    onOpenFileDiff: { [weak self] filePath in
                        self?.parent.onOpenCommitFileDiff(commit.id, filePath)
                    },
                    onOpenFullDiff: { [weak self] in
                        self?.parent.onOpenCommitFullDiff(commit)
                    },
                    onToggleViewAsTree: { [weak self] asTree in
                        self?.parent.onToggleFilesViewMode(asTree)
                    },
                    onClose: { [weak self] in
                        self?.parent.onCloseCommitDetails()
                    }
                )
                .cmuxFontMagnificationEnvironment()
                cell.configure(
                    graphWidth: graphColumnWidth,
                    outgoingRails: outgoingRails,
                    content: detailsView
                )
                return cell
            }

            let id = NSUserInterfaceItemIdentifier("GitGraphRowCell")
            let cell = (tableView.makeView(withIdentifier: id, owner: self) as? GitGraphCoreGraphicsCellView)
                ?? GitGraphCoreGraphicsCellView(identifier: id)
            let isRowHovered = (tableView as? GitGraphHoverTableView)?.hoveredRow == row
            cell.configure(kind: item, graphWidth: graphColumnWidth, isHovered: isRowHovered)
            return cell
        }

        @objc func handleTableClick(_ sender: NSTableView) {
            let clicked = sender.clickedRow
            guard clicked >= 0, clicked < items.count else { return }
            switch items[clicked] {
            case .uncommitted:
                sender.deselectAll(nil)
                parent.onClickUncommitted()
            case .commit(let layout, _):
                parent.onSelectCommit(layout.commit)
            case .commitDetails, .uncommittedDetails:
                break
            case .loadMore:
                sender.deselectAll(nil)
                parent.onLoadMore()
            }
        }

        // MARK: - Context Menu

        func menuNeedsUpdate(_ menu: NSMenu) {
            menu.removeAllItems()
            guard let tableView = container?.tableView else { return }
            let clicked = tableView.clickedRow
            guard clicked >= 0, clicked < items.count,
                  case .commit(let layout, _) = items[clicked] else { return }
            let commit = layout.commit

            menu.addItem(makeItem("Copy Commit Hash", represented: commit.id, action: #selector(copyText(_:))))
            menu.addItem(makeItem("Copy Short Hash (\(commit.shortHash))", represented: commit.shortHash, action: #selector(copyText(_:))))
            let fullMsg = commit.body.isEmpty ? commit.subject : "\(commit.subject)\n\n\(commit.body)"
            menu.addItem(makeItem("Copy Commit Message", represented: fullMsg, action: #selector(copyText(_:))))
            menu.addItem(.separator())
            menu.addItem(makeItem("Create Branch Here…", represented: commit.id, action: #selector(createBranchAction(_:))))
            menu.addItem(makeItem("Create Tag Here…", represented: commit.id, action: #selector(createTagAction(_:))))
            menu.addItem(makeItem("Checkout Commit (\(commit.shortHash))", represented: commit.id, action: #selector(checkoutAction(_:))))
            menu.addItem(.separator())
            menu.addItem(makeItem("Cherry-Pick Commit", represented: commit.id, action: #selector(cherryPickAction(_:))))
            menu.addItem(makeItem("Revert Commit", represented: commit.id, action: #selector(revertAction(_:))))

            let resetMenu = NSMenu()
            resetMenu.addItem(makeItem("Soft (keep staged changes)", represented: commit.id, action: #selector(resetSoftAction(_:))))
            resetMenu.addItem(makeItem("Mixed (keep working tree)", represented: commit.id, action: #selector(resetMixedAction(_:))))
            let resetParent = NSMenuItem(title: "Reset Current Branch to Here", action: nil, keyEquivalent: "")
            resetParent.submenu = resetMenu
            menu.addItem(resetParent)
        }

        private func makeItem(_ title: String, represented: Any, action: Selector) -> NSMenuItem {
            let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
            item.target = self
            item.representedObject = represented
            return item
        }

        @objc private func copyText(_ sender: NSMenuItem) {
            guard let str = sender.representedObject as? String else { return }
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(str, forType: .string)
        }

        @objc private func createBranchAction(_ sender: NSMenuItem) {
            guard let hash = sender.representedObject as? String else { return }
            parent.onCreateBranch(hash)
        }

        @objc private func createTagAction(_ sender: NSMenuItem) {
            guard let hash = sender.representedObject as? String else { return }
            parent.onCreateTag(hash)
        }

        @objc private func checkoutAction(_ sender: NSMenuItem) {
            guard let hash = sender.representedObject as? String else { return }
            parent.onCheckoutCommit(hash)
        }

        @objc private func cherryPickAction(_ sender: NSMenuItem) {
            guard let hash = sender.representedObject as? String else { return }
            parent.onCherryPick(hash)
        }

        @objc private func revertAction(_ sender: NSMenuItem) {
            guard let hash = sender.representedObject as? String else { return }
            parent.onRevertCommit(hash)
        }

        @objc private func resetSoftAction(_ sender: NSMenuItem) {
            guard let hash = sender.representedObject as? String else { return }
            parent.onResetBranch(hash, "soft")
        }

        @objc private func resetMixedAction(_ sender: NSMenuItem) {
            guard let hash = sender.representedObject as? String else { return }
            parent.onResetBranch(hash, "mixed")
        }
    }
}

private final class GitGraphHoverTableView: NSTableView {
    private(set) var hoveredRow: Int = -1
    private var hoverTrackingArea: NSTrackingArea?
    private var isShowingPointingCursor = false

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = hoverTrackingArea {
            removeTrackingArea(existing)
        }
        let area = NSTrackingArea(
            rect: .zero,
            options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        hoverTrackingArea = area
    }

    override func mouseMoved(with event: NSEvent) {
        super.mouseMoved(with: event)
        let pt = convert(event.locationInWindow, from: nil)
        let nextRow = row(at: pt)
        updateHoveredRow(nextRow)
    }

    override func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        updateHoveredRow(-1)
    }

    override func reloadData() {
        super.reloadData()
        if hoveredRow >= numberOfRows {
            updateHoveredRow(-1)
        }
    }

    override func keyDown(with event: NSEvent) {
        if RightSidebarKeyboardNavigation.isPlainPrintableText(event) {
            return
        }
        super.keyDown(with: event)
    }

    private func updateHoveredRow(_ nextRow: Int) {
        let isClickableRow: Bool
        if nextRow >= 0, nextRow < numberOfRows,
           let cell = view(atColumn: 0, row: nextRow, makeIfNecessary: false) {
            isClickableRow = cell is GitGraphCoreGraphicsCellView
        } else {
            isClickableRow = false
        }

        let resolvedRow = isClickableRow ? nextRow : -1
        if resolvedRow != hoveredRow {
            let previous = hoveredRow
            hoveredRow = resolvedRow
            if previous >= 0, previous < numberOfRows,
               let oldCell = view(atColumn: 0, row: previous, makeIfNecessary: false) as? GitGraphCoreGraphicsCellView {
                oldCell.setHovered(false)
            }
            if resolvedRow >= 0, resolvedRow < numberOfRows,
               let newCell = view(atColumn: 0, row: resolvedRow, makeIfNecessary: false) as? GitGraphCoreGraphicsCellView {
                newCell.setHovered(true)
            }
        }

        if isClickableRow && !isShowingPointingCursor {
            NSCursor.pointingHand.set()
            isShowingPointingCursor = true
        } else if !isClickableRow && isShowingPointingCursor {
            NSCursor.arrow.set()
            isShowingPointingCursor = false
        }
    }
}

private final class GitGraphTableContainerView: NSView {
    let headerView = GitGraphHeaderDrawView()
    let scrollView = NSScrollView()
    let tableView = GitGraphHoverTableView()

    init(coordinator: GitGraphTableRepresentable.Coordinator) {
        super.init(frame: .zero)

        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("GraphMain"))
        column.resizingMask = .autoresizingMask
        tableView.addTableColumn(column)
        tableView.headerView = nil
        tableView.intercellSpacing = .zero
        tableView.backgroundColor = .clear
        tableView.style = .plain
        tableView.selectionHighlightStyle = .regular
        tableView.allowsEmptySelection = true
        tableView.allowsTypeSelect = false
        tableView.usesAutomaticRowHeights = false
        tableView.rowHeight = GitGraphColumnMetrics.rowHeight
        tableView.dataSource = coordinator
        tableView.delegate = coordinator
        tableView.target = coordinator
        tableView.action = #selector(GitGraphTableRepresentable.Coordinator.handleTableClick(_:))

        let menu = NSMenu()
        menu.delegate = coordinator
        tableView.menu = menu

        scrollView.documentView = tableView
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.drawsBackground = false
        scrollView.borderType = .noBorder

        addSubview(headerView)
        addSubview(scrollView)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func layout() {
        super.layout()
        let headerH = GitGraphColumnMetrics.headerHeight
        headerView.frame = NSRect(x: 0, y: bounds.height - headerH, width: bounds.width, height: headerH)
        scrollView.frame = NSRect(x: 0, y: 0, width: bounds.width, height: max(0, bounds.height - headerH))
        headerView.needsDisplay = true
    }
}

/// Inline expanded Commit Details row: draws seamless vertical graph rails on the left
/// and hosts the 3-column `GitInlineCommitDetailsView` on the right.
private final class GitGraphInlineDetailCellView: NSTableCellView {
    private let railStripView = GitGraphInlineRailStripView()
    private var hostingView: NSHostingView<AnyView>?
    private var graphWidth: CGFloat = 56

    override var isFlipped: Bool { true }

    init(identifier: NSUserInterfaceItemIdentifier) {
        super.init(frame: .zero)
        self.identifier = identifier
        addSubview(railStripView)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func configure<V: View>(graphWidth: CGFloat, outgoingRails: [GitGraphRail], content: V) {
        self.graphWidth = graphWidth
        railStripView.outgoingRails = outgoingRails
        railStripView.needsDisplay = true

        let wrapped = AnyView(content)
        if let hosting = hostingView {
            hosting.rootView = wrapped
        } else {
            let hosting = NSHostingView(rootView: wrapped)
            hostingView = hosting
            addSubview(hosting)
        }
        needsLayout = true
    }

    override func layout() {
        super.layout()
        railStripView.frame = NSRect(x: 0, y: 0, width: graphWidth, height: bounds.height)
        hostingView?.frame = NSRect(
            x: graphWidth,
            y: 0,
            width: max(0, bounds.width - graphWidth),
            height: bounds.height
        )
    }
}

private final class GitGraphInlineRailStripView: NSView {
    var outgoingRails: [GitGraphRail] = []
    override var isFlipped: Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        let rowH = GitGraphColumnMetrics.rowHeight
        let halfH = rowH / 2
        let curveStartY = max(0, bounds.height - halfH)
        let c = rowH * 0.78
        let lineWidth: CGFloat = 2.0
        let haloColor = NSColor.windowBackgroundColor

        func laneX(_ col: Int) -> CGFloat {
            GitGraphColumnMetrics.leadingPad + (CGFloat(col) + 0.5) * GitGraphColumnMetrics.laneSpacing
        }

        let haloMargin = GitGraphColumnMetrics.laneSpacing * 0.35

        ctx.saveGState()
        // 1. Draw straight vertical continuation lines for non-curving rails (0 -> bounds.height)
        for rail in outgoingRails where rail.fromColumn == rail.toColumn {
            let x = laneX(rail.fromColumn)
            ctx.setLineCap(.round)
            ctx.setStrokeColor(GitGraphCoreGraphicsCellView.paletteColor(rail.colorIndex).cgColor)
            ctx.setLineWidth(lineWidth)
            ctx.move(to: CGPoint(x: x, y: 0))
            ctx.addLine(to: CGPoint(x: x, y: bounds.height))
            ctx.strokePath()
        }

        // 2. Carry curved outgoing rails vertically at `fromColumn` down to `curveStartY`
        let straightColumns = Set(outgoingRails.filter { $0.fromColumn == $0.toColumn }.map(\.fromColumn))
        for rail in outgoingRails where rail.fromColumn != rail.toColumn {
            if !straightColumns.contains(rail.fromColumn) && curveStartY > 0 {
                let fromX = laneX(rail.fromColumn)
                ctx.setLineCap(.round)
                ctx.setStrokeColor(GitGraphCoreGraphicsCellView.paletteColor(rail.colorIndex).cgColor)
                ctx.setLineWidth(lineWidth)
                ctx.move(to: CGPoint(x: fromX, y: 0))
                ctx.addLine(to: CGPoint(x: fromX, y: curveStartY))
                ctx.strokePath()
            }
        }

        // 3. Draw overpass bridge halos for multi-lane curves BEFORE any curved rail strokes
        //    so converging/sibling curves never erase each other, and clip horizontally
        //    strictly between endpoints so source/destination vertical rails stay intact.
        for rail in outgoingRails where abs(rail.fromColumn - rail.toColumn) >= 2 {
            let fromX = laneX(rail.fromColumn)
            let toX = laneX(rail.toColumn)
            let clipMinX = min(fromX, toX) + haloMargin
            let clipMaxX = max(fromX, toX) - haloMargin
            guard clipMaxX > clipMinX else { continue }
            let p0 = CGPoint(x: fromX, y: curveStartY)
            let c1 = CGPoint(x: fromX, y: curveStartY + c)
            let c2 = CGPoint(x: toX, y: bounds.height + halfH - c)
            let p3 = CGPoint(x: toX, y: bounds.height + halfH)

            ctx.saveGState()
            ctx.clip(to: CGRect(x: clipMinX, y: 0, width: clipMaxX - clipMinX, height: bounds.height))
            ctx.setLineCap(.butt)
            ctx.setStrokeColor(haloColor.cgColor)
            ctx.setLineWidth(lineWidth + 3.0)
            ctx.move(to: p0)
            ctx.addCurve(to: p3, control1: c1, control2: c2)
            ctx.strokePath()
            ctx.restoreGState()
        }

        // 4. Draw curved outgoing rail strokes (adjacent 1-lane first, then multi-lane)
        for rail in outgoingRails where abs(rail.fromColumn - rail.toColumn) == 1 {
            let fromX = laneX(rail.fromColumn)
            let toX = laneX(rail.toColumn)
            let p0 = CGPoint(x: fromX, y: curveStartY)
            let c1 = CGPoint(x: fromX, y: curveStartY + c)
            let c2 = CGPoint(x: toX, y: bounds.height + halfH - c)
            let p3 = CGPoint(x: toX, y: bounds.height + halfH)

            ctx.setLineCap(.round)
            ctx.setStrokeColor(GitGraphCoreGraphicsCellView.paletteColor(rail.colorIndex).cgColor)
            ctx.setLineWidth(lineWidth)
            ctx.move(to: p0)
            ctx.addCurve(to: p3, control1: c1, control2: c2)
            ctx.strokePath()
        }
        for rail in outgoingRails where abs(rail.fromColumn - rail.toColumn) >= 2 {
            let fromX = laneX(rail.fromColumn)
            let toX = laneX(rail.toColumn)
            let p0 = CGPoint(x: fromX, y: curveStartY)
            let c1 = CGPoint(x: fromX, y: curveStartY + c)
            let c2 = CGPoint(x: toX, y: bounds.height + halfH - c)
            let p3 = CGPoint(x: toX, y: bounds.height + halfH)

            ctx.setLineCap(.round)
            ctx.setStrokeColor(GitGraphCoreGraphicsCellView.paletteColor(rail.colorIndex).cgColor)
            ctx.setLineWidth(lineWidth)
            ctx.move(to: p0)
            ctx.addCurve(to: p3, control1: c1, control2: c2)
            ctx.strokePath()
        }
        ctx.restoreGState()
    }
}

/// Exact `vscode-git-graph` table header with crisp top/bottom borders,
/// vertical column dividers (`|`), and centered bold column headers.
private final class GitGraphHeaderDrawView: NSView {
    var graphWidth: CGFloat = 56
    override var isFlipped: Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        let sep = NSColor.separatorColor.withAlphaComponent(0.65)
        sep.setFill()
        NSRect(x: 0, y: 0, width: bounds.width, height: 1).fill()
        NSRect(x: 0, y: bounds.height - 1, width: bounds.width, height: 1).fill()

        let layout = GitGraphColumnMetrics.compute(totalWidth: bounds.width, graphWidth: graphWidth)
        let attrs: [NSAttributedString.Key: Any] = [
            .font: CmuxSidebarFontScaleObserver.systemFont(ofSize: 12.0, weight: .semibold),
            .foregroundColor: NSColor.labelColor
        ]

        drawCentered("Graph", in: NSRect(x: 0, y: 0, width: layout.graphWidth, height: bounds.height), attrs: attrs)
        drawDivider(atX: layout.graphWidth, color: sep)

        drawCentered("Description", in: NSRect(x: layout.descX, y: 0, width: layout.descWidth, height: bounds.height), attrs: attrs)

        if layout.showDate {
            drawDivider(atX: layout.dateX, color: sep)
            drawCentered("Date", in: NSRect(x: layout.dateX, y: 0, width: GitGraphColumnMetrics.dateWidth, height: bounds.height), attrs: attrs)
        }
        if layout.showAuthor {
            drawDivider(atX: layout.authorX, color: sep)
            drawCentered("Author", in: NSRect(x: layout.authorX, y: 0, width: GitGraphColumnMetrics.authorWidth, height: bounds.height), attrs: attrs)
        }
        if layout.showCommit {
            drawDivider(atX: layout.commitX, color: sep)
            drawCentered("Commit", in: NSRect(x: layout.commitX, y: 0, width: GitGraphColumnMetrics.commitWidth, height: bounds.height), attrs: attrs)
        }
    }

    private func drawDivider(atX x: CGFloat, color: NSColor) {
        color.withAlphaComponent(0.45).setFill()
        NSRect(x: x, y: 1, width: 1, height: bounds.height - 2).fill()
    }

    private func drawCentered(_ text: String, in rect: NSRect, attrs: [NSAttributedString.Key: Any]) {
        let str = text as NSString
        let size = str.size(withAttributes: attrs)
        let x = rect.minX + max(4, (rect.width - size.width) / 2)
        let y = (rect.height - size.height) / 2
        str.draw(at: NSPoint(x: x, y: y), withAttributes: attrs)
    }
}

/// Zero-subview CoreGraphics table cell matching `mhutchie/vscode-git-graph`:
/// smooth full-row S-curves, overpass crossing bridges, dot halos, two-part ref pills,
/// dimmed merge rows, formatted date (`11 Dec 2026 18:41`), and 8-char hashes.
private final class GitGraphCoreGraphicsCellView: NSTableCellView {
    private static let paletteNSColors: [NSColor] = [
        NSColor(srgbRed: 0.00, green: 0.522, blue: 0.851, alpha: 1.0), // #0085d9
        NSColor(srgbRed: 0.851, green: 0.00, blue: 0.561, alpha: 1.0), // #d9008f
        NSColor(srgbRed: 0.00, green: 0.851, blue: 0.039, alpha: 1.0), // #00d90a
        NSColor(srgbRed: 0.851, green: 0.522, blue: 0.00, alpha: 1.0), // #d98500
        NSColor(srgbRed: 0.639, green: 0.00, blue: 0.851, alpha: 1.0), // #a300d9
        NSColor(srgbRed: 0.949, green: 0.220, blue: 0.220, alpha: 1.0), // #f23838
        NSColor(srgbRed: 0.00, green: 0.820, blue: 0.780, alpha: 1.0), // #00d1c7
        NSColor(srgbRed: 0.882, green: 0.220, blue: 0.910, alpha: 1.0), // #e138e8
    ]

    static func paletteColor(_ index: Int) -> NSColor {
        let count = paletteNSColors.count
        return paletteNSColors[((index % count) + count) % count]
    }

    private static var subjectFont: NSFont { CmuxSidebarFontScaleObserver.systemFont(ofSize: 12.5, weight: .regular) }
    private static var boldSubjectFont: NSFont { CmuxSidebarFontScaleObserver.systemFont(ofSize: 12.5, weight: .bold) }
    private static var metaFont: NSFont { CmuxSidebarFontScaleObserver.monospacedDigitSystemFont(ofSize: 12.0, weight: .regular) }
    private static var authorFont: NSFont { CmuxSidebarFontScaleObserver.systemFont(ofSize: 12.0, weight: .regular) }
    private static var hashFont: NSFont { CmuxSidebarFontScaleObserver.monospacedDigitSystemFont(ofSize: 12.0, weight: .regular) }
    private static var pillFont: NSFont { CmuxSidebarFontScaleObserver.systemFont(ofSize: 11.5, weight: .regular) }
    private static var pillBoldFont: NSFont { CmuxSidebarFontScaleObserver.systemFont(ofSize: 11.5, weight: .semibold) }

    private static let truncatingParagraph: NSParagraphStyle = {
        let p = NSMutableParagraphStyle()
        p.lineBreakMode = .byTruncatingTail
        return p
    }()

    private var kind: GitGraphTableRowKind = .loadMore
    private var graphWidth: CGFloat = 56
    private var isHovered: Bool = false
    private let laneSpacing: CGFloat = GitGraphColumnMetrics.laneSpacing
    private let leadingPad: CGFloat = GitGraphColumnMetrics.leadingPad

    override var isFlipped: Bool { true }

    init(identifier: NSUserInterfaceItemIdentifier) {
        super.init(frame: .zero)
        self.identifier = identifier
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func configure(kind: GitGraphTableRowKind, graphWidth: CGFloat, isHovered: Bool = false) {
        self.kind = kind
        self.graphWidth = graphWidth
        self.isHovered = isHovered
        needsDisplay = true
    }

    func setHovered(_ hovered: Bool) {
        guard isHovered != hovered else { return }
        isHovered = hovered
        needsDisplay = true
    }

    private func laneX(_ col: Int) -> CGFloat {
        leadingPad + (CGFloat(col) + 0.5) * laneSpacing
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        let isEmphasized = backgroundStyle == .emphasized
        if isHovered && !isEmphasized {
            NSColor.labelColor.withAlphaComponent(0.055).setFill()
            bounds.fill()
        }
        let layout = GitGraphColumnMetrics.compute(totalWidth: bounds.width, graphWidth: graphWidth)

        switch kind {
        case .uncommitted(let total, let formattedNow):
            drawUncommittedRow(ctx: ctx, total: total, formattedNow: formattedNow, layout: layout, isEmphasized: isEmphasized)
        case .loadMore:
            let attrs: [NSAttributedString.Key: Any] = [
                .font: CmuxSidebarFontScaleObserver.systemFont(ofSize: 11.5, weight: .medium),
                .foregroundColor: isEmphasized ? NSColor.white : NSColor.controlAccentColor
            ]
            let title = "Load More Commits…" as NSString
            let size = title.size(withAttributes: attrs)
            title.draw(at: NSPoint(x: (bounds.width - size.width) / 2, y: (bounds.height - size.height) / 2), withAttributes: attrs)
        case .commit(let row, let followedByDetails):
            drawCommitRow(ctx: ctx, row: row, followedByDetails: followedByDetails, layout: layout, isEmphasized: isEmphasized)
        case .commitDetails, .uncommittedDetails:
            break
        }
    }

    private func drawUncommittedRow(
        ctx: CGContext,
        total: Int,
        formattedNow: String,
        layout: GitGraphColumnMetrics.Layout,
        isEmphasized: Bool
    ) {
        let x = laneX(0)
        let midY = bounds.height / 2
        let gray = NSColor(srgbRed: 0.50, green: 0.50, blue: 0.50, alpha: 1.0)
        let primaryColor: NSColor = isEmphasized ? .white : .labelColor

        ctx.saveGState()
        ctx.setStrokeColor(gray.cgColor)
        ctx.setLineWidth(2.0)
        ctx.move(to: CGPoint(x: x, y: midY))
        ctx.addLine(to: CGPoint(x: x, y: bounds.height))
        ctx.strokePath()

        let dotRect = CGRect(x: x - 4.0, y: midY - 4.0, width: 8.0, height: 8.0)
        ctx.setFillColor(NSColor.windowBackgroundColor.cgColor)
        ctx.fillEllipse(in: dotRect)
        ctx.setStrokeColor(gray.cgColor)
        ctx.setLineWidth(1.8)
        ctx.strokeEllipse(in: dotRect)
        ctx.restoreGState()

        let font = Self.boldSubjectFont
        let textH = ceil(font.ascender - font.descender)
        let textY = floor((bounds.height - textH) / 2)
        let titleAttrs: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: primaryColor,
            .paragraphStyle: Self.truncatingParagraph
        ]
        ("Uncommitted Changes (\(total))" as NSString).draw(
            in: NSRect(x: layout.descX + 8, y: textY, width: max(0, layout.descWidth - 16), height: textH + 2),
            withAttributes: titleAttrs
        )

        let metaAttrs: [NSAttributedString.Key: Any] = [
            .font: Self.metaFont,
            .foregroundColor: primaryColor,
            .paragraphStyle: Self.truncatingParagraph
        ]
        if layout.showDate {
            (formattedNow as NSString).draw(
                in: NSRect(x: layout.dateX + 8, y: textY, width: GitGraphColumnMetrics.dateWidth - 12, height: textH + 2),
                withAttributes: metaAttrs
            )
        }
        if layout.showAuthor {
            ("*" as NSString).draw(
                in: NSRect(x: layout.authorX + 8, y: textY, width: GitGraphColumnMetrics.authorWidth - 12, height: textH + 2),
                withAttributes: metaAttrs
            )
        }
        if layout.showCommit {
            ("*" as NSString).draw(
                in: NSRect(x: layout.commitX + 8, y: textY, width: GitGraphColumnMetrics.commitWidth - 12, height: textH + 2),
                withAttributes: metaAttrs
            )
        }
    }

    private func drawCommitRow(
        ctx: CGContext,
        row: GitGraphRowLayout,
        followedByDetails: Bool,
        layout: GitGraphColumnMetrics.Layout,
        isEmphasized: Bool
    ) {
        let midY = bounds.height / 2
        let rowH = bounds.height
        let halfH = rowH / 2
        let lineWidth: CGFloat = 2.0
        let c = rowH * 0.78
        let isMutedMerge = row.commit.isMerge && !row.commit.isHead
        let haloColor: NSColor = isEmphasized ? .selectedContentBackgroundColor : .windowBackgroundColor

        let textColor: NSColor
        if isEmphasized {
            textColor = .white
        } else if isMutedMerge {
            textColor = NSColor.secondaryLabelColor.withAlphaComponent(0.70)
        } else {
            textColor = .labelColor
        }

        let haloMargin = laneSpacing * 0.35

        func drawBridgeHalo(fromX: CGFloat, fromY: CGFloat, toX: CGFloat, toY: CGFloat) {
            let clipMinX = min(fromX, toX) + haloMargin
            let clipMaxX = max(fromX, toX) - haloMargin
            guard clipMaxX > clipMinX else { return }
            let p0 = CGPoint(x: fromX, y: fromY)
            let c1 = CGPoint(x: fromX, y: fromY + c)
            let c2 = CGPoint(x: toX, y: toY - c)
            let p3 = CGPoint(x: toX, y: toY)

            ctx.saveGState()
            ctx.clip(to: CGRect(x: clipMinX, y: 0, width: clipMaxX - clipMinX, height: rowH))
            ctx.setLineCap(.butt)
            ctx.setStrokeColor(haloColor.cgColor)
            ctx.setLineWidth(lineWidth + 3.0)
            ctx.move(to: p0)
            ctx.addCurve(to: p3, control1: c1, control2: c2)
            ctx.strokePath()
            ctx.restoreGState()
        }

        func drawCurve(fromX: CGFloat, fromY: CGFloat, toX: CGFloat, toY: CGFloat, colorIndex: Int) {
            if fromX == toX {
                ctx.setLineCap(.round)
                ctx.setStrokeColor(Self.paletteColor(colorIndex).cgColor)
                ctx.setLineWidth(lineWidth)
                ctx.move(to: CGPoint(x: fromX, y: fromY))
                ctx.addLine(to: CGPoint(x: toX, y: toY))
                ctx.strokePath()
                return
            }
            let p0 = CGPoint(x: fromX, y: fromY)
            let c1 = CGPoint(x: fromX, y: fromY + c)
            let c2 = CGPoint(x: toX, y: toY - c)
            let p3 = CGPoint(x: toX, y: toY)

            ctx.setLineCap(.round)
            ctx.setStrokeColor(Self.paletteColor(colorIndex).cgColor)
            ctx.setLineWidth(lineWidth)
            ctx.move(to: p0)
            ctx.addCurve(to: p3, control1: c1, control2: c2)
            ctx.strokePath()
        }

        // When expanded inline details follow this row, defer the bottom S-curve to the
        // bottom of the details row and continue straight vertically through this row's bottom half.
        let effectiveOutgoing: [GitGraphRail] = followedByDetails
            ? row.outgoingRails.map { GitGraphRail(fromColumn: $0.fromColumn, toColumn: $0.fromColumn, colorIndex: $0.colorIndex) }
            : row.outgoingRails

        ctx.saveGState()

        // 1. Straight vertical rails
        for rail in row.incomingRails where rail.fromColumn == rail.toColumn {
            drawCurve(fromX: laneX(rail.fromColumn), fromY: -halfH, toX: laneX(rail.toColumn), toY: midY, colorIndex: rail.colorIndex)
        }
        for rail in effectiveOutgoing where rail.fromColumn == rail.toColumn {
            drawCurve(fromX: laneX(rail.fromColumn), fromY: midY, toX: laneX(rail.toColumn), toY: rowH + halfH, colorIndex: rail.colorIndex)
        }

        // 2. Overpass bridge halos for multi-lane crossing S-curves (drawn before all curved
        //    rails so sibling converging curves never erase each other, and clipped strictly
        //    between endpoints so source/destination vertical rails remain intact)
        for rail in row.incomingRails where abs(rail.fromColumn - rail.toColumn) >= 2 {
            drawBridgeHalo(fromX: laneX(rail.fromColumn), fromY: -halfH, toX: laneX(rail.toColumn), toY: midY)
        }
        for rail in effectiveOutgoing where abs(rail.fromColumn - rail.toColumn) >= 2 {
            drawBridgeHalo(fromX: laneX(rail.fromColumn), fromY: midY, toX: laneX(rail.toColumn), toY: rowH + halfH)
        }

        // 3. Curved rail strokes (adjacent 1-lane first, then multi-lane)
        for rail in row.incomingRails where abs(rail.fromColumn - rail.toColumn) == 1 {
            drawCurve(fromX: laneX(rail.fromColumn), fromY: -halfH, toX: laneX(rail.toColumn), toY: midY, colorIndex: rail.colorIndex)
        }
        for rail in effectiveOutgoing where abs(rail.fromColumn - rail.toColumn) == 1 {
            drawCurve(fromX: laneX(rail.fromColumn), fromY: midY, toX: laneX(rail.toColumn), toY: rowH + halfH, colorIndex: rail.colorIndex)
        }
        for rail in row.incomingRails where abs(rail.fromColumn - rail.toColumn) >= 2 {
            drawCurve(fromX: laneX(rail.fromColumn), fromY: -halfH, toX: laneX(rail.toColumn), toY: midY, colorIndex: rail.colorIndex)
        }
        for rail in effectiveOutgoing where abs(rail.fromColumn - rail.toColumn) >= 2 {
            drawCurve(fromX: laneX(rail.fromColumn), fromY: midY, toX: laneX(rail.toColumn), toY: rowH + halfH, colorIndex: rail.colorIndex)
        }

        // 4. Commit dot with subtle background halo ring (HEAD = hollow ring; normal & merge = solid filled)
        let cx = laneX(row.column)
        let nodeColor = Self.paletteColor(row.colorIndex)
        if row.commit.isHead {
            let halo = CGRect(x: cx - 5.6, y: midY - 5.6, width: 11.2, height: 11.2)
            ctx.setFillColor(haloColor.cgColor)
            ctx.fillEllipse(in: halo)
            let ring = CGRect(x: cx - 4.2, y: midY - 4.2, width: 8.4, height: 8.4)
            ctx.setStrokeColor(nodeColor.cgColor)
            ctx.setLineWidth(2.1)
            ctx.strokeEllipse(in: ring)
        } else {
            let halo = CGRect(x: cx - 5.2, y: midY - 5.2, width: 10.4, height: 10.4)
            ctx.setFillColor(haloColor.cgColor)
            ctx.fillEllipse(in: halo)
            let dot = CGRect(x: cx - 3.9, y: midY - 3.9, width: 7.8, height: 7.8)
            ctx.setFillColor(nodeColor.cgColor)
            ctx.fillEllipse(in: dot)
        }
        ctx.restoreGState()

        // 5. Description column: optional HEAD ring + two-part ref pills + subject
        var descX = layout.descX + 8
        let maxDescX = layout.descX + layout.descWidth - 8
        let subjFont = Self.subjectFont
        let textH = ceil(subjFont.ascender - subjFont.descender)
        let textY = floor((bounds.height - textH) / 2)

        if row.commit.isHead && descX + 14 < maxDescX {
            let headRing = CGRect(x: descX, y: midY - 4.2, width: 8.4, height: 8.4)
            ctx.saveGState()
            ctx.setStrokeColor(nodeColor.cgColor)
            ctx.setLineWidth(1.9)
            ctx.strokeEllipse(in: headRing)
            ctx.restoreGState()
            descX += 14
        }

        for ref in row.commit.refs {
            guard descX + 28 < maxDescX else { break }
            descX = drawTwoPartRefPill(
                ref: ref,
                laneColor: nodeColor,
                atX: descX,
                maxX: maxDescX,
                isEmphasized: isEmphasized,
                ctx: ctx
            )
            descX += 6
        }

        if descX < maxDescX {
            let subjAttrs: [NSAttributedString.Key: Any] = [
                .font: subjFont,
                .foregroundColor: textColor,
                .paragraphStyle: Self.truncatingParagraph
            ]
            (row.commit.subject as NSString).draw(
                in: NSRect(x: descX, y: textY, width: maxDescX - descX, height: textH + 2),
                withAttributes: subjAttrs
            )
        }

        // 6. Date, Author, Commit columns
        if layout.showDate {
            let attrs: [NSAttributedString.Key: Any] = [
                .font: Self.metaFont,
                .foregroundColor: textColor,
                .paragraphStyle: Self.truncatingParagraph
            ]
            (row.commit.formattedDate as NSString).draw(
                in: NSRect(x: layout.dateX + 8, y: textY, width: GitGraphColumnMetrics.dateWidth - 12, height: textH + 2),
                withAttributes: attrs
            )
        }

        if layout.showAuthor {
            let attrs: [NSAttributedString.Key: Any] = [
                .font: Self.authorFont,
                .foregroundColor: textColor,
                .paragraphStyle: Self.truncatingParagraph
            ]
            (row.commit.authorName as NSString).draw(
                in: NSRect(x: layout.authorX + 8, y: textY, width: GitGraphColumnMetrics.authorWidth - 12, height: textH + 2),
                withAttributes: attrs
            )
        }

        if layout.showCommit {
            let attrs: [NSAttributedString.Key: Any] = [
                .font: Self.hashFont,
                .foregroundColor: textColor,
                .paragraphStyle: Self.truncatingParagraph
            ]
            (row.commit.shortHash as NSString).draw(
                in: NSRect(x: layout.commitX + 8, y: textY, width: GitGraphColumnMetrics.commitWidth - 12, height: textH + 2),
                withAttributes: attrs
            )
        }
    }

    private func drawTwoPartRefPill(
        ref: GitGraphRef,
        laneColor: NSColor,
        atX x: CGFloat,
        maxX: CGFloat,
        isEmphasized: Bool,
        ctx: CGContext
    ) -> CGFloat {
        let capW = max(16, ceil(CmuxSidebarFontScaleObserver.scaledSize(17)))
        let pillH = min(bounds.height - 4, max(16, ceil(CmuxSidebarFontScaleObserver.scaledSize(17))))
        let pillY = (bounds.height - pillH) / 2
        let radius: CGFloat = 3.5

        let font = ref.isCurrentBranch ? Self.pillBoldFont : Self.pillFont
        let label = ref.name as NSString
        let labelColor: NSColor = isEmphasized ? .white : .labelColor
        let textAttrs: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: labelColor,
            .paragraphStyle: Self.truncatingParagraph
        ]
        let textSize = label.size(withAttributes: textAttrs)
        let maxPillW = min(170, max(capW + 16, maxX - x))
        let pillW = min(capW + textSize.width + 11, maxPillW)
        let pillRect = NSRect(x: x, y: pillY, width: pillW, height: pillH)

        ctx.saveGState()
        let clipPath = NSBezierPath(roundedRect: pillRect, xRadius: radius, yRadius: radius)
        clipPath.addClip()

        let bodyFill = isEmphasized
            ? NSColor.white.withAlphaComponent(0.18)
            : laneColor.withAlphaComponent(0.10)
        bodyFill.setFill()
        pillRect.fill()

        let capRect = NSRect(x: x, y: pillY, width: capW, height: pillH)
        laneColor.setFill()
        capRect.fill()

        drawCapIcon(kind: ref.kind, in: capRect, ctx: ctx)
        ctx.restoreGState()

        let borderRect = pillRect.insetBy(dx: 0.5, dy: 0.5)
        let borderPath = NSBezierPath(roundedRect: borderRect, xRadius: radius, yRadius: radius)
        laneColor.withAlphaComponent(isEmphasized ? 0.85 : 0.80).setStroke()
        borderPath.lineWidth = 1.0
        borderPath.stroke()

        label.draw(
            in: NSRect(
                x: x + capW + 5,
                y: pillY + (pillH - textSize.height) / 2 - 0.5,
                width: max(0, pillW - capW - 9),
                height: pillH
            ),
            withAttributes: textAttrs
        )

        return x + pillW
    }

    private func drawCapIcon(kind: GitGraphRef.Kind, in rect: NSRect, ctx: CGContext) {
        ctx.saveGState()
        ctx.setStrokeColor(NSColor.white.cgColor)
        ctx.setFillColor(NSColor.white.cgColor)
        ctx.setLineCap(.round)
        ctx.setLineJoin(.round)

        switch kind {
        case .tag:
            let cx = rect.midX
            let cy = rect.midY
            let tag = CGMutablePath()
            tag.move(to: CGPoint(x: cx - 3.5, y: cy - 3.5))
            tag.addLine(to: CGPoint(x: cx + 0.5, y: cy - 3.5))
            tag.addLine(to: CGPoint(x: cx + 4.2, y: cy + 0.2))
            tag.addLine(to: CGPoint(x: cx + 0.2, y: cy + 4.2))
            tag.addLine(to: CGPoint(x: cx - 3.5, y: cy + 0.5))
            tag.closeSubpath()
            ctx.setLineWidth(1.1)
            ctx.addPath(tag)
            ctx.strokePath()
            ctx.fillEllipse(in: CGRect(x: cx - 2.2, y: cy - 2.2, width: 1.7, height: 1.7))

        default:
            let lx = rect.minX + 5.5
            let rx = rect.minX + 11.5
            let ty = rect.minY + 4.8
            let ry = rect.minY + 6.8
            let by = rect.maxY - 4.8
            let r: CGFloat = 1.55

            ctx.setLineWidth(1.15)
            ctx.move(to: CGPoint(x: lx, y: ty + r))
            ctx.addLine(to: CGPoint(x: lx, y: by - r))
            ctx.move(to: CGPoint(x: rx, y: ry + r))
            ctx.addCurve(
                to: CGPoint(x: lx, y: by - r),
                control1: CGPoint(x: rx, y: by - r),
                control2: CGPoint(x: lx + 2, y: by - r - 1.5)
            )
            ctx.strokePath()

            for pt in [CGPoint(x: lx, y: ty), CGPoint(x: lx, y: by), CGPoint(x: rx, y: ry)] {
                ctx.strokeEllipse(in: CGRect(x: pt.x - r, y: pt.y - r, width: r * 2, height: r * 2))
            }
        }
        ctx.restoreGState()
    }
}

// MARK: - Inline Uncommitted Changes Details Panel (exact vscode-git-graph layout)

private struct GitInlineUncommittedDetailsView: View {
    let summary: GitRepoSummary
    let viewAsTree: Bool
    let onOpenWorkingTreeDiff: (GitChangeEntry) -> Void
    let onToggleViewAsTree: (Bool) -> Void
    let onClose: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @ObservedObject private var fontScale = CmuxSidebarFontScaleObserver.shared
    @State private var collapsedFolders: Set<String> = []

    /// Deduplicates staged + unstaged + conflicts by path (preserving staged status if both exist)
    /// and maps to `GitCommitFileChange` so the exact same Tree / List renderer as commit details is reused.
    private var entriesByPath: [String: GitChangeEntry] {
        var map: [String: GitChangeEntry] = [:]
        for entry in summary.unstagedChanges {
            map[entry.path] = entry
        }
        for entry in summary.stagedChanges {
            map[entry.path] = entry
        }
        for entry in summary.mergeConflicts {
            map[entry.path] = entry
        }
        return map
    }

    private var fileChanges: [GitCommitFileChange] {
        entriesByPath.values
            .sorted { $0.path.localizedStandardCompare($1.path) == .orderedAscending }
            .map { entry in
                let code = entry.section == .staged ? entry.indexStatus : entry.workTreeStatus
                return GitCommitFileChange(
                    path: entry.path,
                    oldPath: entry.originalPath,
                    status: code,
                    additions: nil,
                    deletions: nil
                )
            }
    }

    var body: some View {
        let scale = fontScale.sidebarScale
        let entries = entriesByPath
        let files = fileChanges

        HStack(alignment: .top, spacing: 0) {
            // Left half: exact vscode-git-graph summary message
            VStack(alignment: .leading, spacing: 6) {
                Text("Displaying all uncommitted changes.")
                    .cmuxSidebarFont(size: 12, sidebarScale: scale)
                    .foregroundStyle(.primary)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)

            Divider().opacity(0.35)

            // Middle-right half: Changed files tree or list (identical to Commit Details)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 1) {
                    if viewAsTree {
                        let rows = CommitFileTreeBuilder.visibleRows(
                            files: files,
                            collapsedIds: collapsedFolders
                        )
                        ForEach(rows) { row in
                            switch row.kind {
                            case .folder(let id, let name):
                                let isExpanded = !collapsedFolders.contains(id)
                                CommitFileTreeFolderRow(
                                    name: name,
                                    depth: row.depth,
                                    isExpanded: isExpanded,
                                    sidebarScale: scale
                                ) {
                                    if isExpanded {
                                        collapsedFolders.insert(id)
                                    } else {
                                        collapsedFolders.remove(id)
                                    }
                                }
                            case .file(let file):
                                CommitFileItemRow(
                                    file: file,
                                    depth: row.depth,
                                    showsDirectory: false,
                                    colorScheme: colorScheme,
                                    sidebarScale: scale
                                ) {
                                    if let entry = entries[file.path] {
                                        onOpenWorkingTreeDiff(entry)
                                    }
                                }
                            }
                        }
                    } else {
                        ForEach(files) { file in
                            CommitFileItemRow(
                                file: file,
                                depth: 0,
                                showsDirectory: true,
                                colorScheme: colorScheme,
                                sidebarScale: scale
                            ) {
                                if let entry = entries[file.path] {
                                    onOpenWorkingTreeDiff(entry)
                                }
                            }
                        }
                    }
                }
                .padding(.vertical, 8)
                .padding(.horizontal, 8)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            Divider().opacity(0.35)

            // Far-right vertical action strip (exact vscode-git-graph controls: X, Tree, List)
            VStack(spacing: 4) {
                Button(action: onClose) {
                    Image(systemName: "xmark")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.primary.opacity(0.78))
                        .frame(width: 24, height: 24)
                        .contentShape(Rectangle())
                }
                .buttonStyle(VSCodeIconButtonStyle())
                .help("Close")

                Button {
                    onToggleViewAsTree(true)
                } label: {
                    Image(systemName: "list.bullet.indent")
                        .font(.system(size: 12, weight: .regular))
                        .foregroundStyle(viewAsTree ? Color.primary : Color.secondary)
                        .frame(width: 24, height: 24)
                        .contentShape(Rectangle())
                }
                .buttonStyle(VSCodeIconButtonStyle(cornerRadius: 4, isActive: viewAsTree))
                .help("View Files as Tree")

                Button {
                    onToggleViewAsTree(false)
                } label: {
                    Image(systemName: "list.bullet")
                        .font(.system(size: 12, weight: .regular))
                        .foregroundStyle(!viewAsTree ? Color.primary : Color.secondary)
                        .frame(width: 24, height: 24)
                        .contentShape(Rectangle())
                }
                .buttonStyle(VSCodeIconButtonStyle(cornerRadius: 4, isActive: !viewAsTree))
                .help("View Files as List")

                Spacer(minLength: 0)
            }
            .padding(.vertical, 6)
            .padding(.horizontal, 4)
            .frame(width: 32)
        }
        .background(
            colorScheme == .dark
                ? Color.white.opacity(0.03)
                : Color.black.opacity(0.025)
        )
        .overlay(
            Rectangle()
                .frame(height: 1)
                .foregroundStyle(Color(nsColor: .separatorColor).opacity(0.45)),
            alignment: .top
        )
        .overlay(
            Rectangle()
                .frame(height: 1)
                .foregroundStyle(Color(nsColor: .separatorColor).opacity(0.45)),
            alignment: .bottom
        )
    }
}
