import AppKit
import CmuxFoundation
import SwiftUI

extension Notification.Name {
    static let cmuxFocusVSCodeSearchField = Notification.Name("cmux.focusVSCodeSearchField")
}

// MARK: - Search Row Model

enum VSCodeSearchRow: Identifiable, Equatable {
    case folder(
        id: String,
        path: String,
        name: String,
        depth: Int,
        matchCount: Int,
        isExpanded: Bool
    )
    case file(
        id: String,
        path: String,
        relativePath: String,
        name: String,
        directorySubtitle: String?,
        depth: Int,
        matchCount: Int,
        isExpanded: Bool
    )
    case match(
        id: String,
        result: FileSearchResult,
        depth: Int
    )

    var id: String {
        switch self {
        case .folder(let id, _, _, _, _, _): return id
        case .file(let id, _, _, _, _, _, _, _): return id
        case .match(let id, _, _): return id
        }
    }
}

// MARK: - Store

@MainActor
final class VSCodeSearchStore: ObservableObject {
    @Published var query: String = "" {
        didSet {
            if query != oldValue {
                scheduleSearch(immediate: false)
            }
        }
    }
    @Published var replaceText: String = ""
    @Published var showReplace: Bool = false
    @Published var showDetails: Bool = false
    @Published var matchCase: Bool = false {
        didSet { if matchCase != oldValue { scheduleSearch(immediate: true) } }
    }
    @Published var wholeWord: Bool = false {
        didSet { if wholeWord != oldValue { scheduleSearch(immediate: true) } }
    }
    @Published var useRegex: Bool = false {
        didSet { if useRegex != oldValue { scheduleSearch(immediate: true) } }
    }
    @Published var preserveCase: Bool = false
    @Published var includePattern: String = "" {
        didSet { if includePattern != oldValue { scheduleSearch(immediate: false) } }
    }
    @Published var excludePattern: String = "" {
        didSet { if excludePattern != oldValue { scheduleSearch(immediate: false) } }
    }
    @Published var useIgnoreFiles: Bool = true {
        didSet { if useIgnoreFiles != oldValue { scheduleSearch(immediate: true) } }
    }
    @Published var viewAsTree: Bool = true {
        didSet { if viewAsTree != oldValue { rebuildFlatRows() } }
    }

    @Published private(set) var snapshot: FileSearchSnapshot = .empty
    @Published private(set) var flatRows: [VSCodeSearchRow] = []
    @Published private(set) var visibleMatchCount: Int = 0
    @Published private(set) var visibleFileCount: Int = 0
    @Published private(set) var allCollapsed: Bool = false

    private var rootPath: String = ""
    private var isLocalRoot: Bool = true
    private var contentRevision: Int = 0
    private var collapsedFolderPaths: Set<String> = []
    private var collapsedFilePaths: Set<String> = []
    private var dismissedResultIDs: Set<String> = []
    private var dismissedFilePaths: Set<String> = []
    private var allFolderPaths: Set<String> = []
    private var allFilePaths: Set<String> = []

    private let controller = FileSearchController()
    private var debounceTask: Task<Void, Never>?

    init() {
        controller.onSnapshotChanged = { [weak self] newSnapshot in
            guard let self else { return }
            self.snapshot = newSnapshot
            self.rebuildFlatRows()
        }
    }

    func updateRoot(path: String, isLocal: Bool) {
        let normalized = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard normalized != rootPath || isLocal != isLocalRoot else { return }
        rootPath = normalized
        isLocalRoot = isLocal
        resetDismissed()
        if !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            scheduleSearch(immediate: true)
        } else {
            controller.cancel(clear: true)
            snapshot = .empty
            rebuildFlatRows()
        }
    }

    func refresh() {
        contentRevision &+= 1
        resetDismissed()
        scheduleSearch(immediate: true)
    }

    func clear() {
        debounceTask?.cancel()
        debounceTask = nil
        controller.cancel(clear: true)
        query = ""
        replaceText = ""
        resetDismissed()
        collapsedFolderPaths.removeAll()
        collapsedFilePaths.removeAll()
        snapshot = .empty
        rebuildFlatRows()
    }

    func toggleFolder(_ folderPath: String) {
        if collapsedFolderPaths.contains(folderPath) {
            collapsedFolderPaths.remove(folderPath)
        } else {
            collapsedFolderPaths.insert(folderPath)
        }
        rebuildFlatRows()
    }

    func toggleFile(_ filePath: String) {
        if collapsedFilePaths.contains(filePath) {
            collapsedFilePaths.remove(filePath)
        } else {
            collapsedFilePaths.insert(filePath)
        }
        rebuildFlatRows()
    }

    func toggleCollapseAll() {
        if allCollapsed {
            collapsedFolderPaths.removeAll()
            collapsedFilePaths.removeAll()
        } else {
            collapsedFolderPaths = allFolderPaths
            collapsedFilePaths = allFilePaths
        }
        rebuildFlatRows()
    }

    func dismissMatch(_ result: FileSearchResult) {
        dismissedResultIDs.insert(result.id)
        rebuildFlatRows()
    }

    func dismissFile(_ filePath: String) {
        dismissedFilePaths.insert(filePath)
        rebuildFlatRows()
    }

    func dismissFolder(_ folderPath: String) {
        let prefix = folderPath.hasSuffix("/") ? folderPath : folderPath + "/"
        for result in snapshot.results {
            if result.relativePath.hasPrefix(prefix) || result.relativePath == folderPath {
                dismissedFilePaths.insert(result.path)
            }
        }
        rebuildFlatRows()
    }

    // MARK: - Replace

    func replaceSingle(_ result: FileSearchResult) {
        guard isLocalRoot, !query.isEmpty else { return }
        guard let content = try? String(contentsOfFile: result.path, encoding: .utf8) else { return }
        var lines = content.components(separatedBy: "\n")
        let idx = result.lineNumber - 1
        guard idx >= 0, idx < lines.count else { return }
        lines[idx] = replaceMatches(in: lines[idx])
        let updated = lines.joined(separator: "\n")
        if updated != content {
            try? updated.write(toFile: result.path, atomically: true, encoding: .utf8)
            refresh()
        }
    }

    func replaceAll() {
        guard isLocalRoot, !query.isEmpty else { return }
        let filePaths = Set(filteredResults().map(\.path))
        guard !filePaths.isEmpty else { return }
        var changedAny = false
        for path in filePaths {
            guard let content = try? String(contentsOfFile: path, encoding: .utf8) else { continue }
            let updated = replaceMatches(in: content)
            if updated != content {
                try? updated.write(toFile: path, atomically: true, encoding: .utf8)
                changedAny = true
            }
        }
        if changedAny {
            refresh()
        }
    }

    private func replaceMatches(in text: String) -> String {
        let pattern: String
        if useRegex {
            pattern = wholeWord ? "\\b(?:\(query))\\b" : query
        } else {
            let escaped = NSRegularExpression.escapedPattern(for: query)
            pattern = wholeWord ? "\\b\(escaped)\\b" : escaped
        }
        var regexOptions: NSRegularExpression.Options = [.anchorsMatchLines]
        if !matchCase { regexOptions.insert(.caseInsensitive) }
        guard let regex = try? NSRegularExpression(pattern: pattern, options: regexOptions) else {
            return text
        }
        let nsText = text as NSString
        let matches = regex.matches(in: text, range: NSRange(location: 0, length: nsText.length))
        guard !matches.isEmpty else { return text }
        let mutable = NSMutableString(string: text)
        for match in matches.reversed() {
            let matchedStr = nsText.substring(with: match.range)
            var replacement = useRegex
                ? regex.replacementString(for: match, in: text, offset: 0, template: replaceText)
                : replaceText
            if preserveCase {
                replacement = Self.applyPreservedCase(replacement, matching: matchedStr)
            }
            mutable.replaceCharacters(in: match.range, with: replacement)
        }
        return mutable as String
    }

    private static func applyPreservedCase(_ replacement: String, matching source: String) -> String {
        guard !source.isEmpty, !replacement.isEmpty else { return replacement }
        if source == source.uppercased() && source != source.lowercased() {
            return replacement.uppercased()
        }
        if source == source.lowercased() {
            return replacement.lowercased()
        }
        if let first = source.first, first.isUppercase,
           source.dropFirst() == source.dropFirst().lowercased() {
            return replacement.prefix(1).uppercased() + replacement.dropFirst().lowercased()
        }
        return replacement
    }

    // MARK: - Search Scheduling

    func triggerImmediateSearch() {
        scheduleSearch(immediate: true)
    }

    private func scheduleSearch(immediate: Bool) {
        debounceTask?.cancel()
        debounceTask = nil

        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            controller.cancel(clear: true)
            snapshot = .empty
            rebuildFlatRows()
            return
        }

        let options = FileSearchOptions(
            matchCase: matchCase,
            wholeWord: wholeWord,
            useRegex: useRegex,
            includePattern: includePattern,
            excludePattern: excludePattern,
            useIgnoreFiles: useIgnoreFiles,
            maxResults: 5_000
        )
        let currentRoot = rootPath
        let scope: FileSearchScope = isLocalRoot ? .local : .unsupported
        let rev = contentRevision

        if immediate {
            controller.search(query: query, rootPath: currentRoot, scope: scope, options: options, contentRevision: rev)
        } else {
            debounceTask = Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: 120_000_000)
                guard !Task.isCancelled, let self else { return }
                self.controller.search(
                    query: self.query,
                    rootPath: self.rootPath,
                    scope: self.isLocalRoot ? .local : .unsupported,
                    options: options,
                    contentRevision: self.contentRevision
                )
            }
        }
    }

    private func resetDismissed() {
        dismissedResultIDs.removeAll()
        dismissedFilePaths.removeAll()
    }

    private func filteredResults() -> [FileSearchResult] {
        snapshot.results.filter { result in
            !dismissedFilePaths.contains(result.path) && !dismissedResultIDs.contains(result.id)
        }
    }

    // MARK: - Tree & List Flattening

    private final class FolderNode {
        let path: String
        let name: String
        var subfolders: [String: FolderNode] = [:]
        var files: [FileNode] = []
        var totalMatches: Int = 0

        init(path: String, name: String) {
            self.path = path
            self.name = name
        }
    }

    private struct FileNode {
        let path: String
        let relativePath: String
        let name: String
        let directorySubtitle: String?
        let results: [FileSearchResult]
    }

    private func rebuildFlatRows() {
        let results = filteredResults()
        visibleMatchCount = results.count

        // Group results by file path preserving first-seen order
        var fileOrder: [String] = []
        var grouped: [String: [FileSearchResult]] = [:]
        for result in results {
            if grouped[result.path] == nil {
                fileOrder.append(result.path)
            }
            grouped[result.path, default: []].append(result)
        }
        visibleFileCount = fileOrder.count

        var fileNodes: [FileNode] = fileOrder.compactMap { path in
            guard let items = grouped[path], let first = items.first else { return nil }
            let rel = first.relativePath
            let nsRel = rel as NSString
            let name = nsRel.lastPathComponent
            let dir = nsRel.deletingLastPathComponent
            return FileNode(
                path: path,
                relativePath: rel,
                name: name,
                directorySubtitle: dir.isEmpty || dir == "." ? nil : dir,
                results: items
            )
        }
        fileNodes.sort { $0.relativePath.localizedStandardCompare($1.relativePath) == .orderedAscending }

        allFolderPaths.removeAll()
        allFilePaths = Set(fileNodes.map(\.path))

        var rows: [VSCodeSearchRow] = []

        if viewAsTree {
            let root = FolderNode(path: "", name: "")
            for file in fileNodes {
                let components = file.relativePath.split(separator: "/").map(String.init)
                var current = root
                current.totalMatches += file.results.count
                if components.count > 1 {
                    var pathAccum = ""
                    for dirName in components.dropLast() {
                        pathAccum = pathAccum.isEmpty ? dirName : "\(pathAccum)/\(dirName)"
                        allFolderPaths.insert(pathAccum)
                        let child: FolderNode
                        if let existing = current.subfolders[dirName] {
                            child = existing
                        } else {
                            child = FolderNode(path: pathAccum, name: dirName)
                            current.subfolders[dirName] = child
                        }
                        child.totalMatches += file.results.count
                        current = child
                    }
                }
                current.files.append(file)
            }

            func emit(_ node: FolderNode, depth: Int) {
                let sortedFolders = node.subfolders.values.sorted {
                    $0.name.localizedStandardCompare($1.name) == .orderedAscending
                }
                for folder in sortedFolders {
                    let isExpanded = !collapsedFolderPaths.contains(folder.path)
                    rows.append(.folder(
                        id: "folder:\(folder.path)",
                        path: folder.path,
                        name: folder.name,
                        depth: depth,
                        matchCount: folder.totalMatches,
                        isExpanded: isExpanded
                    ))
                    if isExpanded {
                        emit(folder, depth: depth + 1)
                    }
                }
                let sortedFiles = node.files.sorted {
                    $0.name.localizedStandardCompare($1.name) == .orderedAscending
                }
                for file in sortedFiles {
                    let isExpanded = !collapsedFilePaths.contains(file.path)
                    rows.append(.file(
                        id: "file:\(file.path)",
                        path: file.path,
                        relativePath: file.relativePath,
                        name: file.name,
                        directorySubtitle: nil,
                        depth: depth,
                        matchCount: file.results.count,
                        isExpanded: isExpanded
                    ))
                    if isExpanded {
                        for item in file.results {
                            rows.append(.match(id: "match:\(item.id)", result: item, depth: depth + 1))
                        }
                    }
                }
            }

            emit(root, depth: 0)
        } else {
            for file in fileNodes {
                let isExpanded = !collapsedFilePaths.contains(file.path)
                rows.append(.file(
                    id: "file:\(file.path)",
                    path: file.path,
                    relativePath: file.relativePath,
                    name: file.name,
                    directorySubtitle: file.directorySubtitle,
                    depth: 0,
                    matchCount: file.results.count,
                    isExpanded: isExpanded
                ))
                if isExpanded {
                    for item in file.results {
                        rows.append(.match(id: "match:\(item.id)", result: item, depth: 1))
                    }
                }
            }
        }

        flatRows = rows
        let hasExpandable = !allFilePaths.isEmpty || !allFolderPaths.isEmpty
        if hasExpandable {
            if viewAsTree {
                allCollapsed = allFolderPaths.isSubset(of: collapsedFolderPaths) && allFilePaths.isSubset(of: collapsedFilePaths)
            } else {
                allCollapsed = allFilePaths.isSubset(of: collapsedFilePaths)
            }
        } else {
            allCollapsed = false
        }
    }
}

// MARK: - Main View

struct VSCodeSearchView: View {
    @ObservedObject var fileExplorerStore: FileExplorerStore
    @ObservedObject var fileExplorerState: FileExplorerState
    let onOpenFilePreview: (String) -> Void

    @StateObject private var store = VSCodeSearchStore()
    @ObservedObject private var fontScale = CmuxSidebarFontScaleObserver.shared
    @Environment(\.colorScheme) private var colorScheme
    @FocusState private var focusedField: FocusTarget?

    private enum FocusTarget: Hashable {
        case search
        case replace
        case include
        case exclude
    }

    var body: some View {
        VStack(spacing: 0) {
            headerBar
            Divider().opacity(0.4)
            searchInputsSection
            summaryBar
            resultsBody
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .onAppear {
            syncRoot()
            focusedField = .search
        }
        .onChange(of: fileExplorerStore.rootPath) { _, _ in syncRoot() }
        .onChange(of: fileExplorerStore.resourceContextID) { _, _ in syncRoot() }
        .onReceive(NotificationCenter.default.publisher(for: .cmuxFocusVSCodeSearchField)) { _ in
            focusedField = .search
        }
    }

    private func syncRoot() {
        store.updateRoot(
            path: fileExplorerStore.rootPath,
            isLocal: fileExplorerStore.provider is LocalFileExplorerProvider
        )
    }

    // MARK: - Header

    private var headerBar: some View {
        HStack(spacing: 4) {
            Text(String(localized: "search.header.title", defaultValue: "SEARCH"))
                .cmuxFont(size: 11, weight: .semibold)
                .foregroundStyle(.secondary)
                .tracking(0.4)
            Spacer(minLength: 4)
            headerIconButton(
                systemName: "arrow.clockwise",
                help: String(localized: "search.action.refresh", defaultValue: "Refresh"),
                isDisabled: store.query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ) {
                store.refresh()
            }
            headerIconButton(
                systemName: "text.badge.xmark",
                help: String(localized: "search.action.clear", defaultValue: "Clear Search Results"),
                isDisabled: store.query.isEmpty && store.flatRows.isEmpty
            ) {
                store.clear()
                focusedField = .search
            }
            headerIconButton(
                systemName: store.viewAsTree ? "list.bullet.indent" : "list.bullet",
                help: store.viewAsTree
                    ? String(localized: "search.action.viewAsList", defaultValue: "View as List")
                    : String(localized: "search.action.viewAsTree", defaultValue: "View as Tree"),
                isDisabled: false
            ) {
                store.viewAsTree.toggle()
            }
            headerIconButton(
                systemName: store.allCollapsed ? "rectangle.expand.vertical" : "rectangle.compress.vertical",
                help: store.allCollapsed
                    ? String(localized: "search.action.expandAll", defaultValue: "Expand All")
                    : String(localized: "search.action.collapseAll", defaultValue: "Collapse All"),
                isDisabled: store.flatRows.isEmpty
            ) {
                store.toggleCollapseAll()
            }
        }
        .padding(.horizontal, 10)
        .frame(height: 28)
    }

    private func headerIconButton(
        systemName: String,
        help: String,
        isDisabled: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: systemName)
                .cmuxFont(size: 11, weight: .medium)
                .foregroundStyle(isDisabled ? .quaternary : .secondary)
                .frame(width: 22, height: 22)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(isDisabled)
        .help(help)
    }

    // MARK: - Search / Replace / Include / Exclude Inputs

    private var searchInputsSection: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(alignment: .top, spacing: 4) {
                // Replace disclosure chevron
                Button {
                    withAnimation(.easeInOut(duration: 0.12)) {
                        store.showReplace.toggle()
                    }
                } label: {
                    Image(systemName: store.showReplace ? "chevron.down" : "chevron.right")
                        .cmuxFont(size: 9, weight: .semibold)
                        .foregroundStyle(.secondary)
                        .frame(width: 14, height: 26)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(String(localized: "search.action.toggleReplace", defaultValue: "Toggle Replace"))

                VStack(spacing: 5) {
                    // Search input box with Aa / ab / .*
                    HStack(spacing: 2) {
                        TextField(
                            String(localized: "search.placeholder.search", defaultValue: "Search"),
                            text: $store.query
                        )
                        .textFieldStyle(.plain)
                        .cmuxFont(size: 12)
                        .focused($focusedField, equals: .search)
                        .onSubmit { store.triggerImmediateSearch() }
                        .accessibilityIdentifier("FileExplorerSearchField")

                        inlineOptionToggle(
                            label: "Aa",
                            isActive: store.matchCase,
                            help: String(localized: "search.option.matchCase", defaultValue: "Match Case")
                        ) {
                            store.matchCase.toggle()
                        }
                        inlineWholeWordToggle(
                            isActive: store.wholeWord,
                            help: String(localized: "search.option.wholeWord", defaultValue: "Match Whole Word")
                        ) {
                            store.wholeWord.toggle()
                        }
                        inlineOptionToggle(
                            label: ".*",
                            isActive: store.useRegex,
                            help: String(localized: "search.option.useRegex", defaultValue: "Use Regular Expression")
                        ) {
                            store.useRegex.toggle()
                        }
                    }
                    .padding(.leading, 7)
                    .padding(.trailing, 3)
                    .frame(height: 26)
                    .background(inputBackground)
                    .clipShape(RoundedRectangle(cornerRadius: 4))
                    .overlay(
                        RoundedRectangle(cornerRadius: 4)
                            .stroke(
                                focusedField == .search ? Color.accentColor : Color.primary.opacity(0.14),
                                lineWidth: focusedField == .search ? 1.2 : 1
                            )
                    )

                    // Replace input box
                    if store.showReplace {
                        HStack(spacing: 4) {
                            HStack(spacing: 2) {
                                TextField(
                                    String(localized: "search.placeholder.replace", defaultValue: "Replace"),
                                    text: $store.replaceText
                                )
                                .textFieldStyle(.plain)
                                .cmuxFont(size: 12)
                                .focused($focusedField, equals: .replace)

                                inlineOptionToggle(
                                    label: "AB",
                                    isActive: store.preserveCase,
                                    help: String(localized: "search.option.preserveCase", defaultValue: "Preserve Case")
                                ) {
                                    store.preserveCase.toggle()
                                }
                            }
                            .padding(.leading, 7)
                            .padding(.trailing, 3)
                            .frame(height: 26)
                            .background(inputBackground)
                            .clipShape(RoundedRectangle(cornerRadius: 4))
                            .overlay(
                                RoundedRectangle(cornerRadius: 4)
                                    .stroke(
                                        focusedField == .replace ? Color.accentColor : Color.primary.opacity(0.14),
                                        lineWidth: focusedField == .replace ? 1.2 : 1
                                    )
                            )

                            Button {
                                store.replaceAll()
                            } label: {
                                Image(systemName: "arrow.2.squarepath")
                                    .cmuxFont(size: 11, weight: .medium)
                                    .foregroundStyle(store.visibleMatchCount > 0 ? .primary : .quaternary)
                                    .frame(width: 24, height: 24)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .disabled(store.visibleMatchCount == 0)
                            .help(String(localized: "search.action.replaceAll", defaultValue: "Replace All"))
                        }
                    }
                }
            }

            // Toggle Search Details ("...") row
            HStack {
                if store.showDetails {
                    Text(String(localized: "search.label.filesToInclude", defaultValue: "files to include"))
                        .cmuxFont(size: 11)
                        .foregroundStyle(.secondary)
                        .padding(.leading, 18)
                }
                Spacer()
                Button {
                    withAnimation(.easeInOut(duration: 0.12)) {
                        store.showDetails.toggle()
                    }
                } label: {
                    Image(systemName: "ellipsis")
                        .cmuxFont(size: 11, weight: .medium)
                        .foregroundStyle(
                            (!store.includePattern.isEmpty || !store.excludePattern.isEmpty || !store.useIgnoreFiles)
                                ? Color.accentColor
                                : .secondary
                        )
                        .frame(width: 20, height: 14)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(String(localized: "search.action.toggleDetails", defaultValue: "Toggle Search Details"))
            }

            if store.showDetails {
                VStack(alignment: .leading, spacing: 5) {
                    TextField(
                        String(localized: "search.placeholder.include", defaultValue: "e.g. *.ts, src/**/include"),
                        text: $store.includePattern
                    )
                    .textFieldStyle(.plain)
                    .cmuxFont(size: 12)
                    .focused($focusedField, equals: .include)
                    .onSubmit { store.triggerImmediateSearch() }
                    .padding(.horizontal, 7)
                    .frame(height: 24)
                    .background(inputBackground)
                    .clipShape(RoundedRectangle(cornerRadius: 4))
                    .overlay(
                        RoundedRectangle(cornerRadius: 4)
                            .stroke(
                                focusedField == .include ? Color.accentColor : Color.primary.opacity(0.14),
                                lineWidth: focusedField == .include ? 1.2 : 1
                            )
                    )

                    Text(String(localized: "search.label.filesToExclude", defaultValue: "files to exclude"))
                        .cmuxFont(size: 11)
                        .foregroundStyle(.secondary)

                    HStack(spacing: 2) {
                        TextField(
                            String(localized: "search.placeholder.exclude", defaultValue: "e.g. *.min.js, dist/**"),
                            text: $store.excludePattern
                        )
                        .textFieldStyle(.plain)
                        .cmuxFont(size: 12)
                        .focused($focusedField, equals: .exclude)
                        .onSubmit { store.triggerImmediateSearch() }

                        Button {
                            store.useIgnoreFiles.toggle()
                        } label: {
                            Image(systemName: "gearshape")
                                .cmuxFont(size: 11, weight: .medium)
                                .foregroundStyle(store.useIgnoreFiles ? Color.accentColor : .secondary)
                                .frame(width: 20, height: 18)
                                .background(
                                    RoundedRectangle(cornerRadius: 3)
                                        .fill(store.useIgnoreFiles ? Color.accentColor.opacity(0.18) : Color.clear)
                                )
                                .overlay(
                                    RoundedRectangle(cornerRadius: 3)
                                        .stroke(store.useIgnoreFiles ? Color.accentColor.opacity(0.65) : Color.clear, lineWidth: 1)
                                )
                        }
                        .buttonStyle(.plain)
                        .help(String(localized: "search.option.useIgnoreFiles", defaultValue: "Use Exclude Settings and Ignore Files"))
                    }
                    .padding(.leading, 7)
                    .padding(.trailing, 3)
                    .frame(height: 24)
                    .background(inputBackground)
                    .clipShape(RoundedRectangle(cornerRadius: 4))
                    .overlay(
                        RoundedRectangle(cornerRadius: 4)
                            .stroke(
                                focusedField == .exclude ? Color.accentColor : Color.primary.opacity(0.14),
                                lineWidth: focusedField == .exclude ? 1.2 : 1
                            )
                    )
                }
                .padding(.leading, 18)
            }
        }
        .padding(.horizontal, 8)
        .padding(.top, 6)
        .padding(.bottom, 4)
    }

    private var inputBackground: Color {
        colorScheme == .dark ? Color.white.opacity(0.06) : Color(nsColor: .textBackgroundColor)
    }

    private func inlineOptionToggle(
        label: String,
        isActive: Bool,
        help: String,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Text(label)
                .cmuxFont(size: 11, weight: isActive ? .semibold : .regular, design: .monospaced)
                .foregroundStyle(isActive ? Color.accentColor : .secondary)
                .frame(width: 21, height: 19)
                .background(
                    RoundedRectangle(cornerRadius: 3)
                        .fill(isActive ? Color.accentColor.opacity(0.18) : Color.clear)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 3)
                        .stroke(isActive ? Color.accentColor.opacity(0.65) : Color.clear, lineWidth: 1)
                )
        }
        .buttonStyle(.plain)
        .help(help)
    }

    private func inlineWholeWordToggle(
        isActive: Bool,
        help: String,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            VStack(spacing: 0) {
                Text("ab")
                    .cmuxFont(size: 10.5, weight: isActive ? .semibold : .regular, design: .monospaced)
                    .foregroundStyle(isActive ? Color.accentColor : .secondary)
                Rectangle()
                    .fill(isActive ? Color.accentColor : Color.secondary)
                    .frame(width: 13, height: 1)
            }
            .frame(width: 21, height: 19)
            .background(
                RoundedRectangle(cornerRadius: 3)
                    .fill(isActive ? Color.accentColor.opacity(0.18) : Color.clear)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 3)
                    .stroke(isActive ? Color.accentColor.opacity(0.65) : Color.clear, lineWidth: 1)
            )
        }
        .buttonStyle(.plain)
        .help(help)
    }

    // MARK: - Summary Bar

    @ViewBuilder
    private var summaryBar: some View {
        switch store.snapshot.status {
        case .idle:
            EmptyView()
        case .unsupported:
            Text(String(localized: "fileExplorer.search.unsupported", defaultValue: "Local folders only"))
                .cmuxFont(size: 11)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 12)
                .padding(.vertical, 4)
        case .searching:
            HStack(spacing: 6) {
                ProgressView()
                    .controlSize(.mini)
                    .scaleEffect(0.75)
                Text(summaryResultsText(limited: false))
                    .cmuxFont(size: 11)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 12)
            .padding(.vertical, 4)
        case .noMatches:
            Text(String(localized: "search.summary.noResults", defaultValue: "No results found."))
                .cmuxFont(size: 11)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 12)
                .padding(.vertical, 4)
        case .matches:
            Text(summaryResultsText(limited: false))
                .cmuxFont(size: 11)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 12)
                .padding(.vertical, 4)
        case .limited:
            Text(summaryResultsText(limited: true))
                .cmuxFont(size: 11)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 12)
                .padding(.vertical, 4)
        case .failed(let message):
            Text(message)
                .cmuxFont(size: 11)
                .foregroundStyle(.red)
                .lineLimit(3)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 12)
                .padding(.vertical, 4)
        }
    }

    private func summaryResultsText(limited: Bool) -> String {
        let countText = limited ? "\(store.visibleMatchCount)+" : "\(store.visibleMatchCount)"
        let resultsWord = store.visibleMatchCount == 1 ? "result" : "results"
        let filesWord = store.visibleFileCount == 1 ? "file" : "files"
        return "\(countText) \(resultsWord) in \(store.visibleFileCount) \(filesWord)"
    }

    // MARK: - Results List

    private var resultsBody: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                ForEach(store.flatRows) { row in
                    switch row {
                    case .folder(_, let path, let name, let depth, let matchCount, let isExpanded):
                        VSCodeSearchFolderRow(
                            name: name,
                            depth: depth,
                            matchCount: matchCount,
                            isExpanded: isExpanded,
                            isLight: colorScheme == .light,
                            onToggle: { store.toggleFolder(path) },
                            onDismiss: { store.dismissFolder(path) }
                        )
                    case .file(_, let path, _, let name, let directorySubtitle, let depth, let matchCount, let isExpanded):
                        VSCodeSearchFileRow(
                            name: name,
                            directorySubtitle: directorySubtitle,
                            depth: depth,
                            matchCount: matchCount,
                            isExpanded: isExpanded,
                            isLight: colorScheme == .light,
                            onToggle: { store.toggleFile(path) },
                            onDismiss: { store.dismissFile(path) }
                        )
                    case .match(_, let result, let depth):
                        VSCodeSearchMatchRow(
                            result: result,
                            depth: depth,
                            replacePreview: store.showReplace ? store.replaceText : nil,
                            onOpen: {
                                let matchLength = result.submatches.first.map { max(0, $0.utf16End - $0.utf16Start) } ?? 0
                                FilePreviewLineRevealCoordinator.shared.requestReveal(
                                    filePath: result.path,
                                    line: result.lineNumber,
                                    column: result.columnNumber,
                                    length: matchLength
                                )
                                onOpenFilePreview(result.path)
                            },
                            onReplace: { store.replaceSingle(result) },
                            onDismiss: { store.dismissMatch(result) }
                        )
                    }
                }
            }
            .padding(.bottom, 12)
        }
    }
}

// MARK: - Indent Guides

private struct VSCodeIndentGuides: View {
    let depth: Int
    private let stepWidth: CGFloat = 12

    var body: some View {
        HStack(spacing: 0) {
            ForEach(0..<depth, id: \.self) { _ in
                ZStack(alignment: .leading) {
                    Color.clear.frame(width: stepWidth)
                    Rectangle()
                        .fill(Color.primary.opacity(0.08))
                        .frame(width: 1)
                        .padding(.leading, 5)
                }
            }
        }
    }
}

// MARK: - Badge

private struct VSCodeSearchCountBadge: View {
    let count: Int

    var body: some View {
        Text("\(count)")
            .cmuxFont(size: 10, weight: .medium)
            .monospacedDigit()
            .foregroundStyle(.secondary)
            .padding(.horizontal, 6)
            .padding(.vertical, 1)
            .background(Capsule().fill(Color.primary.opacity(0.1)))
    }
}

// MARK: - Folder Row

private struct VSCodeSearchFolderRow: View {
    let name: String
    let depth: Int
    let matchCount: Int
    let isExpanded: Bool
    let isLight: Bool
    let onToggle: () -> Void
    let onDismiss: () -> Void

    @State private var isHovering = false

    var body: some View {
        HStack(spacing: 4) {
            VSCodeIndentGuides(depth: depth)

            Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                .cmuxFont(size: 8.5, weight: .semibold)
                .foregroundStyle(.secondary)
                .frame(width: 12, height: 12)

            if let icon = VSCodeIconsRegistry.shared.icon(forFolderName: name, isExpanded: isExpanded, isLight: isLight) {
                Image(nsImage: icon.nsImage)
                    .resizable()
                    .interpolation(.high)
                    .frame(width: 15, height: 15)
            } else {
                Image(systemName: isExpanded ? "folder.fill" : "folder")
                    .cmuxFont(size: 12)
                    .foregroundStyle(.secondary)
                    .frame(width: 15, height: 15)
            }

            Text(name)
                .cmuxFont(size: 12)
                .foregroundStyle(.primary)
                .lineLimit(1)
                .truncationMode(.tail)

            Spacer(minLength: 4)

            if isHovering {
                Button(action: onDismiss) {
                    Image(systemName: "xmark")
                        .cmuxFont(size: 9.5, weight: .medium)
                        .foregroundStyle(.secondary)
                        .frame(width: 16, height: 16)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(String(localized: "search.action.dismiss", defaultValue: "Dismiss"))
            }

            VSCodeSearchCountBadge(count: matchCount)
        }
        .padding(.leading, 6)
        .padding(.trailing, 8)
        .frame(height: 22)
        .background(isHovering ? Color.primary.opacity(0.06) : Color.clear)
        .contentShape(Rectangle())
        .onHover { isHovering = $0 }
        .onTapGesture(perform: onToggle)
    }
}

// MARK: - File Row

private struct VSCodeSearchFileRow: View {
    let name: String
    let directorySubtitle: String?
    let depth: Int
    let matchCount: Int
    let isExpanded: Bool
    let isLight: Bool
    let onToggle: () -> Void
    let onDismiss: () -> Void

    @State private var isHovering = false

    var body: some View {
        HStack(spacing: 4) {
            VSCodeIndentGuides(depth: depth)

            Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                .cmuxFont(size: 8.5, weight: .semibold)
                .foregroundStyle(.secondary)
                .frame(width: 12, height: 12)

            if let icon = VSCodeIconsRegistry.shared.icon(forFileName: name, isLight: isLight) {
                Image(nsImage: icon.nsImage)
                    .resizable()
                    .interpolation(.high)
                    .frame(width: 15, height: 15)
            } else {
                Image(systemName: "doc.text")
                    .cmuxFont(size: 12)
                    .foregroundStyle(.secondary)
                    .frame(width: 15, height: 15)
            }

            Text(name)
                .cmuxFont(size: 12)
                .foregroundStyle(.primary)
                .lineLimit(1)
                .truncationMode(.tail)

            if let directorySubtitle {
                Text(directorySubtitle)
                    .cmuxFont(size: 11)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }

            Spacer(minLength: 4)

            if isHovering {
                Button(action: onDismiss) {
                    Image(systemName: "xmark")
                        .cmuxFont(size: 9.5, weight: .medium)
                        .foregroundStyle(.secondary)
                        .frame(width: 16, height: 16)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(String(localized: "search.action.dismiss", defaultValue: "Dismiss"))
            }

            VSCodeSearchCountBadge(count: matchCount)
        }
        .padding(.leading, 6)
        .padding(.trailing, 8)
        .frame(height: 22)
        .background(isHovering ? Color.primary.opacity(0.06) : Color.clear)
        .contentShape(Rectangle())
        .onHover { isHovering = $0 }
        .onTapGesture(perform: onToggle)
    }
}

// MARK: - Match Row

private struct VSCodeSearchMatchRow: View {
    let result: FileSearchResult
    let depth: Int
    let replacePreview: String?
    let onOpen: () -> Void
    let onReplace: () -> Void
    let onDismiss: () -> Void

    @State private var isHovering = false

    var body: some View {
        HStack(spacing: 4) {
            VSCodeIndentGuides(depth: depth)

            Text(highlightedPreview)
                .cmuxFont(size: 12)
                .lineLimit(1)
                .truncationMode(.tail)
                .padding(.leading, 8)

            Spacer(minLength: 4)

            if isHovering {
                if replacePreview != nil {
                    Button(action: onReplace) {
                        Image(systemName: "arrow.2.squarepath")
                            .cmuxFont(size: 10, weight: .medium)
                            .foregroundStyle(.secondary)
                            .frame(width: 16, height: 16)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help(String(localized: "search.action.replace", defaultValue: "Replace"))
                }
                Button(action: onDismiss) {
                    Image(systemName: "xmark")
                        .cmuxFont(size: 9.5, weight: .medium)
                        .foregroundStyle(.secondary)
                        .frame(width: 16, height: 16)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(String(localized: "search.action.dismiss", defaultValue: "Dismiss"))
            }
        }
        .padding(.leading, 6)
        .padding(.trailing, 8)
        .frame(height: 22)
        .background(isHovering ? Color.accentColor.opacity(0.14) : Color.clear)
        .contentShape(Rectangle())
        .onHover { isHovering = $0 }
        .onTapGesture(perform: onOpen)
    }

    private var highlightedPreview: AttributedString {
        let full = result.preview
        let utf16 = full.utf16
        let totalLen = utf16.count

        // Crop leading characters with "…" when the first match is far to the right,
        // matching VS Code's centered-snippet behavior.
        let leadingContextLimit = 22
        let firstMatchStart = result.submatches.first?.utf16Start ?? 0
        let cropStart = firstMatchStart > leadingContextLimit ? (firstMatchStart - 16) : 0

        let startIdx = utf16.index(utf16.startIndex, offsetBy: min(cropStart, totalLen))
        let sliced = String(full[startIdx...])
        let prefix = cropStart > 0 ? "…" : ""
        let prefixLen = prefix.utf16.count
        let displayText = prefix + sliced

        var attr = AttributedString(displayText)
        attr.foregroundColor = .primary

        let adjustedMatches: [(Int, Int)] = result.submatches.compactMap { sm in
            let s = sm.utf16Start - cropStart + prefixLen
            let e = sm.utf16End - cropStart + prefixLen
            guard s >= prefixLen, e > s, e <= displayText.utf16.count else { return nil }
            return (s, e)
        }

        if let replaceText = replacePreview, !replaceText.isEmpty, !adjustedMatches.isEmpty {
            // Build diff-style replace preview: strikethrough old + green new
            var composed = AttributedString()
            var cursor = 0
            let dispUTF16 = displayText.utf16
            for (s, e) in adjustedMatches {
                if s > cursor {
                    let segStart = dispUTF16.index(dispUTF16.startIndex, offsetBy: cursor)
                    let segEnd = dispUTF16.index(dispUTF16.startIndex, offsetBy: s)
                    var plain = AttributedString(String(displayText[segStart..<segEnd]))
                    plain.foregroundColor = .primary
                    composed.append(plain)
                }
                let mStart = dispUTF16.index(dispUTF16.startIndex, offsetBy: s)
                let mEnd = dispUTF16.index(dispUTF16.startIndex, offsetBy: e)
                var oldPart = AttributedString(String(displayText[mStart..<mEnd]))
                oldPart.strikethroughStyle = .single
                oldPart.backgroundColor = Color.red.opacity(0.24)
                oldPart.foregroundColor = .primary
                composed.append(oldPart)

                var newPart = AttributedString(replaceText)
                newPart.backgroundColor = Color.green.opacity(0.24)
                newPart.foregroundColor = .primary
                composed.append(newPart)

                cursor = e
            }
            if cursor < dispUTF16.count {
                let tailStart = dispUTF16.index(dispUTF16.startIndex, offsetBy: cursor)
                var tail = AttributedString(String(displayText[tailStart...]))
                tail.foregroundColor = .primary
                composed.append(tail)
            }
            return composed
        }

        let dispUTF16 = displayText.utf16
        for (s, e) in adjustedMatches {
            let uStart = dispUTF16.index(dispUTF16.startIndex, offsetBy: s)
            let uEnd = dispUTF16.index(dispUTF16.startIndex, offsetBy: e)
            if let rStart = AttributedString.Index(uStart, within: attr),
               let rEnd = AttributedString.Index(uEnd, within: attr),
               rStart < rEnd {
                attr[rStart..<rEnd].backgroundColor = Color.orange.opacity(0.32)
            }
        }
        return attr
    }
}
