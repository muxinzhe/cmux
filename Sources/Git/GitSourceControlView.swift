import AppKit
import CmuxFoundation
import SwiftUI

struct GitSourceControlView: View {
    @ObservedObject var store: GitSourceControlStore
    let onOpenFilePreview: (String) -> Void
    let onOpenGitGraph: () -> Void
    var onOpenDiffTab: ((String, String, String?, @escaping @Sendable () async throws -> GitFileDiff) -> Void)?

    @Environment(\.colorScheme) private var colorScheme
    @ObservedObject private var fontScale = CmuxSidebarFontScaleObserver.shared
    @AppStorage("gitSourceControl.viewAsTree") private var viewAsTree = false
    @State private var collapsedFolderIds: Set<String> = []
    @State private var isRepositoriesExpanded = true
    @State private var isRootSubmodulesExpanded = true
    @State private var isChangesSectionExpanded = true
    @State private var isRepoExpanded = true
    @State private var isMergeExpanded = true
    @State private var isStagedExpanded = true
    @State private var isChangesExpanded = true
    @State private var isStashesExpanded = false
    @State private var pendingDiscardEntry: GitChangeEntry?
    @State private var pendingDiscardFolder: (label: String, entries: [GitChangeEntry])?
    @State private var showDiscardAllConfirm = false
    @State private var showNewBranchSheet = false
    @State private var newBranchName = ""
    @State private var showStashSheet = false
    @State private var stashMessage = ""

    var body: some View {
        VStack(spacing: 0) {
            if let summary = store.summary {
                topTitleBar(summary: summary)
                bannerArea
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        if !store.workspaceSubmodules.isEmpty {
                            repositoriesSection(summary: summary)
                            Divider().opacity(0.6)
                        }
                        changesPanelSection(summary: summary)
                    }
                }
            } else if store.isLoadingSummary {
                VStack(spacing: 8) {
                    ProgressView()
                        .controlSize(.small)
                    Text("Loading repository…")
                        .cmuxSidebarFont(size: 12, sidebarScale: fontScale.sidebarScale)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                notARepositoryView
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .confirmationDialog(
            "Discard Changes?",
            isPresented: Binding(
                get: { pendingDiscardEntry != nil },
                set: { if !$0 { pendingDiscardEntry = nil } }
            ),
            titleVisibility: .visible
        ) {
            Button("Discard Changes", role: .destructive) {
                if let entry = pendingDiscardEntry {
                    store.discardFile(entry)
                }
                pendingDiscardEntry = nil
            }
            Button("Cancel", role: .cancel) {
                pendingDiscardEntry = nil
            }
        } message: {
            if let entry = pendingDiscardEntry {
                Text(entry.isUntracked
                     ? "This will permanently delete untracked file \"\(entry.path)\"."
                     : "This will permanently discard unstaged changes in \"\(entry.path)\".")
            }
        }
        .confirmationDialog(
            "Discard Folder Changes?",
            isPresented: Binding(
                get: { pendingDiscardFolder != nil },
                set: { if !$0 { pendingDiscardFolder = nil } }
            ),
            titleVisibility: .visible
        ) {
            Button("Discard Changes", role: .destructive) {
                if let folder = pendingDiscardFolder {
                    store.discardFiles(folder.entries, label: folder.label)
                }
                pendingDiscardFolder = nil
            }
            Button("Cancel", role: .cancel) {
                pendingDiscardFolder = nil
            }
        } message: {
            if let folder = pendingDiscardFolder {
                Text("This will permanently discard changes in \(folder.entries.count) file(s) under \"\(folder.label)\".")
            }
        }
        .confirmationDialog(
            "Discard All Unstaged Changes?",
            isPresented: $showDiscardAllConfirm,
            titleVisibility: .visible
        ) {
            Button("Discard All", role: .destructive) {
                store.discardAllUnstaged()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This will permanently revert all unstaged files and remove untracked files.")
        }
        .sheet(isPresented: $showNewBranchSheet) {
            newBranchSheet
        }
        .sheet(isPresented: $showStashSheet) {
            stashSheet
        }
    }

    // MARK: - VS Code Top Title Bar ("SOURCE CONTROL")

    private func topTitleBar(summary: GitRepoSummary) -> some View {
        let scale = fontScale.sidebarScale
        return HStack(spacing: 6) {
            Text("SOURCE CONTROL")
                .cmuxSidebarFont(size: 11, weight: .regular, sidebarScale: scale)
                .tracking(0.3)
                .foregroundStyle(.secondary)
            Spacer(minLength: 4)
            moreActionsMenu(summary: summary)
        }
        .padding(.horizontal, 12)
        .frame(height: max(26, CmuxSidebarFontScaleObserver.scaledSize(28)))
    }

    // MARK: - REPOSITORIES Section (interactive root repo + submodules switcher)

    @ViewBuilder
    private func repositoriesSection(summary: GitRepoSummary) -> some View {
        let scale = fontScale.sidebarScale
        let rootPath = store.workspaceRootRepoPath.isEmpty ? summary.repoRoot : store.workspaceRootRepoPath
        let rootName = store.workspaceRootRepoName.isEmpty ? summary.repoName : store.workspaceRootRepoName
        let isRootSelected = summary.repoRoot == rootPath

        GitRepositoriesSectionHeader(
            isExpanded: $isRepositoriesExpanded,
            sidebarScale: scale
        )

        if isRepositoriesExpanded {
            GitRepositoryRowView(
                name: rootName,
                fullPath: rootPath,
                isRoot: true,
                isSelected: isRootSelected,
                isSubmodulesExpanded: isRootSubmodulesExpanded,
                branchText: store.workspaceRootHasChanges
                    ? "\(store.workspaceRootBranchName)*"
                    : store.workspaceRootBranchName,
                syncText: (store.workspaceRootUpstream != nil || store.workspaceRootAhead > 0 || store.workspaceRootBehind > 0)
                    ? "\(store.workspaceRootBehind)↓ \(store.workspaceRootAhead)↑"
                    : nil,
                sidebarScale: scale,
                onToggleSubmodules: {
                    isRootSubmodulesExpanded.toggle()
                },
                onSelect: {
                    store.selectRepository(path: rootPath)
                },
                onOpenGitGraph: {
                    store.selectRepository(path: rootPath, loadGraph: true)
                    onOpenGitGraph()
                }
            )

            if isRootSubmodulesExpanded {
                ForEach(store.workspaceSubmodules) { sub in
                    let subPath = (rootPath as NSString).appendingPathComponent(sub.path)
                    let isSubSelected = summary.repoRoot == subPath
                    GitRepositoryRowView(
                        name: sub.name,
                        fullPath: subPath,
                        isRoot: false,
                        isSelected: isSubSelected,
                        isSubmodulesExpanded: false,
                        branchText: sub.displayRef,
                        syncText: nil,
                        sidebarScale: scale,
                        onToggleSubmodules: nil,
                        onSelect: {
                            store.selectRepository(path: subPath)
                        },
                        onOpenGitGraph: {
                            store.selectRepository(path: subPath, loadGraph: true)
                            onOpenGitGraph()
                        }
                    )
                }
            }
        }
    }

    // MARK: - CHANGES Panel Section

    @ViewBuilder
    private func changesPanelSection(summary: GitRepoSummary) -> some View {
        let scale = fontScale.sidebarScale
        // Section Bar: "v CHANGES" + right toolbar icons
        HStack(spacing: 4) {
            Button {
                isChangesSectionExpanded.toggle()
            } label: {
                HStack(spacing: 4) {
                    VSCodeSidebarSymbolIcon(
                        systemName: isChangesSectionExpanded ? "chevron.down" : "chevron.right",
                        size: 9,
                        weight: .semibold,
                        tint: .secondary,
                        sidebarScale: scale
                    )
                    .frame(width: 12)
                    Text("CHANGES")
                        .cmuxSidebarFont(size: 11, weight: .bold, sidebarScale: scale)
                        .foregroundStyle(.primary.opacity(0.82))
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            Spacer(minLength: 4)

            Button {
                viewAsTree.toggle()
            } label: {
                VSCodeSidebarSymbolIcon(
                    systemName: viewAsTree ? "list.bullet" : "list.bullet.indent",
                    size: 11.5,
                    tint: .secondary,
                    sidebarScale: scale
                )
                .frame(width: 22, height: 22)
                .contentShape(Rectangle())
            }
            .buttonStyle(VSCodeIconButtonStyle())
            .help(viewAsTree ? "View as List" : "View as Tree")

            Button(action: onOpenGitGraph) {
                VSCodeGitGraphIcon(size: CmuxSidebarFontScaleObserver.scaledSize(14), lineWidth: 1.25)
                    .foregroundStyle(.secondary)
                    .frame(width: 22, height: 22)
                    .contentShape(Rectangle())
            }
            .buttonStyle(VSCodeIconButtonStyle())
            .help("View Git Graph")

            Button {
                store.refreshAll()
            } label: {
                if store.isLoadingSummary || store.isOperating {
                    ProgressView()
                        .controlSize(.mini)
                        .frame(width: 22, height: 22)
                } else {
                    VSCodeSidebarSymbolIcon(
                        systemName: "arrow.clockwise",
                        size: 11.5,
                        tint: .secondary,
                        sidebarScale: scale
                    )
                    .frame(width: 22, height: 22)
                    .contentShape(Rectangle())
                }
            }
            .buttonStyle(VSCodeIconButtonStyle())
            .help("Refresh")

            moreActionsMenu(summary: summary)
        }
        .padding(.horizontal, 8)
        .frame(height: max(22, CmuxSidebarFontScaleObserver.scaledSize(24)))

        if isChangesSectionExpanded {
            // Repo Row: "v [repo] cmux   [branch] main*  [sync] 0↓ 2↑  [pull]  [graph]  [↻]  [...]"
            repoHeaderRow(summary: summary)

            if isRepoExpanded {
                GitCommitBoxView(
                    summary: summary,
                    isAmend: store.isAmend,
                    isOperating: store.isOperating,
                    amendSeedMessage: store.amendSeedMessage,
                    sidebarScale: scale,
                    onCommit: { message, andPush, clearDraft in
                        store.commit(message: message, andPush: andPush, onSuccess: clearDraft)
                    },
                    onToggleAmend: { currentDraft in
                        store.toggleAmend(currentDraft: currentDraft)
                    }
                )

                changesSubsections(summary: summary)
            }
        }
    }

    private func repoHeaderRow(summary: GitRepoSummary) -> some View {
        let scale = fontScale.sidebarScale
        return HStack(spacing: 4) {
            Button {
                isRepoExpanded.toggle()
            } label: {
                HStack(spacing: 4) {
                    VSCodeSidebarSymbolIcon(
                        systemName: isRepoExpanded ? "chevron.down" : "chevron.right",
                        size: 8.5,
                        weight: .medium,
                        tint: .secondary,
                        sidebarScale: scale
                    )
                    .frame(width: 12)
                    VSCodeRepoIcon(size: CmuxSidebarFontScaleObserver.scaledSize(13))
                        .foregroundStyle(.primary.opacity(0.75))
                    Text(summary.repoName)
                        .cmuxSidebarFont(size: 12.5, weight: .regular, sidebarScale: scale)
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            Spacer(minLength: 4)

            // Branch Picker Menu (VS Code style: "[source-control] main*")
            VSCodePopupMenuButton(items: {
                var items: [VSCodePopupMenuItem] = []
                if !summary.localBranches.isEmpty {
                    items.append(.header("Local Branches"))
                    for branch in summary.localBranches {
                        let name = branch.name
                        let isCurrent = branch.isCurrent
                        items.append(.item(name, isSelected: isCurrent) {
                            if !isCurrent {
                                store.checkoutBranch(name)
                            }
                        })
                    }
                }
                if !summary.remoteBranches.isEmpty {
                    items.append(.separator)
                    items.append(.header("Remote Branches"))
                    for branch in summary.remoteBranches.prefix(30) {
                        let name = branch.name
                        items.append(.item(name) {
                            store.checkoutBranch(name)
                        })
                    }
                }
                items.append(.separator)
                items.append(.item("Create New Branch…") {
                    newBranchName = ""
                    showNewBranchSheet = true
                })
                return items
            }) {
                HStack(spacing: 3) {
                    VSCodeSourceControlIcon(size: CmuxSidebarFontScaleObserver.scaledSize(12.5), lineWidth: 1.25)
                        .foregroundStyle(.primary.opacity(0.75))
                    Text(summary.hasChanges ? "\(summary.branchName)*" : summary.branchName)
                        .cmuxSidebarFont(size: 11.5, sidebarScale: scale)
                        .foregroundStyle(.primary.opacity(0.85))
                        .lineLimit(1)
                }
                .contentShape(Rectangle())
            }
            .help("Checkout branch…")

            syncStatusButton(summary: summary)

            Button {
                store.pull()
            } label: {
                VSCodeSidebarSymbolIcon(
                    systemName: "arrow.down.to.line",
                    size: 11,
                    tint: .primary.opacity(0.72),
                    sidebarScale: scale
                )
                .frame(width: 20, height: 20)
                .contentShape(Rectangle())
            }
            .buttonStyle(VSCodeIconButtonStyle())
            .help("Pull")

            Button(action: onOpenGitGraph) {
                VSCodeGitGraphIcon(size: CmuxSidebarFontScaleObserver.scaledSize(13.5), lineWidth: 1.25)
                    .foregroundStyle(.primary.opacity(0.78))
                    .frame(width: 20, height: 20)
                    .contentShape(Rectangle())
            }
            .buttonStyle(VSCodeIconButtonStyle())
            .help("View Git Graph")

            Button {
                store.refreshAll()
            } label: {
                VSCodeSidebarSymbolIcon(
                    systemName: "arrow.clockwise",
                    size: 11,
                    tint: .primary.opacity(0.72),
                    sidebarScale: scale
                )
                .frame(width: 20, height: 20)
                .contentShape(Rectangle())
            }
            .buttonStyle(VSCodeIconButtonStyle())
            .help("Refresh")
        }
        .padding(.horizontal, 10)
        .frame(height: max(22, CmuxSidebarFontScaleObserver.scaledSize(24)))
    }

    private func syncStatusButton(summary: GitRepoSummary) -> some View {
        let scale = fontScale.sidebarScale
        return Button {
            if summary.behind > 0 {
                store.pull()
            } else if summary.ahead > 0 {
                store.push()
            } else {
                store.fetch()
            }
        } label: {
            HStack(spacing: 2) {
                VSCodeSidebarSymbolIcon(
                    systemName: "arrow.triangle.2.circlepath",
                    size: 10.5,
                    tint: .primary.opacity(0.75),
                    sidebarScale: scale
                )
                if summary.upstream != nil || summary.ahead > 0 || summary.behind > 0 {
                    Text("\(summary.behind)↓ \(summary.ahead)↑")
                        .cmuxSidebarFont(size: 10.5, design: .monospaced, sidebarScale: scale)
                }
            }
            .foregroundStyle(.primary.opacity(0.75))
            .padding(.horizontal, 4)
            .frame(height: 20)
            .contentShape(Rectangle())
        }
        .buttonStyle(VSCodeIconButtonStyle())
        .help("Synchronize Changes (\(summary.behind)↓ \(summary.ahead)↑)")
    }

    private func moreActionsMenu(summary: GitRepoSummary) -> some View {
        VSCodePopupMenuButton(items: {
            var items: [VSCodePopupMenuItem] = [
                .item("Fetch All") { store.fetch() },
                .item("Pull") { store.pull() },
                .item("Push") { store.push() },
                .separator,
                .item("View Git Graph") { onOpenGitGraph() },
                .separator,
                .item("Create New Branch…") {
                    newBranchName = ""
                    showNewBranchSheet = true
                },
                .item("Stash Changes…") {
                    stashMessage = ""
                    showStashSheet = true
                },
            ]
            if !summary.stashes.isEmpty {
                items.append(.item("Pop Latest Stash") { store.stashPop() })
            }
            items.append(.separator)
            items.append(.item(store.isAmend ? "Disable Amend Mode" : "Amend Last Commit") {
                store.toggleAmend(currentDraft: "")
            })
            if !summary.unstagedChanges.isEmpty {
                items.append(.separator)
                items.append(.item("Discard All Unstaged Changes…") {
                    showDiscardAllConfirm = true
                })
            }
            return items
        }) {
            VSCodeSidebarSymbolIcon(
                systemName: "ellipsis",
                size: 11.5,
                tint: .secondary,
                appliesGlobalFontMagnification: false
            )
            .frame(width: 22, height: 22)
            .contentShape(Rectangle())
        }
        .help("Views and More Actions…")
    }

    // MARK: - Banners

    @ViewBuilder
    private var bannerArea: some View {
        if let error = store.errorMessage {
            HStack(alignment: .top, spacing: 6) {
                VSCodeSidebarSymbolIcon(
                    systemName: "exclamationmark.triangle.fill",
                    size: 10.5,
                    tint: .red,
                    appliesGlobalFontMagnification: false
                )
                Text(error)
                    .font(.system(size: 11))
                    .foregroundStyle(.primary)
                    .lineLimit(3)
                Spacer(minLength: 4)
                Button {
                    store.errorMessage = nil
                } label: {
                    VSCodeSidebarSymbolIcon(
                        systemName: "xmark",
                        size: 9,
                        tint: .secondary,
                        appliesGlobalFontMagnification: false
                    )
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(Color.red.opacity(0.12))
        } else if let status = store.statusBanner {
            HStack(spacing: 6) {
                VSCodeSidebarSymbolIcon(
                    systemName: "checkmark.circle.fill",
                    size: 10.5,
                    tint: Color(red: 0.35, green: 0.78, blue: 0.45),
                    appliesGlobalFontMagnification: false
                )
                Text(status)
                    .font(.system(size: 11))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                Spacer(minLength: 4)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(Color.green.opacity(0.10))
        }
    }

    // MARK: - Subsections (Merge Changes / Staged Changes / Changes / Stashes)

    @ViewBuilder
    private func changesSubsections(summary: GitRepoSummary) -> some View {
        let selectedId = store.selectedChangeEntry?.id

        if !summary.mergeConflicts.isEmpty {
            GitSectionHeaderView(
                title: "Merge Changes",
                count: summary.mergeConflicts.count,
                isExpanded: $isMergeExpanded
            ) {
                EmptyView()
            }
            if isMergeExpanded {
                changeEntriesView(entries: summary.mergeConflicts, section: .mergeConflicts, repoRoot: summary.repoRoot, selectedId: selectedId)
            }
        }

        if !summary.stagedChanges.isEmpty {
            GitSectionHeaderView(
                title: "Staged Changes",
                count: summary.stagedChanges.count,
                isExpanded: $isStagedExpanded
            ) {
                Button {
                    store.unstageAll()
                } label: {
                    VSCodeSidebarSymbolIcon(
                        systemName: "minus",
                        size: 11,
                        weight: .medium,
                        tint: .secondary,
                        appliesGlobalFontMagnification: false
                    )
                    .frame(width: 20, height: 18)
                }
                .buttonStyle(.plain)
                .help("Unstage All Changes")
            }
            if isStagedExpanded {
                changeEntriesView(entries: summary.stagedChanges, section: .staged, repoRoot: summary.repoRoot, selectedId: selectedId)
            }
        }

        GitSectionHeaderView(
            title: "Changes",
            count: summary.unstagedChanges.count,
            isExpanded: $isChangesExpanded
        ) {
            if !summary.unstagedChanges.isEmpty {
                Button {
                    showDiscardAllConfirm = true
                } label: {
                    VSCodeSidebarSymbolIcon(
                        systemName: "arrow.uturn.backward",
                        size: 10.5,
                        tint: .secondary,
                        appliesGlobalFontMagnification: false
                    )
                    .frame(width: 20, height: 18)
                }
                .buttonStyle(.plain)
                .help("Discard All Changes")

                Button {
                    store.stageAll()
                } label: {
                    VSCodeSidebarSymbolIcon(
                        systemName: "plus",
                        size: 11,
                        weight: .medium,
                        tint: .secondary,
                        appliesGlobalFontMagnification: false
                    )
                    .frame(width: 20, height: 18)
                }
                .buttonStyle(.plain)
                .help("Stage All Changes")
            }
        }
        if isChangesExpanded {
            if summary.unstagedChanges.isEmpty && summary.stagedChanges.isEmpty && summary.mergeConflicts.isEmpty {
                HStack(spacing: 6) {
                    VSCodeSidebarSymbolIcon(
                        systemName: "checkmark.circle",
                        size: 11,
                        tint: .secondary.opacity(0.7),
                        appliesGlobalFontMagnification: false
                    )
                    Text("No changes in working tree")
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                }
                .padding(.horizontal, 24)
                .padding(.vertical, 8)
            } else {
                changeEntriesView(entries: summary.unstagedChanges, section: .unstaged, repoRoot: summary.repoRoot, selectedId: selectedId)
            }
        }

        if !summary.stashes.isEmpty {
            GitSectionHeaderView(
                title: "Stashes",
                count: summary.stashes.count,
                isExpanded: $isStashesExpanded
            ) {
                Button {
                    stashMessage = ""
                    showStashSheet = true
                } label: {
                    VSCodeSidebarSymbolIcon(
                        systemName: "plus",
                        size: 11,
                        weight: .medium,
                        tint: .secondary,
                        appliesGlobalFontMagnification: false
                    )
                    .frame(width: 20, height: 18)
                }
                .buttonStyle(.plain)
                .help("Stash Changes")
            }
            if isStashesExpanded {
                ForEach(summary.stashes) { stash in
                    stashRow(stash: stash)
                }
            }
        }
    }

    @ViewBuilder
    private func changeEntriesView(
        entries: [GitChangeEntry],
        section: GitChangeSection,
        repoRoot: String,
        selectedId: String?
    ) -> some View {
        if viewAsTree {
            let visibleRows = GitChangeTreeBuilder.visibleRows(
                entries: entries,
                section: section,
                collapsedFolderIds: collapsedFolderIds
            )
            ForEach(visibleRows) { row in
                switch row.kind {
                case .folder(let folder):
                    let isExpanded = !collapsedFolderIds.contains(folder.id)
                    GitTreeFolderRowView(
                        folder: folder,
                        depth: row.depth,
                        isExpanded: isExpanded,
                        isStagedSection: section == .staged,
                        sidebarScale: fontScale.sidebarScale,
                        onToggleExpand: {
                            if isExpanded {
                                collapsedFolderIds.insert(folder.id)
                            } else {
                                collapsedFolderIds.remove(folder.id)
                            }
                        },
                        onStageAll: { store.stageFiles(folder.entries) },
                        onUnstageAll: { store.unstageFiles(folder.entries) },
                        onDiscardAll: {
                            pendingDiscardFolder = (label: folder.fullPath, entries: folder.entries)
                        }
                    )
                case .file(let entry):
                    changeRow(
                        entry: entry,
                        repoRoot: repoRoot,
                        isSelected: selectedId == entry.id,
                        depth: row.depth,
                        showsSubtitle: false
                    )
                }
            }
        } else {
            ForEach(entries) { entry in
                changeRow(
                    entry: entry,
                    repoRoot: repoRoot,
                    isSelected: selectedId == entry.id,
                    depth: 0,
                    showsSubtitle: true
                )
            }
        }
    }

    private func changeRow(
        entry: GitChangeEntry,
        repoRoot: String,
        isSelected: Bool,
        depth: Int = 0,
        showsSubtitle: Bool = true
    ) -> some View {
        GitChangeRowView(
            entry: entry,
            repoRoot: repoRoot,
            isSelected: isSelected,
            colorScheme: colorScheme,
            sidebarScale: fontScale.sidebarScale,
            depth: depth,
            showsSubtitle: showsSubtitle,
            onSelect: { openChangeDiffTab(entry, in: repoRoot) },
            onOpenFile: { openFile(entry, in: repoRoot) },
            onStage: { store.stageFile(entry) },
            onUnstage: { store.unstageFile(entry) },
            onDiscard: { pendingDiscardEntry = entry }
        )
    }

    private func stashRow(stash: GitStashEntry) -> some View {
        let scale = fontScale.sidebarScale
        return HStack(spacing: 6) {
            VSCodeSidebarSymbolIcon(
                systemName: "archivebox",
                size: 11,
                tint: .secondary,
                sidebarScale: scale
            )
            .frame(width: 15)

            Text(stash.message)
                .cmuxSidebarFont(size: 12, sidebarScale: scale)
                .lineLimit(1)
            Text(stash.relativeDate)
                .cmuxSidebarFont(size: 10.5, sidebarScale: scale)
                .foregroundStyle(.secondary)
                .lineLimit(1)

            Spacer(minLength: 4)
        }
        .padding(.leading, 26)
        .padding(.trailing, 10)
        .frame(height: max(20, CmuxSidebarFontScaleObserver.scaledSize(22)))
        .contentShape(Rectangle())
        .contextMenu {
            Button("Apply Stash") { store.stashApply(refName: stash.refName) }
            Button("Pop Stash") { store.stashPop(refName: stash.refName) }
            Divider()
            Button("Drop Stash", role: .destructive) { store.stashDrop(refName: stash.refName) }
        }
    }

    // MARK: - Empty State & Sheets

    private var notARepositoryView: some View {
        VStack(spacing: 12) {
            VSCodeSourceControlIcon(size: 32, lineWidth: 1.8)
                .foregroundStyle(.secondary.opacity(0.55))
            Text("No Source Control Providers")
                .font(.system(size: 13, weight: .semibold))
            Text(store.directoryPath.isEmpty
                 ? "Open a workspace folder to use Source Control."
                 : "The folder currently open doesn't have a Git repository.")
                .font(.system(size: 11.5))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 18)
            if !store.directoryPath.isEmpty {
                Button {
                    store.initRepository()
                } label: {
                    Text("Initialize Repository")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 6)
                        .background(VSCodeGitPalette.primaryBlue, in: RoundedRectangle(cornerRadius: 3))
                }
                .buttonStyle(.plain)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var newBranchSheet: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Create New Branch")
                .font(.headline)
            TextField("Branch name (e.g. feat/my-feature)", text: $newBranchName)
                .textFieldStyle(.roundedBorder)
                .frame(width: 280)
                .onSubmit { submitNewBranch() }
            HStack {
                Spacer()
                Button("Cancel") { showNewBranchSheet = false }
                    .keyboardShortcut(.cancelAction)
                Button("Create") { submitNewBranch() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(newBranchName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(16)
    }

    private var stashSheet: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Stash Changes")
                .font(.headline)
            TextField("Optional stash message", text: $stashMessage)
                .textFieldStyle(.roundedBorder)
                .frame(width: 280)
                .onSubmit { submitStash() }
            HStack {
                Spacer()
                Button("Cancel") { showStashSheet = false }
                    .keyboardShortcut(.cancelAction)
                Button("Stash") { submitStash() }
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(16)
    }

    private func submitNewBranch() {
        let trimmed = newBranchName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        showNewBranchSheet = false
        store.createBranch(name: trimmed)
    }

    private func submitStash() {
        let msg = stashMessage
        showStashSheet = false
        store.stashPush(message: msg)
    }

    private func openChangeDiffTab(_ entry: GitChangeEntry, in repoRoot: String) {
        store.selectedChangeEntry = entry
        let fullPath = (repoRoot as NSString).appendingPathComponent(entry.path)
        let suffix = entry.isStaged ? "Index" : (entry.isUntracked ? "Untracked" : "Working Tree")
        let service = store.currentService
        onOpenDiffTab?(
            "wt:\(repoRoot):\(entry.id)",
            "\(entry.displayFileName) (\(suffix))",
            fullPath
        ) {
            try await service.loadWorkingTreeDiff(repoRoot: repoRoot, entry: entry)
        }
    }

    private func openFile(_ entry: GitChangeEntry, in repoRoot: String) {
        let fullPath = (repoRoot as NSString).appendingPathComponent(entry.path)
        if !store.isRemote {
            guard FileManager.default.fileExists(atPath: fullPath) else { return }
        }
        FilePreviewOpenIntentCoordinator.shared.markNextOpenPreview()
        onOpenFilePreview(fullPath)
    }
}

// MARK: - VS Code Commit Box & Split Blue Commit Button (isolated state)

private struct GitCommitBoxView: View {
    let summary: GitRepoSummary
    let isAmend: Bool
    let isOperating: Bool
    let amendSeedMessage: String?
    let sidebarScale: CGFloat
    let onCommit: (String, Bool, @escaping @MainActor () -> Void) -> Void
    let onToggleAmend: (String) -> Void

    @State private var draftMessage: String = ""
    @State private var isCommitHover = false
    @FocusState private var isInputFocused: Bool

    private var canCommit: Bool {
        guard !isOperating else { return false }
        let hasText = !draftMessage.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        if isAmend { return true }
        return hasText && summary.hasChanges
    }

    private var placeholderText: String {
        if isAmend {
            return "Amend message (⌘Enter on \"\(summary.branchName)\")"
        }
        return "Message (⌘Enter to commit on \"\(summary.branchName)\")"
    }

    var body: some View {
        let buttonHeight = max(25, CmuxSidebarFontScaleObserver.scaledSize(27))
        VStack(spacing: 7) {
            // VS Code crisp single/multi-line input with blue focus ring
            ZStack(alignment: .topLeading) {
                if draftMessage.isEmpty {
                    Text(placeholderText)
                        .cmuxSidebarFont(size: 12.5, sidebarScale: sidebarScale)
                        .foregroundStyle(.secondary.opacity(0.68))
                        .lineLimit(1)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 5)
                        .allowsHitTesting(false)
                }
                TextEditor(text: $draftMessage)
                    .cmuxSidebarFont(size: 12.5, sidebarScale: sidebarScale)
                    .scrollContentBackground(.hidden)
                    .focused($isInputFocused)
                    .padding(.horizontal, 3)
                    .padding(.vertical, 2)
                    .frame(
                        minHeight: max(26, CmuxSidebarFontScaleObserver.scaledSize(28)),
                        maxHeight: max(68, CmuxSidebarFontScaleObserver.scaledSize(76))
                    )
            }
            .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 3))
            .overlay(
                RoundedRectangle(cornerRadius: 3)
                    .strokeBorder(
                        isInputFocused ? VSCodeGitPalette.primaryBlue : Color.primary.opacity(0.16),
                        lineWidth: isInputFocused ? 1.5 : 0.8
                    )
            )

            // VS Code Split Blue Commit Button: "[ ✓ Commit  | v ]"
            HStack(spacing: 0) {
                Button {
                    onCommit(draftMessage, false) { draftMessage = "" }
                } label: {
                    HStack(spacing: 5) {
                        VSCodeSidebarSymbolIcon(
                            systemName: "checkmark",
                            size: 11,
                            weight: .medium,
                            tint: .white,
                            sidebarScale: sidebarScale
                        )
                        Text(isAmend ? "Commit (Amend)" : "Commit")
                            .cmuxSidebarFont(size: 12.5, weight: .medium, sidebarScale: sidebarScale)
                    }
                    .foregroundStyle(.white)
                    .frame(maxWidth: .infinity)
                    .frame(height: buttonHeight)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .keyboardShortcut(.return, modifiers: .command)
                .disabled(!canCommit)

                Rectangle()
                    .fill(Color.white.opacity(0.28))
                    .frame(width: 1, height: buttonHeight * 0.66)

                VSCodePopupMenuButton(items: {
                    [
                        .item("Commit") { onCommit(draftMessage, false) { draftMessage = "" } },
                        .item("Commit & Push") { onCommit(draftMessage, true) { draftMessage = "" } },
                        .separator,
                        .item(isAmend ? "Disable Amend" : "Commit (Amend)") {
                            onToggleAmend(draftMessage)
                        },
                    ]
                }) {
                    VSCodeSidebarSymbolIcon(
                        systemName: "chevron.down",
                        size: 9.5,
                        weight: .semibold,
                        tint: .white,
                        sidebarScale: sidebarScale
                    )
                    .frame(width: 26, height: buttonHeight)
                    .contentShape(Rectangle())
                }
                .disabled(isOperating)
            }
            .background(
                (canCommit
                    ? (isCommitHover ? VSCodeGitPalette.primaryBlueHover : VSCodeGitPalette.primaryBlue)
                    : VSCodeGitPalette.primaryBlue.opacity(0.42)),
                in: RoundedRectangle(cornerRadius: 3)
            )
            .animation(.easeOut(duration: 0.12), value: isCommitHover)
            .vscodePointingHandHover { hovering in
                isCommitHover = hovering
            }
        }
        .padding(.horizontal, 12)
        .padding(.top, 4)
        .padding(.bottom, 8)
        .onChange(of: amendSeedMessage) { _, seed in
            if let seed, draftMessage.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                draftMessage = seed
            }
        }
    }
}

// MARK: - VS Code Title-Case Collapsible Group Header ("v Changes    [14]")

private struct GitSectionHeaderView<Actions: View>: View {
    let title: String
    let count: Int
    @Binding var isExpanded: Bool
    @ViewBuilder let actions: () -> Actions

    @ObservedObject private var fontScale = CmuxSidebarFontScaleObserver.shared
    @State private var isHovered = false

    var body: some View {
        let scale = fontScale.sidebarScale
        HStack(spacing: 4) {
            Button {
                isExpanded.toggle()
            } label: {
                HStack(spacing: 4) {
                    VSCodeSidebarSymbolIcon(
                        systemName: isExpanded ? "chevron.down" : "chevron.right",
                        size: 9,
                        weight: .medium,
                        tint: .secondary,
                        sidebarScale: scale
                    )
                    .frame(width: 12)
                    Text(title)
                        .cmuxSidebarFont(size: 12.5, weight: .regular, sidebarScale: scale)
                        .foregroundStyle(.primary.opacity(0.88))
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            Spacer(minLength: 4)

            if isHovered {
                HStack(spacing: 2) {
                    actions()
                }
            }

            Text("\(count)")
                .cmuxSidebarFont(size: 11, weight: .medium, design: .rounded, sidebarScale: scale)
                .foregroundStyle(.secondary)
                .padding(.horizontal, 6)
                .padding(.vertical, 1)
                .background(Color.primary.opacity(0.10), in: Capsule())
        }
        .padding(.horizontal, 10)
        .frame(height: max(22, CmuxSidebarFontScaleObserver.scaledSize(24)))
        .background(isHovered ? Color.primary.opacity(0.04) : Color.clear)
        .animation(.easeOut(duration: 0.10), value: isHovered)
        .contentShape(Rectangle())
        .vscodePointingHandHover { isHovered = $0 }
    }
}

// MARK: - High-Density VS Code File Row (real file icon + crisp status letter)

private struct GitChangeRowView: View {
    let entry: GitChangeEntry
    let repoRoot: String
    let isSelected: Bool
    let colorScheme: ColorScheme
    let sidebarScale: CGFloat
    var depth: Int = 0
    var showsSubtitle: Bool = true
    let onSelect: () -> Void
    let onOpenFile: () -> Void
    let onStage: () -> Void
    let onUnstage: () -> Void
    let onDiscard: () -> Void

    @State private var isHovered = false

    var body: some View {
        let statusColor = VSCodeGitPalette.statusColor(for: entry.displayCode, scheme: colorScheme)

        HStack(spacing: 6) {
            VSCodeFileIconView(
                fileName: entry.displayFileName,
                size: CmuxSidebarFontScaleObserver.scaledSize(15.5)
            )

            HStack(spacing: 5) {
                Text(entry.displayFileName)
                    .cmuxSidebarFont(size: 12.5, sidebarScale: sidebarScale)
                    .foregroundStyle(entry.displayCode == .deleted ? .secondary : .primary)
                    .strikethrough(entry.displayCode == .deleted)
                    .lineLimit(1)

                if showsSubtitle && !entry.displaySubtitle.isEmpty {
                    Text(entry.displaySubtitle)
                        .cmuxSidebarFont(size: 11.5, sidebarScale: sidebarScale)
                        .foregroundStyle(.secondary.opacity(0.76))
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }

            Spacer(minLength: 4)

            if isHovered {
                HStack(spacing: 1) {
                    Button(action: onOpenFile) {
                        VSCodeSidebarSymbolIcon(
                            systemName: "doc.text",
                            size: 10.5,
                            tint: .secondary,
                            sidebarScale: sidebarScale
                        )
                        .frame(width: 18, height: 18)
                    }
                    .buttonStyle(VSCodeIconButtonStyle())
                    .help("Open File")

                    if !entry.isStaged {
                        Button(action: onDiscard) {
                            VSCodeSidebarSymbolIcon(
                                systemName: "arrow.uturn.backward",
                                size: 10.5,
                                tint: .secondary,
                                sidebarScale: sidebarScale
                            )
                            .frame(width: 18, height: 18)
                        }
                        .buttonStyle(VSCodeIconButtonStyle())
                        .help("Discard Changes")

                        Button(action: onStage) {
                            VSCodeSidebarSymbolIcon(
                                systemName: "plus",
                                size: 11,
                                weight: .medium,
                                tint: .secondary,
                                sidebarScale: sidebarScale
                            )
                            .frame(width: 18, height: 18)
                        }
                        .buttonStyle(VSCodeIconButtonStyle())
                        .help("Stage Changes")
                    } else {
                        Button(action: onUnstage) {
                            VSCodeSidebarSymbolIcon(
                                systemName: "minus",
                                size: 11,
                                weight: .medium,
                                tint: .secondary,
                                sidebarScale: sidebarScale
                            )
                            .frame(width: 18, height: 18)
                        }
                        .buttonStyle(VSCodeIconButtonStyle())
                        .help("Unstage Changes")
                    }
                }
            }

            Text(entry.displayCode.badgeText)
                .cmuxSidebarFont(size: 11.5, weight: .semibold, design: .monospaced, sidebarScale: sidebarScale)
                .foregroundStyle(statusColor)
                .frame(width: max(14, CmuxSidebarFontScaleObserver.scaledSize(14)), alignment: .center)
        }
        .padding(.leading, 24 + CGFloat(depth) * 14)
        .padding(.trailing, 12)
        .frame(height: max(22, CmuxSidebarFontScaleObserver.scaledSize(24)))
        .background(
            isSelected
                ? VSCodeGitPalette.primaryBlue.opacity(0.16)
                : (isHovered ? Color.primary.opacity(0.06) : Color.clear)
        )
        .animation(.easeOut(duration: 0.10), value: isHovered)
        .contentShape(Rectangle())
        .vscodePointingHandHover { isHovered = $0 }
        .onTapGesture {
            if (NSApp.currentEvent?.clickCount ?? 1) >= 2 {
                FilePreviewOpenIntentCoordinator.shared.markNextOpenPinned()
            } else {
                FilePreviewOpenIntentCoordinator.shared.markNextOpenPreview()
            }
            onSelect()
        }
        .contextMenu {
            Button("View Diff") {
                FilePreviewOpenIntentCoordinator.shared.markNextOpenPreview()
                onSelect()
            }
            Button("Open File", action: onOpenFile)
            Divider()
            if entry.isStaged {
                Button("Unstage Changes", action: onUnstage)
            } else {
                Button("Stage Changes", action: onStage)
                Button("Discard Changes…", role: .destructive, action: onDiscard)
            }
            Divider()
            Button("Copy Relative Path") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(entry.path, forType: .string)
            }
            Button("Copy Full Path") {
                let full = (repoRoot as NSString).appendingPathComponent(entry.path)
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(full, forType: .string)
            }
        }
    }
}

// MARK: - VS Code Compact Tree View Support (View as Tree / View as List)

private struct GitChangeTreeFolder: Identifiable {
    let id: String
    let displayName: String
    let fullPath: String
    let entries: [GitChangeEntry]
}

private struct GitChangeVisibleTreeRow: Identifiable {
    enum Kind {
        case folder(GitChangeTreeFolder)
        case file(GitChangeEntry)
    }

    let id: String
    let depth: Int
    let kind: Kind
}

private enum GitChangeTreeBuilder {
    private final class MutableDirNode {
        let name: String
        let fullPath: String
        var dirs: [String: MutableDirNode] = [:]
        var files: [GitChangeEntry] = []

        init(name: String, fullPath: String) {
            self.name = name
            self.fullPath = fullPath
        }

        func collectAllEntries() -> [GitChangeEntry] {
            var all = files
            for dir in dirs.values {
                all.append(contentsOf: dir.collectAllEntries())
            }
            return all
        }
    }

    static func visibleRows(
        entries: [GitChangeEntry],
        section: GitChangeSection,
        collapsedFolderIds: Set<String>
    ) -> [GitChangeVisibleTreeRow] {
        let root = MutableDirNode(name: "", fullPath: "")
        for entry in entries {
            let components = entry.path.split(separator: "/").map(String.init)
            guard components.count > 1 else {
                root.files.append(entry)
                continue
            }
            var current = root
            var runningPath = ""
            for dirName in components.dropLast() {
                runningPath = runningPath.isEmpty ? dirName : "\(runningPath)/\(dirName)"
                if let existing = current.dirs[dirName] {
                    current = existing
                } else {
                    let created = MutableDirNode(name: dirName, fullPath: runningPath)
                    current.dirs[dirName] = created
                    current = created
                }
            }
            current.files.append(entry)
        }

        var result: [GitChangeVisibleTreeRow] = []

        func emitChildren(of dir: MutableDirNode, depth: Int) {
            let sortedDirs = dir.dirs.values.sorted {
                $0.name.localizedStandardCompare($1.name) == .orderedAscending
            }
            for childDir in sortedDirs {
                // VS Code compact folders: fold single-child directory chains like "Sources/Git"
                var compactName = childDir.name
                var leafDir = childDir
                while leafDir.files.isEmpty && leafDir.dirs.count == 1,
                      let onlyChild = leafDir.dirs.values.first {
                    compactName += "/\(onlyChild.name)"
                    leafDir = onlyChild
                }

                let folderId = "\(section.rawValue):dir:\(leafDir.fullPath)"
                let folder = GitChangeTreeFolder(
                    id: folderId,
                    displayName: compactName,
                    fullPath: leafDir.fullPath,
                    entries: leafDir.collectAllEntries()
                )
                result.append(GitChangeVisibleTreeRow(
                    id: folderId,
                    depth: depth,
                    kind: .folder(folder)
                ))

                if !collapsedFolderIds.contains(folderId) {
                    emitChildren(of: leafDir, depth: depth + 1)
                }
            }

            let sortedFiles = dir.files.sorted {
                $0.displayFileName.localizedStandardCompare($1.displayFileName) == .orderedAscending
            }
            for file in sortedFiles {
                result.append(GitChangeVisibleTreeRow(
                    id: file.id,
                    depth: depth,
                    kind: .file(file)
                ))
            }
        }

        emitChildren(of: root, depth: 0)
        return result
    }
}

private struct GitTreeFolderRowView: View {
    let folder: GitChangeTreeFolder
    let depth: Int
    let isExpanded: Bool
    let isStagedSection: Bool
    let sidebarScale: CGFloat
    let onToggleExpand: () -> Void
    let onStageAll: () -> Void
    let onUnstageAll: () -> Void
    let onDiscardAll: () -> Void

    @State private var isHovered = false

    var body: some View {
        HStack(spacing: 5) {
            VSCodeSidebarSymbolIcon(
                systemName: isExpanded ? "chevron.down" : "chevron.right",
                size: 8.5,
                weight: .medium,
                tint: .secondary,
                sidebarScale: sidebarScale
            )
            .frame(width: 11)

            VSCodeFolderIconView(
                folderName: folder.displayName,
                isExpanded: isExpanded,
                size: CmuxSidebarFontScaleObserver.scaledSize(15.5)
            )

            Text(folder.displayName)
                .cmuxSidebarFont(size: 12.5, sidebarScale: sidebarScale)
                .foregroundStyle(.primary.opacity(0.90))
                .lineLimit(1)
                .truncationMode(.middle)

            Spacer(minLength: 4)

            if isHovered {
                HStack(spacing: 1) {
                    if isStagedSection {
                        Button(action: onUnstageAll) {
                            VSCodeSidebarSymbolIcon(
                                systemName: "minus",
                                size: 11,
                                weight: .medium,
                                tint: .secondary,
                                sidebarScale: sidebarScale
                            )
                            .frame(width: 18, height: 18)
                        }
                        .buttonStyle(VSCodeIconButtonStyle())
                        .help("Unstage All in Folder")
                    } else {
                        Button(action: onDiscardAll) {
                            VSCodeSidebarSymbolIcon(
                                systemName: "arrow.uturn.backward",
                                size: 10.5,
                                tint: .secondary,
                                sidebarScale: sidebarScale
                            )
                            .frame(width: 18, height: 18)
                        }
                        .buttonStyle(VSCodeIconButtonStyle())
                        .help("Discard All in Folder")

                        Button(action: onStageAll) {
                            VSCodeSidebarSymbolIcon(
                                systemName: "plus",
                                size: 11,
                                weight: .medium,
                                tint: .secondary,
                                sidebarScale: sidebarScale
                            )
                            .frame(width: 18, height: 18)
                        }
                        .buttonStyle(VSCodeIconButtonStyle())
                        .help("Stage All in Folder")
                    }
                }
            }
        }
        .padding(.leading, 18 + CGFloat(depth) * 14)
        .padding(.trailing, 12)
        .frame(height: max(22, CmuxSidebarFontScaleObserver.scaledSize(24)))
        .background(isHovered ? Color.primary.opacity(0.06) : Color.clear)
        .animation(.easeOut(duration: 0.10), value: isHovered)
        .contentShape(Rectangle())
        .vscodePointingHandHover { isHovered = $0 }
        .onTapGesture(perform: onToggleExpand)
        .contextMenu {
            if isStagedSection {
                Button("Unstage All Changes in Folder", action: onUnstageAll)
            } else {
                Button("Stage All Changes in Folder", action: onStageAll)
                Button("Discard All Changes in Folder…", role: .destructive, action: onDiscardAll)
            }
        }
    }
}

// MARK: - Interactive REPOSITORIES Section Rows

private struct GitRepositoriesSectionHeader: View {
    @Binding var isExpanded: Bool
    let sidebarScale: CGFloat
    @State private var isHovered = false

    var body: some View {
        HStack(spacing: 4) {
            VSCodeSidebarSymbolIcon(
                systemName: isExpanded ? "chevron.down" : "chevron.right",
                size: 9,
                weight: .semibold,
                tint: .secondary,
                sidebarScale: sidebarScale
            )
            .frame(width: 12)
            Text("REPOSITORIES")
                .cmuxSidebarFont(size: 11, weight: .bold, sidebarScale: sidebarScale)
                .foregroundStyle(.primary.opacity(0.82))
            Spacer()
        }
        .padding(.horizontal, 8)
        .frame(height: max(22, CmuxSidebarFontScaleObserver.scaledSize(24)))
        .background(isHovered ? Color.primary.opacity(0.04) : Color.clear)
        .animation(.easeOut(duration: 0.10), value: isHovered)
        .contentShape(Rectangle())
        .vscodePointingHandHover { isHovered = $0 }
        .onTapGesture { isExpanded.toggle() }
    }
}

private struct GitRepositoryRowView: View {
    let name: String
    let fullPath: String
    let isRoot: Bool
    let isSelected: Bool
    let isSubmodulesExpanded: Bool
    let branchText: String
    let syncText: String?
    let sidebarScale: CGFloat
    let onToggleSubmodules: (() -> Void)?
    let onSelect: () -> Void
    let onOpenGitGraph: () -> Void

    @State private var isHovered = false

    var body: some View {
        HStack(spacing: 5) {
            if isRoot {
                Button {
                    onToggleSubmodules?()
                } label: {
                    VSCodeSidebarSymbolIcon(
                        systemName: isSubmodulesExpanded ? "chevron.down" : "chevron.right",
                        size: 8.5,
                        weight: .medium,
                        tint: .secondary,
                        sidebarScale: sidebarScale
                    )
                    .frame(width: 14, height: 18)
                    .contentShape(Rectangle())
                }
                .buttonStyle(VSCodeIconButtonStyle(cornerRadius: 3))

                VSCodeRepoIcon(size: CmuxSidebarFontScaleObserver.scaledSize(13))
                    .foregroundStyle(isSelected ? VSCodeGitPalette.primaryBlue : .secondary)
            } else {
                VSCodeSubmoduleIcon(size: CmuxSidebarFontScaleObserver.scaledSize(12.5))
                    .foregroundStyle(isSelected ? VSCodeGitPalette.primaryBlue : .secondary)
            }

            Text(name)
                .cmuxSidebarFont(size: 12.5, weight: isSelected ? .medium : .regular, sidebarScale: sidebarScale)
                .foregroundStyle(.primary)
                .lineLimit(1)

            Spacer(minLength: 6)

            if isHovered {
                Button(action: onOpenGitGraph) {
                    VSCodeGitGraphIcon(size: CmuxSidebarFontScaleObserver.scaledSize(12.5), lineWidth: 1.2)
                        .foregroundStyle(.secondary)
                        .frame(width: 18, height: 18)
                        .contentShape(Rectangle())
                }
                .buttonStyle(VSCodeIconButtonStyle())
                .help("View Git Graph for \(name)")
            }

            HStack(spacing: 3) {
                if isRoot {
                    VSCodeSourceControlIcon(size: CmuxSidebarFontScaleObserver.scaledSize(12), lineWidth: 1.2)
                        .foregroundStyle(.secondary)
                } else {
                    VSCodeCommitIcon(size: CmuxSidebarFontScaleObserver.scaledSize(11), lineWidth: 1.15)
                        .foregroundStyle(.secondary)
                }
                Text(branchText)
                    .cmuxSidebarFont(size: 11, sidebarScale: sidebarScale)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            .frame(maxWidth: 130, alignment: .trailing)

            if let syncText {
                HStack(spacing: 2) {
                    VSCodeSidebarSymbolIcon(
                        systemName: "arrow.triangle.2.circlepath",
                        size: 10,
                        tint: .secondary,
                        sidebarScale: sidebarScale
                    )
                    Text(syncText)
                        .cmuxSidebarFont(size: 10.5, design: .monospaced, sidebarScale: sidebarScale)
                }
                .foregroundStyle(.secondary)
            }
        }
        .padding(.leading, isRoot ? 8 : 28)
        .padding(.trailing, 10)
        .frame(height: max(22, CmuxSidebarFontScaleObserver.scaledSize(24)))
        .background(
            isSelected
                ? VSCodeGitPalette.primaryBlue.opacity(0.15)
                : (isHovered ? Color.primary.opacity(0.06) : Color.clear)
        )
        .animation(.easeOut(duration: 0.10), value: isHovered)
        .contentShape(Rectangle())
        .vscodePointingHandHover { isHovered = $0 }
        .onTapGesture(perform: onSelect)
        .contextMenu {
            Button("Switch to Repository", action: onSelect)
            Button("View Git Graph", action: onOpenGitGraph)
            Divider()
            Button("Reveal in Finder") {
                NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: fullPath)
            }
            Button("Copy Repository Path") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(fullPath, forType: .string)
            }
        }
    }
}

