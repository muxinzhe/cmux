import AppKit
import CmuxFoundation
import SwiftUI

// MARK: - Diff Display Model & Transformations

private enum GitDiffDisplayItem: Equatable {
    case meta(GitDiffLine)
    case hunkHeader(GitDiffLine)
    case unchangedPlaceholder(id: Int, count: Int)
    case inlineLine(
        line: GitDiffLine,
        effectiveKind: GitDiffLine.Kind,
        highlightRange: NSRange?
    )
    case sideBySideRow(
        left: SideCell?,
        right: SideCell?
    )

    struct SideCell: Equatable {
        let lineNumber: Int?
        let text: String
        let kind: GitDiffLine.Kind
        let highlightRange: NSRange?
    }
}

private struct GitDiffRenderModel: Equatable {
    let items: [GitDiffDisplayItem]
    let additions: Int
    let deletions: Int
}

private enum GitDiffModelBuilder {
    private struct NormalizedLine {
        let original: GitDiffLine
        let effectiveKind: GitDiffLine.Kind
        /// Line body without leading `+`/`-`/` ` marker.
        let body: String
    }

    static func build(
        from diff: GitFileDiff,
        showTrimWhitespaceDiff: Bool,
        collapseUnchangedRegions: Bool,
        expandedRegionIDs: Set<Int>,
        sideBySide: Bool
    ) -> GitDiffRenderModel {
        // 1. Normalize lines and optionally ignore leading/trailing whitespace-only changes.
        let normalized = normalizeLines(
            diff.lines,
            ignoreTrimWhitespace: !showTrimWhitespaceDiff
        )

        var additions = 0
        var deletions = 0
        for item in normalized {
            if item.effectiveKind == .addition { additions += 1 }
            else if item.effectiveKind == .deletion { deletions += 1 }
        }

        // 2. Build display items (inline or side-by-side) with optional unchanged region collapsing.
        var items: [GitDiffDisplayItem] = []
        var regionCounter = 0

        var i = 0
        while i < normalized.count {
            let entry = normalized[i]
            switch entry.effectiveKind {
            case .meta:
                items.append(.meta(entry.original))
                i += 1

            case .hunkHeader:
                items.append(.hunkHeader(entry.original))
                i += 1

            case .context:
                // Gather contiguous run of context lines
                var j = i
                while j < normalized.count && normalized[j].effectiveKind == .context {
                    j += 1
                }
                let run = Array(normalized[i..<j])
                appendContextRun(
                    run,
                    collapseUnchangedRegions: collapseUnchangedRegions,
                    expandedRegionIDs: expandedRegionIDs,
                    sideBySide: sideBySide,
                    regionCounter: &regionCounter,
                    into: &items
                )
                i = j

            case .deletion, .addition:
                // Gather contiguous change block (deletions then additions) for pairing & intraline highlights
                var j = i
                while j < normalized.count &&
                        (normalized[j].effectiveKind == .deletion || normalized[j].effectiveKind == .addition) {
                    j += 1
                }
                let block = Array(normalized[i..<j])
                appendChangeBlock(block, sideBySide: sideBySide, into: &items)
                i = j
            }
        }

        return GitDiffRenderModel(items: items, additions: additions, deletions: deletions)
    }

    private static func normalizeLines(
        _ lines: [GitDiffLine],
        ignoreTrimWhitespace: Bool
    ) -> [NormalizedLine] {
        var result: [NormalizedLine] = lines.map { line in
            let body: String
            switch line.kind {
            case .addition, .deletion, .context:
                if line.text.first == "+" || line.text.first == "-" || line.text.first == " " {
                    body = String(line.text.dropFirst())
                } else {
                    body = line.text
                }
            case .meta, .hunkHeader:
                body = line.text
            }
            return NormalizedLine(original: line, effectiveKind: line.kind, body: body)
        }

        guard ignoreTrimWhitespace else { return result }

        // Within each contiguous deletion+addition block, pair lines whose trimmed
        // leading/trailing whitespace content is identical and downgrade them to `.context`.
        var idx = 0
        while idx < result.count {
            guard result[idx].effectiveKind == .deletion || result[idx].effectiveKind == .addition else {
                idx += 1
                continue
            }
            var end = idx
            while end < result.count &&
                    (result[end].effectiveKind == .deletion || result[end].effectiveKind == .addition) {
                end += 1
            }

            let delIndices = (idx..<end).filter { result[$0].effectiveKind == .deletion }
            let addIndices = (idx..<end).filter { result[$0].effectiveKind == .addition }

            var dropDeletion = Set<Int>()
            var downgradedAddition = Set<Int>()
            var addCursor = 0
            for dIdx in delIndices {
                let dTrimmed = trimLeadingTrailingWhitespace(result[dIdx].body)
                var matchedAdd: Int?
                for k in addCursor..<addIndices.count {
                    let aIdx = addIndices[k]
                    if trimLeadingTrailingWhitespace(result[aIdx].body) == dTrimmed {
                        matchedAdd = k
                        break
                    }
                }
                if let matched = matchedAdd {
                    dropDeletion.insert(dIdx)
                    downgradedAddition.insert(addIndices[matched])
                    addCursor = matched + 1
                }
            }

            if !dropDeletion.isEmpty {
                var rebuilt: [NormalizedLine] = []
                for k in idx..<end {
                    if dropDeletion.contains(k) { continue }
                    if downgradedAddition.contains(k) {
                        let orig = result[k].original
                        let ctxLine = GitDiffLine(
                            id: orig.id,
                            kind: .context,
                            oldLineNumber: orig.oldLineNumber ?? orig.newLineNumber,
                            newLineNumber: orig.newLineNumber,
                            text: " " + result[k].body
                        )
                        rebuilt.append(NormalizedLine(original: ctxLine, effectiveKind: .context, body: result[k].body))
                    } else {
                        rebuilt.append(result[k])
                    }
                }
                result.replaceSubrange(idx..<end, with: rebuilt)
                idx += rebuilt.count
            } else {
                idx = end
            }
        }

        return result
    }

    private static func trimLeadingTrailingWhitespace(_ text: String) -> Substring {
        var start = text.startIndex
        var end = text.endIndex
        while start < end && (text[start] == " " || text[start] == "\t") {
            start = text.index(after: start)
        }
        while end > start {
            let prev = text.index(before: end)
            if text[prev] == " " || text[prev] == "\t" {
                end = prev
            } else {
                break
            }
        }
        return text[start..<end]
    }

    private static func appendContextRun(
        _ run: [NormalizedLine],
        collapseUnchangedRegions: Bool,
        expandedRegionIDs: Set<Int>,
        sideBySide: Bool,
        regionCounter: inout Int,
        into items: inout [GitDiffDisplayItem]
    ) {
        let keepEdgeLines = 1
        let minCollapsibleCount = 3

        if collapseUnchangedRegions,
           run.count >= keepEdgeLines * 2 + minCollapsibleCount {
            let regionID = regionCounter
            regionCounter += 1

            if !expandedRegionIDs.contains(regionID) {
                for entry in run.prefix(keepEdgeLines) {
                    appendSingleContext(entry, sideBySide: sideBySide, into: &items)
                }
                let hiddenCount = run.count - keepEdgeLines * 2
                items.append(.unchangedPlaceholder(id: regionID, count: hiddenCount))
                for entry in run.suffix(keepEdgeLines) {
                    appendSingleContext(entry, sideBySide: sideBySide, into: &items)
                }
                return
            }
        }

        for entry in run {
            appendSingleContext(entry, sideBySide: sideBySide, into: &items)
        }
    }

    private static func appendSingleContext(
        _ entry: NormalizedLine,
        sideBySide: Bool,
        into items: inout [GitDiffDisplayItem]
    ) {
        if sideBySide {
            let left = GitDiffDisplayItem.SideCell(
                lineNumber: entry.original.oldLineNumber,
                text: entry.body,
                kind: .context,
                highlightRange: nil
            )
            let right = GitDiffDisplayItem.SideCell(
                lineNumber: entry.original.newLineNumber,
                text: entry.body,
                kind: .context,
                highlightRange: nil
            )
            items.append(.sideBySideRow(left: left, right: right))
        } else {
            items.append(.inlineLine(line: entry.original, effectiveKind: .context, highlightRange: nil))
        }
    }

    private static func appendChangeBlock(
        _ block: [NormalizedLine],
        sideBySide: Bool,
        into items: inout [GitDiffDisplayItem]
    ) {
        let deletions = block.filter { $0.effectiveKind == .deletion }
        let additions = block.filter { $0.effectiveKind == .addition }
        let pairedCount = min(deletions.count, additions.count)

        var delHighlights: [NSRange?] = Array(repeating: nil, count: deletions.count)
        var addHighlights: [NSRange?] = Array(repeating: nil, count: additions.count)
        for p in 0..<pairedCount {
            let (dRange, aRange) = intralineDiffRanges(old: deletions[p].body, new: additions[p].body)
            delHighlights[p] = dRange
            addHighlights[p] = aRange
        }

        if sideBySide {
            let maxCount = max(deletions.count, additions.count)
            for row in 0..<maxCount {
                let left: GitDiffDisplayItem.SideCell? = row < deletions.count
                    ? GitDiffDisplayItem.SideCell(
                        lineNumber: deletions[row].original.oldLineNumber,
                        text: deletions[row].body,
                        kind: .deletion,
                        highlightRange: delHighlights[row]
                    )
                    : nil
                let right: GitDiffDisplayItem.SideCell? = row < additions.count
                    ? GitDiffDisplayItem.SideCell(
                        lineNumber: additions[row].original.newLineNumber,
                        text: additions[row].body,
                        kind: .addition,
                        highlightRange: addHighlights[row]
                    )
                    : nil
                items.append(.sideBySideRow(left: left, right: right))
            }
        } else {
            for (idx, del) in deletions.enumerated() {
                items.append(.inlineLine(
                    line: del.original,
                    effectiveKind: .deletion,
                    highlightRange: delHighlights[idx]
                ))
            }
            for (idx, add) in additions.enumerated() {
                items.append(.inlineLine(
                    line: add.original,
                    effectiveKind: .addition,
                    highlightRange: addHighlights[idx]
                ))
            }
        }
    }

    /// Computes the changed UTF-16 subrange in `old` and `new` by trimming common prefix and suffix.
    private static func intralineDiffRanges(old: String, new: String) -> (NSRange?, NSRange?) {
        let oldChars = Array(old.utf16)
        let newChars = Array(new.utf16)
        guard !oldChars.isEmpty || !newChars.isEmpty else { return (nil, nil) }

        var prefix = 0
        let minLen = min(oldChars.count, newChars.count)
        while prefix < minLen && oldChars[prefix] == newChars[prefix] {
            prefix += 1
        }

        var suffix = 0
        while suffix < (minLen - prefix) &&
                oldChars[oldChars.count - 1 - suffix] == newChars[newChars.count - 1 - suffix] {
            suffix += 1
        }

        let oldLen = oldChars.count - prefix - suffix
        let newLen = newChars.count - prefix - suffix
        let oldRange = oldLen > 0 ? NSRange(location: prefix, length: oldLen) : nil
        let newRange = newLen > 0 ? NSRange(location: prefix, length: newLen) : nil
        return (oldRange, newRange)
    }
}

// MARK: - Main Diff View

struct GitDiffView: View {
    let diff: GitFileDiff?
    let isLoading: Bool
    var onOpenFile: (() -> Void)?
    var onClose: (() -> Void)?

    @ObservedObject private var fontScale = CmuxSidebarFontScaleObserver.shared
    @AppStorage("cmux.gitDiff.showTrimWhitespaceDiff") private var showTrimWhitespaceDiff: Bool = true
    @AppStorage("cmux.gitDiff.collapseUnchangedRegions") private var collapseUnchangedRegions: Bool = false
    @AppStorage("cmux.gitDiff.sideBySide") private var sideBySide: Bool = true
    @State private var expandedRegionIDs: Set<Int> = []

    var body: some View {
        VStack(spacing: 0) {
            if let diff {
                let model = GitDiffModelBuilder.build(
                    from: diff,
                    showTrimWhitespaceDiff: showTrimWhitespaceDiff,
                    collapseUnchangedRegions: collapseUnchangedRegions,
                    expandedRegionIDs: expandedRegionIDs,
                    sideBySide: sideBySide
                )
                headerBar(diff: diff, model: model)
                Divider()
                contentBody(diff: diff, model: model)
            } else if isLoading {
                VStack(spacing: 8) {
                    ProgressView()
                        .controlSize(.small)
                    Text("Loading diff…")
                        .cmuxFont(size: 11)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                Text("Select a file to view changes")
                    .cmuxFont(size: 11)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .onChange(of: diff?.filePath) { _, _ in
            expandedRegionIDs.removeAll()
        }
        .onChange(of: collapseUnchangedRegions) { _, _ in
            expandedRegionIDs.removeAll()
        }
    }

    private func headerBar(diff: GitFileDiff, model: GitDiffRenderModel) -> some View {
        HStack(spacing: 6) {
            Image(systemName: "doc.text")
                .cmuxFont(size: 11)
                .foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 1) {
                Text(diff.filePath)
                    .cmuxFont(size: 11, weight: .medium, design: .monospaced)
                    .lineLimit(1)
                    .truncationMode(.middle)
                if let subtitle = diff.subtitle, !subtitle.isEmpty {
                    Text(subtitle)
                        .cmuxFont(size: 10)
                        .foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 4)

            if model.additions > 0 || model.deletions > 0 {
                HStack(spacing: 4) {
                    if model.additions > 0 {
                        Text("+\(model.additions)")
                            .cmuxFont(size: 10, weight: .semibold, design: .monospaced)
                            .foregroundStyle(Color(red: 0.35, green: 0.78, blue: 0.45))
                    }
                    if model.deletions > 0 {
                        Text("-\(model.deletions)")
                            .cmuxFont(size: 10, weight: .semibold, design: .monospaced)
                            .foregroundStyle(Color(red: 0.94, green: 0.38, blue: 0.38))
                    }
                }
                .padding(.trailing, 4)
            }

            // 1. Show Leading/Trailing Whitespace Diff
            diffToggleIconButton(
                systemName: "space",
                isActive: showTrimWhitespaceDiff,
                help: showTrimWhitespaceDiff
                    ? "Show Leading/Trailing Whitespace Diff (On) — Click to Ignore Trim Whitespace"
                    : "Ignore Leading/Trailing Whitespace (On) — Click to Show Whitespace Diff"
            ) {
                showTrimWhitespaceDiff.toggle()
            }

            // 2. Toggle Collapse Unchanged Regions
            diffToggleIconButton(
                systemName: collapseUnchangedRegions ? "rectangle.expand.vertical" : "rectangle.compress.vertical",
                isActive: collapseUnchangedRegions,
                help: collapseUnchangedRegions
                    ? "Expand Unchanged Regions"
                    : "Collapse Unchanged Regions"
            ) {
                collapseUnchangedRegions.toggle()
            }

            // 3. Toggle Side-by-Side / Inline Diff
            diffToggleIconButton(
                systemName: sideBySide ? "rectangle.split.2x1" : "rectangle.split.1x2",
                isActive: sideBySide,
                help: sideBySide
                    ? "Side-by-Side View (Click to Switch to Inline View)"
                    : "Inline View (Click to Switch to Side-by-Side View)"
            ) {
                sideBySide.toggle()
            }

            if onOpenFile != nil || onClose != nil {
                Divider()
                    .frame(height: 14)
                    .padding(.horizontal, 2)
            }

            if let onOpenFile {
                Button(action: onOpenFile) {
                    Image(systemName: "arrow.up.right.square")
                        .cmuxFont(size: 11)
                        .foregroundStyle(.secondary)
                        .frame(width: 22, height: 22)
                        .contentShape(Rectangle())
                }
                .buttonStyle(VSCodeIconButtonStyle())
                .help("Open File")
            }
            if let onClose {
                Button(action: onClose) {
                    Image(systemName: "xmark")
                        .cmuxFont(size: 10, weight: .semibold)
                        .foregroundStyle(.secondary)
                        .frame(width: 22, height: 22)
                        .contentShape(Rectangle())
                }
                .buttonStyle(VSCodeIconButtonStyle())
                .help("Close Diff")
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(Color.primary.opacity(0.03))
    }

    private func diffToggleIconButton(
        systemName: String,
        isActive: Bool,
        help: String,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: systemName)
                .cmuxFont(size: 11, weight: isActive ? .semibold : .regular)
                .foregroundStyle(isActive ? Color.accentColor : .secondary)
                .frame(width: 22, height: 22)
                .background(
                    RoundedRectangle(cornerRadius: 4)
                        .fill(isActive ? Color.accentColor.opacity(0.16) : Color.clear)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 4)
                        .stroke(isActive ? Color.accentColor.opacity(0.5) : Color.clear, lineWidth: 1)
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(help)
    }

    @ViewBuilder
    private func contentBody(diff: GitFileDiff, model: GitDiffRenderModel) -> some View {
        if isLoading {
            VStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text("Loading diff…")
                    .cmuxFont(size: 11)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if diff.isBinary {
            VStack(spacing: 6) {
                Image(systemName: "doc.zipper")
                    .cmuxFont(size: 20)
                    .foregroundStyle(.secondary)
                Text("Binary file not shown")
                    .cmuxFont(size: 11)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if diff.isEmpty {
            Text("No textual diff available")
                .cmuxFont(size: 11)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if sideBySide {
            GitSideBySideDiffView(
                model: model,
                isTruncated: diff.isTruncated,
                showWhitespaceMarkers: showTrimWhitespaceDiff,
                onExpandRegion: { id in expandedRegionIDs.insert(id) }
            )
        } else {
            GitInlineDiffView(
                model: model,
                isTruncated: diff.isTruncated,
                showWhitespaceMarkers: showTrimWhitespaceDiff,
                onExpandRegion: { id in expandedRegionIDs.insert(id) }
            )
        }
    }
}

// MARK: - Inline Diff Renderer

private struct GitInlineDiffView: View {
    let model: GitDiffRenderModel
    let isTruncated: Bool
    let showWhitespaceMarkers: Bool
    let onExpandRegion: (Int) -> Void

    @ObservedObject private var fontScale = CmuxSidebarFontScaleObserver.shared

    var body: some View {
        ScrollView([.vertical, .horizontal]) {
            LazyVStack(alignment: .leading, spacing: 0) {
                ForEach(Array(model.items.enumerated()), id: \.offset) { _, item in
                    switch item {
                    case .meta(let line):
                        Text("          \(line.text)")
                            .font(codeFont)
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 1)
                    case .hunkHeader(let line):
                        Text("          \(line.text)")
                            .font(codeFont)
                            .foregroundStyle(GitDiffPalette.hunkFg)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(GitDiffPalette.hunkBg)
                    case .unchangedPlaceholder(let id, let count):
                        GitDiffCollapsedRegionBanner(count: count) {
                            onExpandRegion(id)
                        }
                    case .inlineLine(let line, let effectiveKind, let highlightRange):
                        inlineRow(line: line, effectiveKind: effectiveKind, highlightRange: highlightRange)
                    case .sideBySideRow:
                        EmptyView()
                    }
                }
                if isTruncated {
                    Text("… diff truncated for performance …")
                        .font(codeFont)
                        .foregroundStyle(.secondary)
                        .padding(8)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .textSelection(.enabled)
        }
    }

    private var codeFont: Font {
        Font(CmuxCodeFontResolver.terminalFont(weight: .regular))
    }

    private func inlineRow(
        line: GitDiffLine,
        effectiveKind: GitDiffLine.Kind,
        highlightRange: NSRange?
    ) -> some View {
        let oldStr = line.oldLineNumber.map { String(format: "%4d", $0) } ?? "    "
        let newStr = line.newLineNumber.map { String(format: "%4d", $0) } ?? "    "
        let marker: String
        let body: String
        if line.text.first == "+" || line.text.first == "-" || line.text.first == " " {
            marker = effectiveKind == .context ? " " : String(line.text.prefix(1))
            body = String(line.text.dropFirst())
        } else {
            marker = effectiveKind == .addition ? "+" : (effectiveKind == .deletion ? "-" : " ")
            body = line.text
        }

        return HStack(spacing: 0) {
            Text("\(oldStr) \(newStr) \(marker) ")
                .font(codeFont)
                .foregroundStyle(GitDiffPalette.gutterColor)
            Text(GitDiffLineHighlighter.attributedText(
                body: body,
                kind: effectiveKind,
                highlightRange: highlightRange,
                showWhitespaceMarkers: showWhitespaceMarkers
            ))
            .font(codeFont)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 1)
        .background(GitDiffPalette.lineBackground(for: effectiveKind))
    }
}

// MARK: - Side-by-Side Diff Renderer

private struct GitSideBySideDiffView: View {
    let model: GitDiffRenderModel
    let isTruncated: Bool
    let showWhitespaceMarkers: Bool
    let onExpandRegion: (Int) -> Void

    @ObservedObject private var fontScale = CmuxSidebarFontScaleObserver.shared

    var body: some View {
        ScrollView(.vertical) {
            LazyVStack(alignment: .leading, spacing: 0) {
                ForEach(Array(model.items.enumerated()), id: \.offset) { _, item in
                    switch item {
                    case .meta(let line):
                        Text(line.text)
                            .font(codeFont)
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 1)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    case .hunkHeader(let line):
                        Text(line.text)
                            .font(codeFont)
                            .foregroundStyle(GitDiffPalette.hunkFg)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 2)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(GitDiffPalette.hunkBg)
                    case .unchangedPlaceholder(let id, let count):
                        GitDiffCollapsedRegionBanner(count: count) {
                            onExpandRegion(id)
                        }
                    case .sideBySideRow(let left, let right):
                        HStack(spacing: 0) {
                            sideCellView(left, isLeft: true)
                                .frame(maxWidth: .infinity, alignment: .leading)
                            Rectangle()
                                .fill(Color.primary.opacity(0.12))
                                .frame(width: 1)
                            sideCellView(right, isLeft: false)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    case .inlineLine:
                        EmptyView()
                    }
                }
                if isTruncated {
                    Text("… diff truncated for performance …")
                        .font(codeFont)
                        .foregroundStyle(.secondary)
                        .padding(8)
                }
            }
            .textSelection(.enabled)
        }
    }

    private var codeFont: Font {
        Font(CmuxCodeFontResolver.terminalFont(weight: .regular))
    }

    @ViewBuilder
    private func sideCellView(_ cell: GitDiffDisplayItem.SideCell?, isLeft: Bool) -> some View {
        if let cell {
            let lineStr = cell.lineNumber.map { String(format: "%4d", $0) } ?? "    "
            let prefix = cell.kind == .deletion ? "-" : (cell.kind == .addition ? "+" : " ")
            HStack(spacing: 0) {
                Text("\(lineStr) \(prefix) ")
                    .font(codeFont)
                    .foregroundStyle(GitDiffPalette.gutterColor)
                Text(GitDiffLineHighlighter.attributedText(
                    body: cell.text,
                    kind: cell.kind,
                    highlightRange: cell.highlightRange,
                    showWhitespaceMarkers: showWhitespaceMarkers
                ))
                .font(codeFont)
                .lineLimit(1)
                .truncationMode(.tail)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 6)
            .padding(.vertical, 1)
            .background(GitDiffPalette.lineBackground(for: cell.kind))
        } else {
            // Empty filler row aligned with the opposite side's insertion/deletion
            HStack(spacing: 0) {
                Text(" ")
                    .font(codeFont)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 6)
            .padding(.vertical, 1)
            .background(Color.primary.opacity(0.035))
        }
    }
}

// MARK: - Collapsed Unchanged Region Banner

private struct GitDiffCollapsedRegionBanner: View {
    let count: Int
    let onExpand: () -> Void

    @State private var isHovering = false

    var body: some View {
        Button(action: onExpand) {
            HStack(spacing: 6) {
                Image(systemName: "chevron.up.chevron.down")
                    .cmuxFont(size: 9.5, weight: .semibold)
                Text("\(count) unchanged \(count == 1 ? "line" : "lines")")
                    .cmuxFont(size: 11)
                Spacer()
            }
            .foregroundStyle(isHovering ? Color.accentColor : .secondary)
            .padding(.horizontal, 10)
            .padding(.vertical, 3)
            .background(isHovering ? Color.accentColor.opacity(0.10) : Color.primary.opacity(0.045))
            .overlay(
                VStack {
                    Divider().opacity(0.4)
                    Spacer()
                    Divider().opacity(0.4)
                }
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { isHovering = $0 }
        .help("Click to expand unchanged lines")
    }
}

// MARK: - Diff Palette & Intraline / Whitespace Highlighter

private enum GitDiffPalette {
    static let gutterColor = Color.secondary.opacity(0.55)
    static let hunkFg = Color(red: 0.35, green: 0.65, blue: 0.95)
    static let hunkBg = Color(red: 0.22, green: 0.52, blue: 0.88).opacity(0.14)
    static let addFg = Color(red: 0.25, green: 0.78, blue: 0.42)
    static let addBg = Color(red: 0.18, green: 0.70, blue: 0.34).opacity(0.13)
    static let addIntralineBg = Color(red: 0.18, green: 0.76, blue: 0.36).opacity(0.32)
    static let delFg = Color(red: 0.94, green: 0.38, blue: 0.38)
    static let delBg = Color(red: 0.90, green: 0.26, blue: 0.28).opacity(0.13)
    static let delIntralineBg = Color(red: 0.92, green: 0.26, blue: 0.28).opacity(0.32)

    static func lineBackground(for kind: GitDiffLine.Kind) -> Color {
        switch kind {
        case .addition: return addBg
        case .deletion: return delBg
        case .hunkHeader: return hunkBg
        case .context, .meta: return .clear
        }
    }

    static func lineForeground(for kind: GitDiffLine.Kind) -> Color {
        switch kind {
        case .addition: return addFg
        case .deletion: return delFg
        case .hunkHeader: return hunkFg
        case .context: return Color.primary.opacity(0.92)
        case .meta: return .secondary
        }
    }
}

private enum GitDiffLineHighlighter {
    static func attributedText(
        body: String,
        kind: GitDiffLine.Kind,
        highlightRange: NSRange?,
        showWhitespaceMarkers: Bool
    ) -> AttributedString {
        // When whitespace diff is shown on changed lines, visualize leading/trailing spaces & tabs
        // with subtle dot/arrow glyphs so whitespace-only changes are immediately visible.
        var display = body
        var leadingWSCount = 0
        var trailingWSCount = 0

        if showWhitespaceMarkers && (kind == .addition || kind == .deletion) && !body.isEmpty {
            let chars = Array(body)
            var s = 0
            while s < chars.count && (chars[s] == " " || chars[s] == "\t") { s += 1 }
            var e = chars.count
            while e > s && (chars[e - 1] == " " || chars[e - 1] == "\t") { e -= 1 }
            leadingWSCount = s
            trailingWSCount = chars.count - e

            if leadingWSCount > 0 || trailingWSCount > 0 {
                var out = ""
                out.reserveCapacity(chars.count)
                for i in 0..<s {
                    out.append(chars[i] == "\t" ? "→" : "·")
                }
                if s < e {
                    out.append(contentsOf: chars[s..<e])
                }
                for i in e..<chars.count {
                    out.append(chars[i] == "\t" ? "→" : "·")
                }
                display = out
            }
        }

        var attr = AttributedString(display)
        attr.foregroundColor = GitDiffPalette.lineForeground(for: kind)

        // Subtle muted tint on leading/trailing whitespace glyphs
        if leadingWSCount > 0 {
            let start = attr.startIndex
            let end = attr.index(start, offsetByCharacters: leadingWSCount)
            if start < end {
                attr[start..<end].foregroundColor = GitDiffPalette.lineForeground(for: kind).opacity(0.55)
            }
        }
        if trailingWSCount > 0 {
            let end = attr.endIndex
            let start = attr.index(end, offsetByCharacters: -trailingWSCount)
            if start < end {
                attr[start..<end].foregroundColor = GitDiffPalette.lineForeground(for: kind).opacity(0.55)
            }
        }

        // Apply intraline character diff highlight
        if let range = highlightRange,
           range.length > 0,
           (kind == .addition || kind == .deletion) {
            let utf16 = display.utf16
            let maxLen = utf16.count
            let loc = min(range.location, maxLen)
            let len = min(range.length, maxLen - loc)
            if len > 0 {
                let uStart = utf16.index(utf16.startIndex, offsetBy: loc)
                let uEnd = utf16.index(uStart, offsetBy: len)
                if let rStart = AttributedString.Index(uStart, within: attr),
                   let rEnd = AttributedString.Index(uEnd, within: attr),
                   rStart < rEnd {
                    attr[rStart..<rEnd].backgroundColor = kind == .addition
                        ? GitDiffPalette.addIntralineBg
                        : GitDiffPalette.delIntralineBg
                }
            }
        }

        return attr
    }
}

// MARK: - Workspace Tab Panel for Git Diff (opens as an in-window cmux tab, just like VS Code)

@MainActor
final class GitDiffPanel: Panel, ObservableObject {
    let id: UUID
    let stableSurfaceIdentity = PanelStableSurfaceIdentity()
    let panelType: PanelType = .rightSidebarTool
    let diffKey: String
    let displayTitle: String
    let displayIcon: String? = "doc.text.magnifyingglass"

    @Published private(set) var diff: GitFileDiff?
    @Published private(set) var isLoading: Bool = true
    @Published private(set) var focusFlashToken: Int = 0

    let onOpenFile: (() -> Void)?
    private var loadTask: Task<Void, Never>?

    init(
        diffKey: String,
        title: String,
        onOpenFile: (() -> Void)?,
        loader: @escaping @Sendable () async throws -> GitFileDiff
    ) {
        self.id = UUID()
        self.diffKey = diffKey
        self.displayTitle = title
        self.onOpenFile = onOpenFile
        reload(using: loader)
    }

    deinit {
        loadTask?.cancel()
    }

    func reload(using loader: @escaping @Sendable () async throws -> GitFileDiff) {
        isLoading = true
        loadTask?.cancel()
        loadTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let loaded = try await loader()
                guard !Task.isCancelled else { return }
                self.diff = loaded
                self.isLoading = false
            } catch {
                guard !Task.isCancelled else { return }
                self.isLoading = false
            }
        }
    }

    func close() {
        loadTask?.cancel()
        loadTask = nil
    }

    func focus() {}
    func unfocus() {}

    func triggerFlash(reason: WorkspaceAttentionFlashReason) {
        _ = reason
        guard NotificationPaneFlashSettings.isEnabled() else { return }
        focusFlashToken += 1
    }
}

struct GitDiffPanelView: View {
    @ObservedObject var panel: GitDiffPanel
    let resolvedChromeBackgroundColor: NSColor
    let onRequestPanelFocus: () -> Void

    @State private var focusFlashOpacity: Double = 0.0
    @State private var focusFlashAnimationGeneration: Int = 0

    var body: some View {
        GitDiffView(
            diff: panel.diff,
            isLoading: panel.isLoading,
            onOpenFile: panel.onOpenFile,
            onClose: nil
        )
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(nsColor: resolvedChromeBackgroundColor))
        .overlay {
            WorkspaceAttentionFlashRingView(opacity: focusFlashOpacity)
        }
        .simultaneousGesture(TapGesture().onEnded { onRequestPanelFocus() })
        .onChange(of: panel.focusFlashToken) { _, _ in
            triggerFocusFlashAnimation()
        }
    }

    private func triggerFocusFlashAnimation() {
        focusFlashAnimationGeneration &+= 1
        let generation = focusFlashAnimationGeneration
        focusFlashOpacity = FocusFlashPattern.current.values.first ?? 0

        for segment in FocusFlashPattern.current.segments {
            DispatchQueue.main.asyncAfter(deadline: .now() + segment.delay) {
                guard focusFlashAnimationGeneration == generation else { return }
                withAnimation(segment.curve == .easeIn ? .easeIn(duration: segment.duration) : .easeOut(duration: segment.duration)) {
                    focusFlashOpacity = segment.targetOpacity
                }
            }
        }
    }
}
